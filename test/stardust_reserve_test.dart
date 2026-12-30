import 'dart:convert';
import 'dart:io';

import 'package:ghost_relay/eip712.dart';
import 'package:ghost_relay/secp256k1.dart';
import 'package:ghost_relay/stardust_bridge.dart';
import 'package:ghost_relay/stardust_v2.dart';
import 'package:test/test.dart';

import 'stardust_v2_test.dart' show FakeChain, Kinds;

const _sale = StardustReserve.sale, _reserve = StardustReserve.address;
const _token = StardustPilot.token, _bridge = StardustPilot.replacement;
const _rpc = ['https://one.example', 'https://two.example'];
const _env = {'GHOST_STARDUST_RESERVE_MONTH': '202701'};
final _keys = List.generate(32, (i) => i + 1);
final _payer = List.generate(32, (i) => i + 50);
String _hex(int n) => '0x${n.toRadixString(16)}';
String _word(BigInt n) => Eip712.hex0x(Eip712.uintWord(n));
final _size = StardustReserve.chunk;

class _World {
  final dir = Directory.systemTemp.createTempSync('stardust-stock-');
  final now = DateTime.utc(2027, 1, 9, 12);
  int get seconds => now.millisecondsSinceEpoch ~/ 1000;
  final chain = FakeChain(token: _token, bridge: _bridge, signer: Secp256k1.addressOfScalar(_keys), address: Secp256k1.addressOfScalar(_payer))
    ..network = 143
    ..block = 140000003
    ..remaining = StardustReserve.daily;
  late final ledger = File('${dir.path}/stardust_v2.json');
  Map get data => jsonDecode(ledger.readAsStringSync()) as Map;
  String? change;
  final alarms = <String>[];
  final code = {
    for (final pair in [(_bridge, 'newbridge'), (_reserve, 'stock'), (_sale, 'nextsale')])
      pair.$1: File('test/fixtures/stardust_${pair.$2}.hex').readAsStringSync().trim(),
  };

  Future<Object?> post(String url, Map<String, Object?> query) async {
    final params = query['params'] as List;
    switch (query['method']) {
      case 'eth_chainId':
        return '0x8f';
      case 'eth_getBlockByNumber':
        return {'number': params.first == 'finalized' ? _hex(chain.block - 3) : params.first, 'timestamp': _hex(seconds), 'hash': '0x${'fa' * 32}'};
      case 'eth_getCode':
        return change == 'runtime' && url == _rpc.last ? '0x00' : code[params.first]!;
      case 'eth_call':
        final input = params.first['data'] as String;
        if (input == Eip712.hex0x(Abi.selector('getOwners()'))) return '0x1234';
        final expected = <String, BigInt>{
          'getThreshold()': BigInt.two,
          'due()': _size * BigInt.from(3),
          'issued()': BigInt.zero,
          'month()': BigInt.from(202701),
          'bridge()': BigInt.parse(_bridge),
          'sale()': BigInt.parse(_sale),
          'dailyLimit()': _size * BigInt.from(3),
          'treasury()': BigInt.parse(StardustPilot.treasury),
          'rate()': BigInt.from(2000),
          'usdc()': BigInt.parse(StardustPilot.usdc),
          'cap()': BigInt.from(1000000000) * StardustV2.unit,
          'minter()': BigInt.parse(_bridge),
          'pendingMinter()': BigInt.zero,
          'pendingSigner()': BigInt.zero,
          'signer()': BigInt.parse(chain.signer),
          'maxPerClaim()': _size,
          'dailyMintCap()': StardustReserve.daily,
          'hardDailyCap()': StardustReserve.daily,
          'owner()': BigInt.parse(StardustPilot.safe),
          'pendingOwner()': BigInt.zero,
          'guardian()': BigInt.parse(StardustPilot.guardian),
          'paused()': BigInt.zero,
          'totalSupply()': change == 'supply' ? BigInt.from(999999999) * StardustV2.unit : BigInt.zero,
          'expires()': BigInt.from(DateTime.utc(2027, 2, 1).millisecondsSinceEpoch ~/ 1000),
          'statusOf(bytes32)': BigInt.zero,
          'mintable()': chain.remaining!,
        };
        final k = expected.keys.singleWhere((k) => input.startsWith(Eip712.hex0x(Abi.selector(k))));
        return _word(expected[k]! + (change == k ? BigInt.one : BigInt.zero));
      default:
        throw StateError('Unexpected RPC');
    }
  }

