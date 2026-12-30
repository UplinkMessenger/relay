import 'dart:convert';
import 'dart:io';

import 'package:ghost_relay/eip712.dart';
import 'package:ghost_relay/relay_proofs.dart';
import 'package:ghost_relay/rewards.dart';
import 'package:ghost_relay/stardust_bridge.dart';
import 'package:ghost_relay/stardust_mainnet.dart';
import 'package:ghost_relay/stardust_v2.dart' show StardustSend;
import 'package:test/test.dart';

const first = ProofWords.firstDay;
const last = first - 1;
const target = ProofWords.contract;
const day = '2026-12-30';
const archive = '2026-12-29';

class _Payer implements StardustSend {
  @override
  String get address => stardustGasWallet;
  final sent = <String>[];
  @override
  Future<String?> send(String to, List<int> data, int gas) async {
    sent.add(to);
    return '0x${'ee' * 32}';
  }
}

Map<String, dynamic> record(int n) => {
  'n': n,
  'day': ProofWords.dayName(n),
  'chain': n < first ? 10143 : 143,
  'contract': n < first ? ProofWords.source : target,
  'posted': false,
  'watchersRoot': Eip712.hex0x(ProofWords.word(BigInt.one)),
  'watchers': [],
  'payouts': {'rows': [], 'total': 0, 'root': Eip712.hex0x(ProofWords.word(BigInt.zero))},
};

