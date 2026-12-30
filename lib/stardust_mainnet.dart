import 'dart:convert';
import 'dart:io';

import 'eip712.dart';
import 'eth_tx.dart';
import 'keccak.dart';
import 'relay_proofs.dart';
import 'secp256k1.dart';
import 'stardust_bridge.dart';
import 'stardust_v2.dart';

/// The keeper uses the existing payer's serialized nonce queue. Verify the
/// deployment on both mainnet endpoints before any reward can be issued.
Future<void> verifyMainnetProofs(ProofsConfig config, String payer, RpcChain chain) async {
  if (config.chainId != ProofWords.chain || config.contract != ProofWords.contract ||
      !config.keep || payer.toLowerCase() != stardustGasWallet || chain.urls.toSet().length < 2) {
    throw StateError('Incomplete mainnet proofs configuration');
  }
  final networks = await chain.ask('eth_chainId', const []);
  if (networks == null || networks.length != chain.urls.length || !networks.every((id) => id == '0x8f')) {
    throw StateError('Relay proofs require Monad mainnet');
  }
  Future<void> check(String name, String expected, {bool minimum = false}) async {
    final answers = await chain.ask('eth_call', [
      {'to': config.contract, 'data': Eip712.hex0x(ProofWords.call(name, const []))},
      'finalized',
    ]);
    final value = BigInt.parse(expected);
    if (answers == null || answers.length != chain.urls.length ||
        answers.toSet().length != 1 || !answers.every((v) => v is String && RegExp(r'^0x[0-9a-fA-F]{64}$').hasMatch(v) &&
          (minimum ? BigInt.parse(v) >= value : BigInt.parse(v) == value))) {
      throw StateError('Relay proofs preflight failed ($name)');
    }
  }

  await check('owner()', stardustSafe);
  await check('keeper()', stardustGasWallet);
  await check('HISTORY_HASH()', ProofWords.history);
  await check('FIRST_MAINNET_DAY()', ProofWords.firstDay.toString());
  await check('lastDay()', (ProofWords.firstDay - 1).toString(), minimum: true);
  await check('quorum()', '2', minimum: true);
}

const stardustGasWallet = '0xe960525a3073300df4918dc6883efff60ae99b0d';
const stardustSafe = StardustPilot.safe;

// Membership is compared as a sorted set. Do not log signer addresses.
bool usernameSafeOwners(Object? value) {
  if (value is! String || !RegExp(r'^0x[0-9a-fA-F]{320}$').hasMatch(value)) return false;
  final data = value.substring(2);
  if (BigInt.parse(data.substring(0, 64), radix: 16) != BigInt.from(32) || BigInt.parse(data.substring(64, 128), radix: 16) != BigInt.from(3))
    return false;
  final owners = <String>[];
  for (var i = 128; i < 320; i += 64) {
    if (data.substring(i, i + 24) != '0' * 24) return false;
    owners.add(data.substring(i + 24, i + 64).toLowerCase());
  }
  owners.sort();
  return Eip712.hex0x(keccak256(Eip712.unhex(owners.join()))) == '0x9050b9a2db32a2b52a34d5e44d35cdf6ce0926f287c220ddd5a2fa013258efc6';
}

bool approvedStardustDailyLimit(List<Object?>? values, int providers, {String bridge = StardustPilot.bridge}) {
  if (values == null || providers < 2 || values.length != providers || values.toSet().length != 1) return false;
  final value = values.first;
  if (value is! String || !RegExp(r'^0x[0-9a-fA-F]{64}$').hasMatch(value)) return false;
  final limit = BigInt.parse(value);
  return switch (bridge) {
    StardustPilot.bridge => limit == StardustPilot.rewardUnits,
    StardustPilot.replacement => limit == BigInt.from(6500000) * StardustV2.unit,
    _ => false,
  };
}

