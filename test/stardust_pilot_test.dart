import 'dart:convert';
import 'dart:io';

import 'package:ghost_relay/eip712.dart';
import 'package:ghost_relay/keccak.dart';
import 'package:ghost_relay/secp256k1.dart';
import 'package:ghost_relay/stardust_bridge.dart';
import 'package:ghost_relay/stardust_mainnet.dart';
import 'package:ghost_relay/stardust_v2.dart';
import 'package:test/test.dart';

import 'stardust_v2_test.dart' show FakeChain, Kinds;

String _word(BigInt n) => Eip712.hex0x(Eip712.uintWord(n));
String _hex(int n) => '0x${n.toRadixString(16)}';
String _topic(String event) => Eip712.hex0x(keccak256(utf8.encode(event)));

const _sale = StardustPilot.address;
const _safe = StardustPilot.safe;
const _token = StardustPilot.token;
const _bridge = StardustPilot.bridge;
const _user = '0x1111111111111111111111111111111111111111';
const _rpc = ['https://one.example', 'https://two.example'];
final _approval = '0x${"ab" * 32}';
final _hash = '0x${"cd" * 32}';
final _runtime = File('test/fixtures/stardust_sale_runtime.hex').readAsStringSync().trim();
final _signer = List<int>.generate(32, (i) => i + 1);
final _payer = List<int>.generate(32, (i) => i + 50);
final _unit = StardustV2.unit;
final _stock = StardustPilot.units;
final _capacity = BigInt.from(500000) * _unit;

class _World {
  final dir = Directory.systemTemp.createTempSync('pilot-');
  final wallets = {'a': _user};
  final alarms = <String>[];
  final chain = FakeChain(token: _token, bridge: _bridge, signer: Secp256k1.addressOfScalar(_signer), address: Secp256k1.addressOfScalar(_payer))
    ..network = 143
    ..block = 1003
    ..remaining = _capacity;
  var now = DateTime.utc(2027, 1, 15, 12);
  int month = 202701;
  String approval = _approval;
  int get seconds => now.millisecondsSinceEpoch ~/ 1000;
  int rpcCalls = 0;
  final pauses = <Duration>[];
  final calls = <(String, String), int>{};
  String? unavailable;
  int misses = 0;
  int headerLag = 0;
  final overrides = <(String, String), BigInt>{};
  void Function()? duringProof;
  String? bad;
  BigInt owed = BigInt.from(10);
  late final file = File('${dir.path}/stardust_v2.json');
  Map get ledger => jsonDecode(file.readAsStringSync()) as Map;
  List get history => ledger['salePilot'] as List? ?? [];
  Map<String, String> get env => {
    'GHOST_STARDUST_PILOT_SALE': _sale,
    'GHOST_STARDUST_PILOT_RUNTIME': StardustPilot.codeHash,
    'GHOST_STARDUST_PILOT_MONTH': '$month',
    'GHOST_STARDUST_PILOT_APPROVAL': approval,
  };