  StardustReserve? stock(Map<String, String> env) => StardustReserve.from(
    env,
    rpc: RpcChain(_rpc, post: post),
    safeOwners: (s) => s == '0x1234',
    outstanding: () => BigInt.zero,
    pause: (d) async {},
  );
  StardustV2 open({bool enabled = true}) {
    chain.finalizedSeconds = seconds;
    if (!ledger.existsSync()) ledger.writeAsStringSync(jsonEncode({'v': 2, 'scanned': 139999999, 'scanOf': '143|$_token|$_bridge', 'mints': []}));
    return StardustV2(
      config: StardustV2Config(
        chainId: 143,
        rpc: _rpc,
        token: _token,
        bridge: _bridge,
        signerKey: _keys,
        payerKey: _payer,
        fromBlock: 140000000,
        maxPerClaim: 500000,
      ),
      chain: chain,
      payer: chain,
      now: () => now,
      walletOf: (id) => null,
      kinds: Kinds({}),
      dataDir: dir,
      alarm: alarms.add,
      reserve: enabled ? stock(_env) : null,
    )..load();
  }

  void mine({bool missing = false}) {
    chain.block = 140000001;
    for (var i = 0; i < 3; i++) {
      final to = _word(BigInt.parse(_reserve)), amount = _word(_size);
      chain.log(_bridge, [StardustV2.claimedTopic, StardustReserve.voucherId(i), to], amount, chain.sent.single);
      if (!missing || i != 1) chain.log(_token, [StardustV2.transferTopic, _word(BigInt.zero), to], amount, chain.sent.single);
    }
    chain.deepen();
  }
}

void main() {
  late _World w;
  setUp(() => w = _World());
  tearDown(() => w.dir.deleteSync(recursive: true));

  test('off by default, no simultaneous pilot, fixed Solidity voucher IDs', () {
    expect(w.stock({}), isNull);
    expect(() => w.stock({..._env, 'GHOST_STARDUST_PILOT_OBSOLETE': '1'}), throwsStateError);
    expect(() => w.stock({..._env, 'GHOST_STARDUST_PILOT_SALE': StardustPilot.address}), throwsStateError);
    expect(() => w.stock({'GHOST_STARDUST_RESERVE_MONTH': '202713'}), throwsStateError);
    expect(StardustReserve.voucherId(0), '0x0a67b0c1c48fd1ed0856b0f384ef7569fecd4c34aa4ab7366e8ae2d77c85a885');
  });

  test('one persisted attempt across restarts, three distinct mint receipts, no reward debit', () async {
    await w.open().tick();
    expect(w.chain.sent, hasLength(1));
    expect(w.data['reserveRounds'].single['count'], 3);
    await w.open().tick();
    expect(w.chain.sent, hasLength(1));
    w.mine();
    final watcher = w.open(enabled: false);
    await watcher.tick();
    expect(watcher.stopped, isNull);
    expect(w.data['reserveRounds'].single['claims'], hasLength(3));
    expect(w.data.containsKey('rewardBudget'), isFalse);
    expect(w.open().broken, isFalse);
  });
  test('each claim needs its own adjacent mint', () async {
    final v = w.open();
    await v.tick();
    w.mine(missing: true);
    await v.tick();
    expect(v.stopped, isNotNull);
    expect(w.alarms, isNotEmpty);
  });
  test('no allocation if even one base unit of reward capacity would be consumed', () async {
    w.chain.remaining = StardustReserve.daily - BigInt.one;
    await w.open().tick();
    expect(w.chain.sent, isEmpty);
    expect(w.data.containsKey('reserveRounds'), isFalse);
  });
  for (final field in ['runtime', 'treasury()', 'minter()', 'month()', 'statusOf(bytes32)', 'supply', 'issued()', 'rate()']) {
    test('refuse unexpected $field before submission', () async {
      w.change = field;
      await w.open().tick();
      expect(w.chain.sent, isEmpty);
      expect(w.data.containsKey('reserveRounds'), isFalse);
    });
  }
}