/// Checked before a sweep, signature, timer or HTTP listener can run. Only
/// read calls. Neither an uninitialized database nor testnet is a fallback.
Future<void> verifyMainnetStardust(StardustV2Config c, Map<String, String> env, Directory data, {RpcChain? reader}) async {
  void require(bool ok, String what) {
    if (!ok) throw StateError('Stardust preflight failed ($what)');
  }

  final replacement = c.bridge == StardustPilot.replacement;
  require(c.token == StardustPilot.token && (c.bridge == StardustPilot.bridge || replacement), 'pinned token and bridge');
  require(c.chainId == 143 && c.maxPerClaim == (replacement ? 500000 : 50000) && c.deep >= 3 && c.fromBlock > 0 && c.maxGwei > 0 && c.maxGwei <= 500, 'settings');
  require(
    c.rpc.map((url) => Uri.parse(url).host).toSet().length >= 2 &&
        c.rpc.every((url) => Uri.parse(url).scheme == 'https' && Uri.parse(url).userInfo.isEmpty),
    'independent providers',
  );
  final guard = StardustGuardian.from(env, chainId: 143, bridge: c.bridge, rpc: c.rpc);
  final signer = Secp256k1.addressOfScalar(c.signerKey).toLowerCase();
  final roles = {
    c.token,
    c.bridge,
    signer,
    c.payer.toLowerCase(),
    guard?.address.toLowerCase(),
    stardustSafe,
    '0xbeb2836305ef8a5d8968200e344c8cc709252a45',
    '0xd137a62792c41f2b3eee86d766e38a4944f20d52',
  };
  require(
    c.payer.toLowerCase() == stardustGasWallet && guard != null && roles.length == 8 && !roles.contains('0x0000000000000000000000000000000000000000'),
    'distinct roles',
  );
  for (final file in ['stardust_bridge', 'stardust_v2', 'stardust_locks', 'handles', 'stardust', 'accounts']) {
    require(File('${data.path}/$file.json').existsSync(), 'missing ledger');
  }
  Map ledger(String name) => jsonDecode(File('${data.path}/$name.json').readAsStringSync()) as Map;
  final cutover = ledger('stardust_import');
  require(
    cutover['network'] == '143|${c.token}|${c.bridge}' &&
        cutover['firstMainnetBlock'] == c.fromBlock &&
        cutover['testnetBlock'] is int &&
        cutover['testnetBlock'] >= 86764027,
    'cutover block',
  );
  final links = ledger('stardust_bridge'), buckets = ledger('stardust'), handles = ledger('handles');
  require(links['v'] == 1 && links['scanOf'] == '143|${c.token}|${c.bridge}' && links['wallets'] is Map, 'mainnet wallet history');
  require(
    buckets['v'] == 1 &&
        buckets['bound'] is Map &&
        buckets['held'] is Map &&
        buckets['debt'] is Map &&
        handles['souls'] is Map &&
        handles['links'] is Map,
    'retained balances',
  );
  final locks = jsonDecode(File('${data.path}/stardust_locks.json').readAsStringSync()) as Map;
  require(locks['v'] == 1 && locks['locks'] is Map, 'legacy locks');
  for (final list in (locks['locks'] as Map).values) {
    require(
      list is List &&
          list.every(
            (row) =>
                row is Map &&
                row['at'] is int &&
                row['n'] is int &&
                row['n'] > 0 &&
                (row['friend'] == null || row['friend'] is String) &&
                (row['why'] == null || row['why'] is String),
          ),
      'invalid legacy lock',
    );
  }
  final chain = reader ?? RpcChain(c.rpc);
  Future<void> check(String method, List<Object?> params, BigInt want, String what) async {
    final got = await chain.ask(method, params);
    require(got != null && got.length == c.rpc.length && got.every((v) => v is String && v.startsWith('0x') && BigInt.tryParse(v) == want), what);
  }

  Future<void> word(String to, String call, String expected) => check(
    'eth_call',
    [
      {'to': to, 'data': Eip712.hex0x(Abi.selector(call))},
      'finalized',
    ],
    BigInt.parse(expected),
    call,
  );
  await check('eth_chainId', [], BigInt.from(143), 'chain');
  await word('0xc7d1a734ebe3dfffa1327dcfaa1df4558a13d8ea', 'owner()', stardustSafe);
  await word('0x914c2cc6966be297b95217a4eac0799e6896afbf', 'treasury()', '0xbeb2836305ef8a5d8968200e344c8cc709252a45');
  await word(stardustSafe, 'getThreshold()', '2');
  final owners = await chain.ask('eth_call', [
    {'to': stardustSafe, 'data': Eip712.hex0x(Abi.selector('getOwners()'))},
    'finalized',
  ]);
  require(owners != null && owners.length == c.rpc.length && owners.every(usernameSafeOwners), 'Safe membership');
  for (final contract in [c.token, c.bridge]) {
    await word(contract, 'owner()', stardustSafe);
    await word(contract, 'guardian()', guard!.address);
    await word(contract, 'paused()', '0');
  }
  await word(c.token, 'minter()', c.bridge);
  await word(c.token, 'spender()', stardustGasWallet);
  await word(c.token, 'decimals()', '18');
  await word(c.token, 'cap()', '1000000000000000000000000000');
  await word(c.bridge, 'token()', c.token);
  await word(c.bridge, 'signer()', signer);
  await word(c.bridge, 'maxPerClaim()', replacement ? '500000000000000000000000' : '50000000000000000000000');
  if (replacement) {
    final codes = await chain.ask('eth_getCode', [c.bridge, 'finalized']);
    require(codes != null && codes.length == c.rpc.length && codes.every((v) =>
        v is String && v.startsWith('0x') && Eip712.hex0x(keccak256(Eip712.unhex(v))) == StardustPilot.replacementHash), 'replacement code');
    require(cutover['previousBridge'] == StardustPilot.bridge && cutover['bridgeCutoverBlock'] is int &&
        cutover['bridgeCutoverBlock'] > 135376999, 'migration evidence');
  }
  final daily = await chain.ask('eth_call', [
    {'to': c.bridge, 'data': Eip712.hex0x(Abi.selector('dailyMintCap()'))},
    'finalized',
  ]);
  require(approvedStardustDailyLimit(daily, c.rpc.length, bridge: c.bridge), 'dailyMintCap()');
  await word(c.bridge, 'hardDailyCap()', replacement ? '6500000000000000000000000' : '5000000000000000000000000');
  final snapshot = env['GHOST_STARDUST_SNAPSHOT_HASH'] ?? '';
  require(RegExp(r'^0x[0-9a-f]{64}$').hasMatch(snapshot) && BigInt.parse(snapshot) > BigInt.zero, 'snapshot');
  await word(c.token, 'snapshotHash()', snapshot);
  await word(c.token, 'snapshotBlock()', cutover['testnetBlock'].toString());
}