  Future<Object?> post(String url, Map<String, Object?> request) async {
    rpcCalls++;
    final args = request['params'] as List;
    final corrupt = url == _rpc.last;
    final changed = corrupt ? bad : null;
    final method = request['method'] as String;
    calls[(url, method)] = (calls[(url, method)] ?? 0) + 1;
    if (corrupt && unavailable == method && misses > 0) {
      misses--;
      return null;
    }
    switch (request['method']) {
      case 'eth_chainId':
        return changed == 'network' ? '0x1' : '0x8f';
      case 'eth_getCode':
        return changed == 'runtime' ? '0x00' : _runtime;
      case 'eth_getBlockByNumber':
        final block = args.first == 'finalized' ? chain.block - 3 : int.parse(args.first as String);
        return {'number': _hex(block), 'timestamp': _hex(seconds - headerLag), 'hash': changed == 'hash' ? _approval : _hash};
      case 'eth_getTransactionReceipt':
        final log = {
          'transactionHash': approval,
          'blockHash': _hash,
          'blockNumber': _hex(999),
          'address': changed == 'sale' ? _user : _sale,
          'removed': changed == 'removed',
          'topics': [
            _topic('PilotApproved(uint256,bytes32,address,uint256)'),
            _word(BigInt.from(month)),
            StardustPilot.id,
            _word(BigInt.parse(changed == 'recipient' ? _user : _safe)),
          ],
          'data': _word(changed == 'amount' ? _stock - BigInt.one : _stock),
        };
        return {
          'transactionHash': approval,
          'blockNumber': _hex(999),
          'blockHash': _hash,
          'status': changed == 'revert' ? '0x0' : '0x1',
          'logs': [log],
        };
      case 'eth_call':
        final to = args.first['to'] as String, data = args.first['data'] as String;
        if (data == Eip712.hex0x(Abi.selector('getOwners()'))) return changed == 'owners' ? '0x' : '0x1234';
        final expected = <String, BigInt>{
          'getThreshold()': BigInt.two,
          'owner()': BigInt.parse(_safe),
          'guardian()': BigInt.parse(StardustPilot.guardian),
          'paused()': to == _sale ? BigInt.one : BigInt.zero,
          'minter()': BigInt.parse(_bridge),
          'cap()': BigInt.from(1000000000) * _unit,
          'token()': BigInt.parse(_token),
          'signer()': BigInt.parse(chain.signer),
          'maxPerClaim()': _stock,
          'dailyMintCap()': _capacity,
          'pendingMaxPerClaim()': BigInt.zero,
          'pendingDailyMintCap()': BigInt.zero,
          'pendingLimitsAt()': BigInt.zero,
          'hardDailyCap()': BigInt.from(5000000) * _unit,
          'mintable()': chain.remaining!,
          'usdc()': BigInt.parse(StardustPilot.usdc),
          'treasury()': BigInt.parse(StardustPilot.treasury),
          'rate()': BigInt.from(2000),
          'pendingRate()': BigInt.zero,
          'dailyLimit()': BigInt.from(2000000) * _unit,
          'activated()': BigInt.zero,
          'pilotMonth()': BigInt.from(month),
          'pilotRecipient()': BigInt.parse(_safe),
          'PILOT_ID()': BigInt.parse(StardustPilot.id),
          'PILOT_AMOUNT()': _stock,
          'pilotRemaining()': _stock,
          'balanceOf(address)': BigInt.zero,
          'totalSupply()': BigInt.from(98524) * _unit,
          'statusOf(bytes32)': chain.used.contains(StardustPilot.id) ? BigInt.one : BigInt.zero,
        };
        final key = expected.keys.singleWhere((k) => data.startsWith(Eip712.hex0x(Abi.selector(k))));
        if (key == 'mintable()' && args.last == 'latest') {
          final action = duringProof;
          duringProof = null;
          action?.call();
        }
        final value = overrides[(key, args.last as String)];
        if (value != null) return _word(value);
        if (changed == key) return _word(expected[key]! + BigInt.one);
        return _word(expected[key]!);
      default:
        throw StateError('Unexpected RPC');
    }
  }

  StardustPilot? config(Map<String, String> options) => StardustPilot.from(
    options,
    rpc: RpcChain(_rpc, post: post),
    safeOwners: (raw) => raw == '0x1234',
    outstanding: () => owed,
    pause: (duration) async => pauses.add(duration),
  );

  StardustV2 open({bool enabled = true, int? retry}) {
    chain.finalizedSeconds = seconds;
    return StardustV2(
      config: StardustV2Config(chainId: 143, rpc: _rpc, token: _token, bridge: _bridge, signerKey: _signer, payerKey: _payer, fromBlock: 1000),
      chain: chain,
      payer: chain,
      walletOf: (id) => wallets[id],
      kinds: Kinds(wallets),
      dataDir: dir,
      alarm: alarms.add,
      pilot: enabled ? config({...env, if (retry != null) 'GHOST_STARDUST_PILOT_RETRY_AFTER': '$retry'}) : null,
      now: () => now,
    )..load();
  }
}