void main() {
  late Directory dir;
  late _Payer payer;
  late BigInt? latest;
  final now = DateTime.utc(2026, 12, 31, 4);
  File file(String name) => File('${dir.path}/proofs/day-$name.json');
  File ledger() => File('${dir.path}/rewards.json');
  setUp(() {
    dir = Directory.systemTemp.createTempSync('mainnet-proofs-');
    payer = _Payer();
    latest = BigInt.from(last);
  });
  tearDown(() => dir.deleteSync(recursive: true));

  ProofWatcher watcher({bool old = false}) => ProofWatcher(
    dataDir: dir,
    chainId: old ? 10143 : 143,
    contract: old ? ProofWords.source : target,
    targets: () async => [],
    now: () => now,
  );

  ProofKeeper keeper() => ProofKeeper(
    dataDir: dir,
    chainId: 143,
    contract: target,
    watcherHosts: ['example.invalid'],
    receipt: (_) async => null,
    payer: payer,
    now: () => now,
    fetch: (_) async => null,
    read: (to, data) async {
      expect(to, target);
      final call = Eip712.hex0x(data);
      if (call == Eip712.hex0x(ProofWords.call('lastDay()', const []))) return latest;
      if (call == Eip712.hex0x(ProofWords.quorumCall())) return BigInt.from(5);
      if (call == Eip712.hex0x(ProofWords.payoutRootCall(first))) return BigInt.zero;
      if (call == Eip712.hex0x(ProofWords.watchersRootCall(first))) return BigInt.one;
      fail('unexpected read $call');
    },
  )..start(timer: false);

  test('signature domain follows the imported day, never an arbitrary contract in a file', () {
    expect(ProofWords.dayNumber(day), first);
    expect(ProofWords.dayNumber(archive), last);
    final old = record(last), live = record(first);
    expect(ProofWords.verificationDomain(old, last), ProofWords.domain(chainId: 10143, contract: ProofWords.source));
    expect(ProofWords.verificationDomain(live, first), ProofWords.domain(chainId: 143, contract: target));
    expect(ProofWords.verificationDomain(old, first), isNull);
    expect(ProofWords.verificationDomain({...live, 'contract': ProofWords.source}, first), isNull);
    expect(ProofWords.verificationDomain({...live, 'chain': 10143}, first), isNull);
    expect(ProofWords.verificationDomain({...old, 'day': day}, last), isNull);
    expect(ProofWords.verificationDomain(record(20799), 20799), isNull);
  });

  test('a watcher reuses its identity, preserves old signatures and signs new days only for mainnet', () {
    expect(() => watcher().start(timer: false), throwsStateError);
    final old = watcher(old: true)..start(timer: false);
    final original = old.seal(last);
    old.stop();
    final current = watcher()..start(timer: false);
    expect(current.address, old.address);
    expect(() => current.seal(last), throwsStateError);
    final live = current.seal(first);
    final domain = ProofWords.verificationDomain(record(first), first)!;
    expect(ProofCheck.watcherDay(live.toJson(), first, domain), isNotNull);
    final legacy = ProofWords.verificationDomain(record(last), last)!;
    expect(ProofCheck.watcherDay(live.toJson(), first, legacy), isNull);
    current.seal(first + ProofWatcher.keepDays + 2);
    expect(current.served(archive), original.toJson());
    expect(ProofCheck.watcherDay(current.served(archive), last, legacy), isNotNull);
    current.stop();
  });

  test('archived rows are read-only even when their receipt was lost', () async {
    final k = keeper();
    file(archive).writeAsStringSync(jsonEncode(record(last)));
    expect(await k.settled(archive), isTrue);
    expect(await k.seenOf(archive), isNull);
    expect(() => k.closed(archive, []), throwsStateError);
    await k.tick();
    expect(k.dayOf(archive), record(last));
    expect(payer.sent, isEmpty);
  });

  test('posting never retries a confirmed day with an empty payout root', () async {
    final k = keeper();
    latest = BigInt.from(first);
    file(day).writeAsStringSync(jsonEncode(record(first)));
    await k.tick();
    expect(k.dayOf(day)!['posted'], isTrue);
    expect(payer.sent, isEmpty);
  });

  test('a local proof blocks repeated credits, wrong domain defers both payment and post', () async {
    final k = keeper();
    expect(await k.settled(day), isFalse);
    file(day).writeAsStringSync(jsonEncode(record(first)));
    expect(await k.settled(day), isTrue);
    expect(() => k.closed(day, []), throwsStateError);
    file(day).writeAsStringSync(jsonEncode({...record(first), 'chain': 10143}));
    expect(await k.settled(day), isNull);
    await k.tick();
    expect(payer.sent, isEmpty);
    file(day).writeAsStringSync('{');
    expect(await k.settled(day), isNull);
  });

  Rewards rewards(ProofKeeper k) => Rewards(
    dataDir: dir,
    here: (_) => true,
    now: () => now,
    alreadySettled: k.settled,
    seenOf: k.seenOf,
    give: (to, n, why) => fail('duplicate credit'),
    earn: (to, n, why, ref) => fail('duplicate held credit'),
    onClosed: (_, rows) => fail('already closed or unavailable'),
  );

  test('restored queues preserve paid totals, defer on missing quorum or RPC, and skip old and posted days', () async {
    final k = keeper();
    final row = {'relay': 'aa' * 16, 'host': 'example.invalid', 'to': 'user', 'since': 1, 'day': day, 'paid': 83, 'last': 5};
    ledger().writeAsStringSync(
      jsonEncode({
        'relays': [row],
        'waiting': [
          for (final d in [archive, day])
            {
              'day': d,
              'relays': [row],
            },
        ],
      }),
    );
    final r = rewards(k);
    await r.start();
    addTearDown(r.stop);
    Map saved() => jsonDecode(ledger().readAsStringSync()) as Map;
    latest = null;
    await r.settle();
    expect((saved()['waiting'] as List).single['day'], day);
    latest = BigInt.from(last - 1);
    expect(await k.settled(day), isNull);
    latest = BigInt.from(last);
    await r.settle();
    expect((saved()['waiting'] as List).single['day'], day);
    latest = BigInt.from(first);
    await r.settle();
    expect(saved().containsKey('waiting'), isFalse);
    expect((saved()['relays'] as List).single['paid'], 83);
    expect((saved()['relays'] as List).single['last'], 5);
  });

  test('missing or damaged rewards state stops the mainnet keeper', () async {
    final k = keeper();
    await expectLater(rewards(k).start(), throwsStateError);
    ledger().writeAsStringSync('{');
    await expectLater(rewards(k).start(), throwsStateError);
    expect(ledger().readAsStringSync(), '{');
  });

  test('two providers must agree on deployment, network, Safe, payer and history', () async {
    final config = ProofsConfig.from({'GHOST_PROOFS': '1', 'GHOST_PROOFS_CONTRACT': target})!;
    final fields = {
      'owner()': stardustSafe,
      'keeper()': stardustGasWallet,
      'HISTORY_HASH()': ProofWords.history,
      'FIRST_MAINNET_DAY()': '$first',
      'lastDay()': '$last',
      'quorum()': '5',
    };
    Future<void> check({String? wrong, String address = stardustGasWallet}) => verifyMainnetProofs(
      config,
      address,
      RpcChain(
        ['a', 'b'],
        post: (url, body) async {
          if (body['method'] == 'eth_chainId') return wrong == 'chain' && url == 'b' ? '0x279f' : '0x8f';
          expect(body['method'], 'eth_call');
          final params = body['params'] as List;
          expect(params.last, 'finalized');
          final call = params.first as Map;
          expect(call['to'], target);
          final field = fields.keys.singleWhere((name) => Eip712.hex0x(ProofWords.call(name, const [])) == call['data']);
          return Eip712.hex0x(ProofWords.word(wrong == field && url == 'b' ? BigInt.zero : BigInt.parse(fields[field]!)));
        },
      ),
    );
    await check();
    await expectLater(check(address: stardustSafe), throwsStateError);
    for (final field in ['chain', ...fields.keys]) {
      await expectLater(check(wrong: field), throwsStateError);
    }
  });
}