void main() {
  late _World world;
  setUp(() => world = _World());
  tearDown(() => world.dir.deleteSync(recursive: true));

  test('production deployment pins, claim ID, provider agreement, zero default and no configurable destination', () async {
    expect(Eip712.hex0x(keccak256(Eip712.unhex(_runtime))), StardustPilot.codeHash);
    expect(StardustPilot.id, '0xb1d50e672f969df7a38c1ab5942fc979f2d3c9a5569942fa451e1659f22dbd77');
    expect(world.config({}), isNull);
    for (final key in world.env.keys) {
      expect(() => world.config({...world.env}..remove(key)), throwsStateError);
    }
    for (final key in ['SALE', 'RUNTIME', 'MONTH', 'APPROVAL', 'RETRY_AFTER']) {
      expect(() => world.config({...world.env, 'GHOST_STARDUST_PILOT_$key': _user}), throwsStateError);
    }
    for (final size in [499999, 500000, 550000, 550001, 2500000]) {
      final limit = _word(BigInt.from(size) * _unit);
      expect(approvedStardustDailyLimit([limit, limit], 2), size == 500000);
      expect(approvedStardustDailyLimit([limit], 2), isFalse);
    }
    expect(approvedStardustDailyLimit([_word(_capacity), _word(_capacity + _stock)], 2), isFalse);
    await world.open(enabled: false).tick();
    expect(world.rpcCalls, 0);
    expect(world.chain.sent, isEmpty);
  });

  test('paced reads retry only a missing provider twice and never repeat a successful step', () async {
    world.unavailable = 'eth_getBlockByNumber';
    world.misses = 2;
    await world.open().tick();
    expect(world.chain.sent, hasLength(1));
    expect(world.calls[(_rpc.first, 'eth_getBlockByNumber')], 4);
    expect(world.calls[(_rpc.last, 'eth_getBlockByNumber')], 6);
    for (final url in _rpc) {
      expect(world.calls[(url, 'eth_getTransactionReceipt')], 1);
      expect(world.calls[(url, 'eth_getCode')], 1);
    }
    final backoffs = world.pauses.where((pause) => pause >= const Duration(seconds: 1));
    expect(backoffs.map((pause) => pause.inMilliseconds), [1000, 2000]);
    expect(world.pauses.length, greaterThan(45));
    expect(world.pauses.fold(Duration.zero, (sum, pause) => sum + pause), lessThan(const Duration(seconds: 30)));
  });

  test('an unavailable provider stops this preflight after three reads, without starting the journal', () async {
    world.unavailable = 'eth_call';
    world.misses = 100;
    await world.open().tick();
    expect(world.calls[(_rpc.first, 'eth_call')], 1);
    expect(world.calls[(_rpc.last, 'eth_call')], 3);
    expect(world.chain.sent, isEmpty);
    expect(world.history, isEmpty);
  });

  test('disagreement immediately ends reads even after recovering from a missing response', () async {
    world.unavailable = 'eth_chainId';
    world.misses = 1;
    world.bad = 'network';
    await world.open().tick();
    expect(world.calls[(_rpc.first, 'eth_chainId')], 1);
    expect(world.calls[(_rpc.last, 'eth_chainId')], 2);
    expect(world.rpcCalls, 3);
    expect(world.chain.sent, isEmpty);
    expect(world.history, isEmpty);
  });

  test('preflight with a nearly stale watcher block stops before approving any payment', () async {
    world.headerLag = 58;
    await world.open().tick();
    expect(world.calls[(_rpc.first, 'eth_getTransactionReceipt')], isNull);
    expect(world.history, isEmpty);
    expect(world.chain.sent, isEmpty);
  });

  test('December authorization uses the unchanged bridge and reserves exactly 50k until finality', () async {
    world.now = DateTime.utc(2026, 12, 30, 16);
    world.month = 202612;
    await world.open().tick();
    expect(world.history.single['month'], 202612);
    final waiting = world.open(enabled: false);
    expect(waiting.credit('a', 500000, 'reward', 'test'), isTrue);
    await waiting.tick();
    // One pilot claim in flight and only nine additional reward vouchers.
    expect(world.chain.sent, hasLength(10));
    world.chain
      ..mine()
      ..deepen();
    world.chain.remaining = BigInt.zero;
    await waiting.tick();
    expect(world.chain.balances[_user], BigInt.from(450000) * _unit);
    expect(world.chain.balances[_safe], _stock);
    expect(world.chain.sent, hasLength(10));
    expect(world.alarms, isEmpty);
  });

  test('a pending limit or increase on either side of the approval blocks stock', () async {
    for (final at in [_hex(999), _hex(1000), 'latest']) {
      for (final (name, value) in [
        ('dailyMintCap()', _capacity + _stock),
        ('maxPerClaim()', _stock + BigInt.one),
        ('pendingLimitsAt()', BigInt.one),
        ('pendingMaxPerClaim()', _stock),
        ('pendingDailyMintCap()', _capacity + _stock),
        if (at != _hex(999)) ('mintable()', _capacity - BigInt.one),
      ]) {
        world.overrides[(name, at)] = value;
        await world.open().tick();
        expect(world.chain.sent, isEmpty, reason: '$name at $at');
        expect(world.history, isEmpty);
        world.overrides.clear();
      }
    }
  });

  test('a user payout arriving during approval reads takes priority over a fully funded pilot', () async {
    final v = world.open();
    world.duringProof = () => v.credit('a', 250, 'reward', 'test');
    await v.tick();
    expect(world.chain.sent, hasLength(1));
    expect(world.history, isEmpty);
    world.chain
      ..mine()
      ..deepen();
    await v.tick();
    expect(world.chain.balances[_user], BigInt.from(250) * _unit);
    expect(world.chain.balances[_safe], isNull);
  });

  test('one durable pilot, no user rewards, watcher matches exact claim and zero-address transfer even after disabling', () async {
    final v = world.open();
    await v.tick();
    expect(world.chain.sent, hasLength(1));
    final pilot = world.history.single;
    expect(pilot['amount'], 50000);
    expect(pilot['to'], _safe);
    expect(pilot['approval'], _approval);
    expect(pilot['id'], StardustPilot.id);
    expect(pilot['tx'], world.chain.sent.single);
    expect(pilot['unissuedWhole'], '5000010');
    expect(world.ledger['mints'], isEmpty);
    await world.open().tick();
    expect(world.chain.sent, hasLength(1));
    world.chain
      ..mine()
      ..deepen();
    await world.open(enabled: false).tick();
    expect(world.alarms, isEmpty);
    expect(world.chain.balances[_safe], _stock);
    expect(world.history.single['claimedBlock'], 1004);
    expect(world.ledger['mints'], isEmpty);
    await world.open(retry: pilot['deadline'] as int).tick();
    expect(world.chain.sent, hasLength(1));
  });

  test('each failed proof blocks signing and submission', () async {
    for (final fault in [
      'network',
      'runtime',
      'hash',
      'revert',
      'sale',
      'removed',
      'recipient',
      'amount',
      'owners',
      'getThreshold()',
      'paused()',
      'dailyMintCap()',
      'owner()',
      'pilotMonth()',
      'pilotRecipient()',
      'PILOT_ID()',
      'pilotRemaining()',
      'rate()',
      'pendingRate()',
      'activated()',
      'treasury()',
      'usdc()',
      'balanceOf(address)',
      'statusOf(bytes32)',
    ]) {
      world.bad = fault;
      await world.open().tick();
      expect(world.history, isEmpty, reason: fault);
      expect(world.chain.sent, isEmpty, reason: fault);
    }
  });

  test('protects daily reward reserve, outstanding locked obligations, earlier reservations and the supply cap', () async {
    world.chain.remaining = _capacity - BigInt.one;
    await world.open().tick();
    world.chain.remaining = _capacity;
    world.owed = BigInt.from(995000000);
    await world.open().tick();
    world.owed = BigInt.zero;
    world.chain.used.add(StardustPilot.id);
    await world.open().tick();
    expect(world.history, isEmpty);
    expect(world.chain.sent, isEmpty);
  });

  test('waiting rewards go first, no simultaneous sale issue, original 500k/day budget survives restart', () async {
    final v = world.open();
    expect(v.credit('a', 550000, 'reward', 'test'), isTrue);
    await v.tick();
    expect(world.history, isEmpty);
    // credit schedules one tick and the explicit tick adds a second pass.
    expect(world.chain.sent, hasLength(10));
    world.chain
      ..mine()
      ..deepen();
    await v.tick();
    expect(world.chain.sent, hasLength(10));
    world.chain
      ..mine()
      ..deepen();
    await world.open().tick();
    expect(world.chain.balances[_user], StardustPilot.rewardUnits);
    expect(world.chain.sent, hasLength(10));
    expect(world.history, isEmpty);
    world.now = world.now.add(const Duration(hours: 2, minutes: 12));
    await world.open().tick();
    expect(world.chain.sent, hasLength(10));
    world.now = world.now.add(const Duration(minutes: 12));
    await world.open().tick();
    expect(world.chain.sent, hasLength(11));
    expect(world.history, isEmpty);
  });

  test('unknown broadcast never auto-retries, operator retry needs a finalized expiry and always reuses the id', () async {
    world.chain.refuseSends = true;
    await world.open().tick();
    final deadline = world.history.single['deadline'] as int;
    world.chain.refuseSends = false;
    await world.open(retry: deadline).tick();
    world.now = world.now.add(const Duration(minutes: 20));
    await world.open().tick();
    await world.open(retry: deadline + 1).tick();
    expect(world.chain.sent, isEmpty);
    await world.open(retry: deadline).tick();
    expect(world.chain.sent, hasLength(1));
    expect(world.history, hasLength(2));
    expect(world.history.every((e) => e['id'] == StardustPilot.id), isTrue);
  });

  test('deadline never crosses the month and a later month needs fresh Safe approval', () async {
    world.now = DateTime.utc(2027, 1, 31, 23, 58);
    world.chain.refuseSends = true;
    await world.open().tick();
    final deadline = world.history.single['deadline'] as int;
    expect(deadline, DateTime.utc(2027, 2).millisecondsSinceEpoch ~/ 1000 - 1);
    world.now = DateTime.utc(2027, 2, 1, 0, 1);
    world.chain.refuseSends = false;
    await world.open(retry: deadline).tick();
    expect(world.chain.sent, isEmpty);
    world.month = 202702;
    await world.open(retry: deadline).tick();
    expect(world.chain.sent, isEmpty);
    world.approval = _hash;
    await world.open(retry: deadline).tick();
    expect(world.chain.sent, hasLength(1));
  });

  test('malformed or repurposed pilot ledger fails closed', () async {
    await world.open().tick();
    final j = world.ledger;
    j['salePilot'].single['to'] = _user;
    world.file.writeAsStringSync(jsonEncode(j));
    expect(world.open().broken, isTrue);
  });

  test('matching bridge id without proof of token delivery stops the normal watcher', () async {
    await world.open().tick();
    final chain = world.chain;
    chain.deepen(1);
    chain.log(_bridge, [StardustV2.claimedTopic, StardustPilot.id, _word(BigInt.parse(_safe))], _word(_stock), chain.sent.single);
    chain.deepen(3);
    final v = world.open(enabled: false);
    await v.tick();
    expect(v.stopped, isNotNull);
    expect(world.alarms, hasLength(1));
  });
}
