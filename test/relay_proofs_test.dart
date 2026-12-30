import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:ghost_relay/eip712.dart';
import 'package:ghost_relay/files.dart';
import 'package:ghost_relay/p256.dart';
import 'package:ghost_relay/relay.dart';
import 'package:ghost_relay/relay_proofs.dart';
import 'package:ghost_relay/rewards.dart';
import 'package:ghost_relay/secp256k1.dart';
import 'package:ghost_relay/sha256.dart';
import 'package:ghost_relay/stardust_v2.dart' show StardustSend;
import 'package:test/test.dart';

/// Relay proofs (relay_proofs.dart; the app's docs/payments/relay-proofs.md): what is hashed and signed is the contract's
/// (UplinkMessenger/contracts test/RelayProofs.t.sol holds it to the same vector), a watcher's day holds or is refused
/// whole, and rewards pay only relays a quorum of watchers saw up.

List<int> key(int n) => [...List.filled(31, 0), n];

/// Lets the ticks that [ProofKeeper.closed] starts run to their end.
Future<void> settled() => Future<void>.delayed(const Duration(milliseconds: 20));
const chain = 10143, contract = '0x5fbdb2315678afecb367f032d93f642f64180aa3', day = 20454;

/// A relay somewhere, answering `/reward?c=` signed by the key its name is made from.
class Far {
  Far(int n, this.to) : scalar = List.generate(32, (i) => (n * 53 + i * 3 + 1) & 0xff) {
    pub = P256.publicOf(scalar);
  }
  final List<int> scalar;
  late final List<int> pub;
  final String to;
  int _n = 1;
  String get name => hexOf(sha256(pub).sublist(0, 16));
  Map<String, dynamic> card(String? c) {
    if (c == null) return {'relay': name, 'to': to};
    final sig = P256.sign(scalar, utf8.encode(RewardCard.words(c, name, to)), sha256([...scalar, _n++]));
    return {'relay': name, 'to': to, 'c': c, 'key': base64Encode(pub), 'sig': base64Encode(sig)};
  }
}

/// A keeper's account, signing a claim as the app does.
class Keeper {
  Keeper(int n) : scalar = List.generate(32, (i) => (n * 29 + i * 5 + 3) & 0xff) {
    pub = P256.publicOf(scalar);
  }
  final List<int> scalar;
  late final List<int> pub;
  int _n = 1;
  String get id => hexOf(sha256(pub).sublist(0, 16));
  Map<String, String> signed(String method, String path, List<int> body, int time) {
    final words = Files.signedWords(method, path, time, hexOf(sha256(body)));
    final nonce = sha256([...scalar, _n++, ...utf8.encode(words)]);
    return {'x-ghost-key': base64Encode(pub), 'x-ghost-time': '$time', 'x-ghost-sig': base64Encode(P256.sign(scalar, utf8.encode(words), nonce))};
  }
}

class FakePayer implements StardustSend {
  final sent = <(String, List<int>, int)>[];
  @override
  String get address => Secp256k1.addressOfScalar(key(7));
  @override
  Future<String?> send(String to, List<int> data, int gas) async {
    sent.add((to, data, gas));
    return '0x${'ab' * 32}';
  }
}

WatcherDay signedDay(int n, List<Observation> obs, {int d = day}) {
  final a = Secp256k1.addressOfScalar(key(n));
  final leaves = [for (final o in obs) ProofWords.observationLeaf(d, a, o)];
  final root = ProofWords.root(leaves);
  final sig = Secp256k1.signDigest(key(n), ProofWords.dayRootDigest(ProofWords.domain(chainId: chain, contract: contract), d, a, root, obs.length));
  return WatcherDay(day: d, watcher: a, root: root, sig: sig, leaves: obs);
}

void main() {
  final domain = ProofWords.domain(chainId: chain, contract: contract);
  List<Observation> two() => [Observation(relay: 'aa' * 16, looks: 144, up: 140, linked: 144, carried: 123456), Observation(relay: 'bb' * 16, looks: 144, up: 10)];

  group('the words', () {
    test('are the contract\'s: the vector RelayProofs.t.sol takes', () {
      expect(Eip712.hex0x(domain), '0x672b99d026eee43d188bf0346f4fcafc60f86a83f238f97a6c586dd9f2912a4b');
      final w2 = signedDay(2, two());
      expect(w2.watcher, '0x2b5ad5c4795c026514f8317c7a215e218dccd6cf');
      expect(Eip712.hex0x(w2.hashes.first), '0xa3ada616f716fe3b2ff897118a55d78fdf6707902b48cb5bfff521f2249a9507');
      expect(Eip712.hex0x(w2.root), '0x02b6935052340a302ad8372d0a05ba7079cfd285c6e7552c73ce918718916e18');
      expect(
        Eip712.hex0x(ProofWords.dayRootDigest(domain, day, w2.watcher, w2.root, 2)),
        '0xeec70d9c65c1034aad5ca6151b822f40aef2a1ebe0b57f3e67b263d2b172197f',
      );
      final ws = [w2, signedDay(3, two())]..sort((a, b) => a.watcher.compareTo(b.watcher));
      expect(Eip712.hex0x(ProofCheck.watchersRoot(ws)), '0x87d52780778bb71ab4b96f8478b191fc3855f8de65749374b995b84eb864f168');
      final p = Payout(relay: 'aa' * 16, amount: 21, seen: 2, probes: 144, up: 140, people: 3, counted: 10 << 20);
      expect(Eip712.hex0x(ProofWords.payoutLeaf(day, p)), '0x502fa005fb19ec32f8f19952607ad32127e865b6e07ca68e702d357bce1699aa');
      final q = Payout(relay: 'bb' * 16, amount: 0, seen: 0, probes: 144, up: 10, people: 0, counted: 0);
      final pr = ProofWords.root([ProofWords.payoutLeaf(day, p), ProofWords.payoutLeaf(day, q)]);
      expect(Eip712.hex0x(pr), '0xa7ef442c0ab84568e57d196fd13dc55835bfde77fe5249e39d5d45dd4861ac95');
      // The call the contract's test sends as it is.
      expect(Eip712.hex0x(ProofWords.postDayCall(day, ws, pr, 2, 21)).substring(0, 74), '0xd04716aa0000000000000000000000000000000000000000000000000000000000004fe6');
    });

    test('every leaf of trees of 1 to 17 proves, and no other', () {
      for (var n = 1; n <= 17; n++) {
        final leaves = [for (var i = 0; i < n; i++) sha256([n, i])];
        final root = ProofWords.root(leaves);
        for (var i = 0; i < n; i++) {
          expect(ProofWords.verify(leaves[i], ProofWords.proof(leaves, i), root), isTrue, reason: '$i of $n');
          expect(ProofWords.verify(sha256([99, i]), ProofWords.proof(leaves, i), root), isFalse);
        }
      }
      expect(ProofWords.root(const []), List.filled(32, 0));
    });

    test('a day\'s number is the contract\'s', () {
      expect(ProofWords.dayNumber('2026-01-01'), 20454);
      expect(ProofWords.dayName(20454), '2026-01-01');
    });
  });

  group('a watcher\'s day', () {
    Map<String, Object?> json(WatcherDay w) => jsonDecode(jsonEncode(w.toJson())) as Map<String, Object?>;

    test('holds as signed', () {
      final w = ProofCheck.watcherDay(json(signedDay(2, two())), day, domain);
      expect(w, isNotNull);
      expect(w!.leaves.length, 2);
    });

    test('is refused whole where anything in it was changed', () {
      final good = json(signedDay(2, two()));
      Map<String, Object?> changed(void Function(Map<String, Object?> j) f) {
        final j = jsonDecode(jsonEncode(good)) as Map<String, Object?>;
        f(j);
        return j;
      }

      // More answers than it saw.
      expect(ProofCheck.watcherDay(changed((j) => ((j['leaves'] as List)[1] as Map)['up'] = 144), day, domain), isNull);
      // A leaf dropped (a relay it saw down, hidden), with the root left alone.
      expect(ProofCheck.watcherDay(changed((j) => (j['leaves'] as List).removeAt(1)), day, domain), isNull);
      // Another day.
      expect(ProofCheck.watcherDay(good, day + 1, domain), isNull);
      // Another contract's or chain's domain.
      expect(ProofCheck.watcherDay(good, day, ProofWords.domain(chainId: 143, contract: contract)), isNull);
      // Signed by another key than the one it names.
      expect(ProofCheck.watcherDay(changed((j) => j['watcher'] = Secp256k1.addressOfScalar(key(3))), day, domain), isNull);
      // A relay twice, or out of order.
      final twice = signedDay(2, [Observation(relay: 'aa' * 16, looks: 144, up: 144), Observation(relay: 'aa' * 16, looks: 144, up: 144)]);
      expect(ProofCheck.watcherDay(json(twice), day, domain), isNull);
      final backwards = signedDay(2, two().reversed.toList());
      expect(ProofCheck.watcherDay(json(backwards), day, domain), isNull);
    });
  });

  group('a watcher', () {
    late Directory dir;
    setUp(() async => dir = await Directory.systemTemp.createTemp('ghost-proofs-watch'));
    tearDown(() => dir.delete(recursive: true));

    test('looks every ten minutes, counts only signed answers, and signs the day when it ends', () async {
      final up = Far(1, 'ab' * 16), stub = Far(2, 'ab' * 16), down = Far(3, 'ab' * 16);
      var now = DateTime.utc(2026, 1, 1);
      final w = ProofWatcher(
        dataDir: dir,
        chainId: chain,
        contract: contract,
        targets: () async => [(relay: up.name, host: 'up.example'), (relay: stub.name, host: 'stub.example'), (relay: down.name, host: 'down.example')],
        linked: (r) => r == up.name,
        fetch: (u) async => switch (u.host) {
          'up.example' => up.card(u.queryParameters['c']),
          'stub.example' => stub.card(null), // a file: never signed
          _ => null,
        },
        now: () => now,
      )..start(timer: false);
      for (var i = 0; i < 144; i++) {
        await w.tick();
        w.carried(up.name, 1000);
        now = now.add(const Duration(minutes: 10));
      }
      expect(w.served('2026-01-01'), isNull, reason: 'not sealed while the day is on');
      await w.tick();
      final j = w.served('2026-01-01');
      final got = ProofCheck.watcherDay(jsonDecode(jsonEncode(j)), day, domain)!;
      expect(got.watcher, w.address);
      final by = {for (final o in got.leaves) o.relay: o};
      expect(by[up.name]!.looks, 144);
      expect(by[up.name]!.up, 144);
      expect(by[up.name]!.linked, 144);
      expect(by[up.name]!.carried, 144000);
      expect(by[up.name]!.sawUp, isTrue);
      expect(by[stub.name]!.up, 0, reason: 'a static /reward answers nothing it can be held to');
      expect(by[down.name]!.up, 0);

      // Its key is kept: started again, it is the same watcher.
      final again = ProofWatcher(dataDir: dir, chainId: chain, contract: contract, targets: () async => const [], now: () => now)..start(timer: false);
      expect(again.address, w.address);
      expect(File('${dir.path}/proofs/watcher.key').readAsStringSync(), isNot(contains(w.address.substring(2))));
    });

    test('a relay that never answers holds up one look, not the round', () async {
      final up = Far(1, 'ab' * 16), slow = Far(2, 'ab' * 16);
      final w = ProofWatcher(
        dataDir: dir,
        chainId: chain,
        contract: contract,
        targets: () async => [(relay: slow.name, host: 'slow.example'), (relay: up.name, host: 'up.example')],
        fetch: (u) => u.host == 'up.example' ? Future.value(up.card(u.queryParameters['c'])) : Completer<Map<String, dynamic>?>().future,
        now: () => DateTime.utc(2026, 1, 1),
        look: const Duration(milliseconds: 200),
        // The silent relay still has to time out. Scheduling a quick answer on a busy
        // runner must not put it into backoff before the second look.
        elapsedForTests: (relay) => relay == up.name ? Duration.zero : const Duration(milliseconds: 200),
      )..start(timer: false);
      final clock = Stopwatch()..start();
      await w.tick();
      await w.tick();
      expect(clock.elapsed, lessThan(const Duration(seconds: 2)));
      final today = jsonDecode(File('${dir.path}/proofs/watch-today.json').readAsStringSync()) as Map;
      final by = {for (final o in today['leaves'] as List) (o as Map)['relay']: o};
      expect(by[up.name]!['up'], 2);
      expect(by[slow.name]!['looks'], 1, reason: 'slow once, it sits out the next round');
      expect(by[slow.name]!['up'], 0);
    });

    test('backs off relays whose looks are slow, so many of them can\'t crowd out the rest', () async {
      final good = Far(1, 'ab' * 16);
      final pits = [for (var i = 0; i < 160; i++) 'c${i.toString().padLeft(3, '0')}'.padRight(32, '0')];
      var quick = <String>{};
      final w = ProofWatcher(
        dataDir: dir,
        chainId: chain,
        contract: contract,
        targets: () async => [(relay: good.name, host: 'good.example'), for (final p in pits) (relay: p, host: '$p.example')],
        fetch: (u) async => u.host == 'good.example' ? good.card(u.queryParameters['c']) : null,
        // A sixth of the 120 ms limit is the boundary. Only slower looks back off.
        elapsedForTests: (relay) => Duration(milliseconds: relay == good.name || quick.contains(relay) ? 20 : 21),
        now: () => DateTime.utc(2026, 1, 1),
        look: const Duration(milliseconds: 120),
      )..start(timer: false);
      for (var i = 0; i < 12; i++) {
        await w.tick();
      }
      Map<Object?, Object?> leaves() => {
        for (final o in (jsonDecode(File('${dir.path}/proofs/watch-today.json').readAsStringSync()) as Map)['leaves'] as List) (o as Map)['relay']: o,
      };
      var by = leaves();
      expect((by[good.name] as Map)['looks'], 12, reason: 'looked at every round');
      expect((by[good.name] as Map)['up'], 12);
      for (final p in pits) {
        expect((by[p] as Map)['looks'], lessThanOrEqualTo(4), reason: 'a tarpit sits out 1, 2, 4, 8 … rounds');
      }
      // One that answers quickly again is back every round once its time out ends.
      quick = {pits.first};
      for (var i = 0; i < 40; i++) {
        await w.tick();
      }
      by = leaves();
      expect((by[pits.first] as Map)['looks'], greaterThan(30));
      expect((by[pits.last] as Map)['looks'], lessThanOrEqualTo(6));
    });

    test('goes on looking at a relay the list stops naming', () async {
      final a = Far(1, 'ab' * 16), b = Far(2, 'ab' * 16);
      var list = [(relay: a.name, host: 'a.example'), (relay: b.name, host: 'b.example')];
      final w = ProofWatcher(
        dataDir: dir,
        chainId: chain,
        contract: contract,
        targets: () async => list,
        fetch: (u) async => (u.host == 'a.example' ? a : b).card(u.queryParameters['c']),
        now: () => DateTime.utc(2026, 1, 1),
      )..start(timer: false);
      await w.tick();
      list = [(relay: a.name, host: 'a.example')];
      await w.tick();
      w.stop();
      // Kept across a restart too.
      final again = ProofWatcher(dataDir: dir, chainId: chain, contract: contract, targets: () async => list, fetch: (u) async => (u.host == 'a.example' ? a : b).card(u.queryParameters['c']), now: () => DateTime.utc(2026, 1, 1))..start(timer: false);
      await again.tick();
      final today = jsonDecode(File('${dir.path}/proofs/watch-today.json').readAsStringSync()) as Map;
      final by = {for (final o in today['leaves'] as List) (o as Map)['relay']: o};
      expect(by[b.name]!['up'], 3, reason: 'still looked at after the list dropped it');
    });

    test('makes its key readable by this user alone', () {
      ProofWatcher(dataDir: dir, chainId: chain, contract: contract, targets: () async => const []).start(timer: false);
      if (!Platform.isWindows) expect(File('${dir.path}/proofs/watcher.key').statSync().mode & 0x1ff, 0x180);
      expect(File('${dir.path}/proofs/watcher.key.tmp').existsSync(), isFalse);
    });
  });

  group('the keeper', () {
    late Directory dir;
    setUp(() async => dir = await Directory.systemTemp.createTemp('ghost-proofs-keep'));
    tearDown(() => dir.delete(recursive: true));

    ProofKeeper keeper(
      Map<String, Map<String, Object?>?> served, {
      required DateTime Function() now,
      Set<String>? watchers,
      BigInt? payoutRoot,
      FakePayer? payer,
      List<String>? said,
      Future<int?> Function(String tx)? receipt,
      BigInt Function()? quorum,
    }) {
      final on = watchers ?? {for (final n in [2, 3, 4]) Secp256k1.addressOfScalar(key(n))};
      return ProofKeeper(
        dataDir: dir,
        chainId: chain,
        contract: contract,
        watcherHosts: served.keys.toList(),
        read: (to, data) async {
          final sel = Eip712.hex0x(data.sublist(0, 4));
          if (sel == Eip712.hex0x(ProofWords.quorumCall())) return quorum?.call() ?? BigInt.two;
          if (sel == Eip712.hex0x(ProofWords.payoutRootCall(0).sublist(0, 4))) return payoutRoot ?? BigInt.zero;
          final who = Eip712.hex0x(data.sublist(16, 36));
          return on.contains(who) ? BigInt.one : BigInt.zero;
        },
        receipt: receipt ?? (_) async => null,
        payer: payer ?? FakePayer(),
        fetch: (u) async => served[u.host],
        say: said?.add,
        now: now,
      )..start(timer: false);
    }

    Map<String, Object?> json(WatcherDay w) => jsonDecode(jsonEncode(w.toJson())) as Map<String, Object?>;

    test('waits for the day\'s watchers, then counts who saw each relay up', () async {
      var now = DateTime.utc(2026, 1, 1, 23);
      final served = <String, Map<String, Object?>?>{'w2.example': json(signedDay(2, two())), 'w3.example': json(signedDay(3, two())), 'w4.example': null};
      final k = keeper(served, now: () => now);
      expect(await k.seenOf('2026-01-01'), isNull, reason: 'the day is not over');
      now = DateTime.utc(2026, 1, 2, 1);
      expect(await k.seenOf('2026-01-01'), isNull, reason: 'one watcher has not answered yet');
      now = DateTime.utc(2026, 1, 2, 4);
      final s = (await k.seenOf('2026-01-01'))!;
      expect(s.quorum, 2);
      expect(s.seen, {'aa' * 16: 2});
    });

    test('counts no watcher the contract doesn\'t name, and a watcher\'s day changed by the way counts for nothing', () async {
      final now = DateTime.utc(2026, 1, 2, 4);
      final bad = json(signedDay(3, two()));
      ((bad['leaves'] as List)[1] as Map)['up'] = 144;
      final said = <String>[];
      final k = keeper({'w2.example': json(signedDay(2, two())), 'w3.example': bad, 'w9.example': json(signedDay(9, two()))}, now: () => now, said: said);
      final s = (await k.seenOf('2026-01-01'))!;
      expect(s.seen, {'aa' * 16: 1}, reason: 'only key 2 counts: 3 was changed, 9 is no watcher');
      expect(said.single, contains('does not name a watcher'));
    });

    test('keeps and serves the day, and posts it once from the payer', () async {
      final now = DateTime.utc(2026, 1, 2, 4);
      final payer = FakePayer();
      final k = keeper({'w2.example': json(signedDay(2, two())), 'w3.example': json(signedDay(3, two()))}, now: () => now, payer: payer);
      await k.seenOf('2026-01-01');
      k.closed('2026-01-01', [Payout(relay: 'bb' * 16, amount: 0, seen: 0, probes: 144, up: 10, people: 0, counted: 0), Payout(relay: 'aa' * 16, amount: 21, seen: 2, probes: 144, up: 140, people: 3, counted: 10 << 20)]);
      await settled();
      expect(payer.sent.length, 1);
      expect(payer.sent.single.$1, contract);
      expect(payer.sent.single.$3, ProofKeeper.gasFor(2));
      final ws = [signedDay(2, two()), signedDay(3, two())]..sort((a, b) => a.watcher.compareTo(b.watcher));
      final p = [Payout(relay: 'aa' * 16, amount: 21, seen: 2, probes: 144, up: 140, people: 3, counted: 10 << 20), Payout(relay: 'bb' * 16, amount: 0, seen: 0, probes: 144, up: 10, people: 0, counted: 0)];
      final pr = ProofWords.root([for (final x in p) ProofWords.payoutLeaf(day, x)]);
      expect(Eip712.hex0x(payer.sent.single.$2), Eip712.hex0x(ProofWords.postDayCall(day, ws, pr, 2, 21)), reason: 'the very call RelayProofs.t.sol sends');
      // Its receipt not in yet: not sent again.
      await k.tick();
      expect(payer.sent.length, 1);

      final j = k.dayOf('2026-01-01')!;
      // Anyone's check of it, against the roots the chain then holds, finds nothing wrong.
      expect(ProofCheck.day(j, domain: domain, chainWatchersRoot: ProofCheck.watchersRoot(ws), chainPayoutRoot: pr, quorum: 2, pool: 5000), isEmpty);
    });

    test('takes a day the chain already holds as posted, and says where the chain holds another', () async {
      final now = DateTime.utc(2026, 1, 2, 4);
      final payer = FakePayer();
      final p = [Payout(relay: 'aa' * 16, amount: 0, seen: 0, probes: 1, up: 0, people: 0, counted: 0)];
      final ours = BigInt.parse(Eip712.hex0x(ProofWords.root([ProofWords.payoutLeaf(day, p.single)])).substring(2), radix: 16);
      final k = keeper(const {}, now: () => now, payer: payer, payoutRoot: ours);
      await k.seenOf('2026-01-01');
      k.closed('2026-01-01', p);
      await settled();
      expect(payer.sent, isEmpty);
      expect(k.dayOf('2026-01-01')!['posted'], isTrue);

      final said = <String>[];
      final other = keeper(const {}, now: () => now, payer: payer, payoutRoot: BigInt.from(5), said: said);
      other.closed('2026-01-02', p);
      await settled();
      expect(payer.sent, isEmpty);
      expect(said.single, contains('another payouts\' root'));
    });

    final paid = [Payout(relay: 'aa' * 16, amount: 21, seen: 2, probes: 144, up: 140, people: 3, counted: 10 << 20)];

    test('takes a send that went through as posted, whatever a lagging RPC reads, and counts only reverts', () async {
      var now = DateTime.utc(2026, 1, 2, 4);
      final payer = FakePayer();
      int? r;
      final said = <String>[];
      final k = keeper({'w2.example': json(signedDay(2, two())), 'w3.example': json(signedDay(3, two()))}, now: () => now, payer: payer, receipt: (_) async => r, said: said);
      await k.seenOf('2026-01-01');
      k.closed('2026-01-01', paid);
      await settled();
      expect(payer.sent.length, 1);
      // The chain still reads no root (an RPC behind the rest): no receipt yet, so nothing is sent again or counted.
      now = now.add(const Duration(minutes: 5));
      await k.tick();
      expect(payer.sent.length, 1);
      // It went through: posted, though the root still reads 0.
      r = 1;
      await k.tick();
      expect(k.dayOf('2026-01-01')!['posted'], isTrue);
      await k.tick();
      expect(payer.sent.length, 1);

      // Another day whose every send reverts: five, then it gives up.
      r = 0;
      final k2 = keeper({'w2.example': json(signedDay(2, two(), d: day + 1)), 'w3.example': json(signedDay(3, two(), d: day + 1))}, now: () => now, payer: payer, receipt: (_) async => r, said: said);
      now = DateTime.utc(2026, 1, 3, 4);
      await k2.seenOf('2026-01-02');
      k2.closed('2026-01-02', paid);
      await settled();
      for (var i = 0; i < 6; i++) {
        await k2.tick();
      }
      expect(k2.dayOf('2026-01-02')!['gaveUp'], isTrue);
      expect(said.last, contains('reverted five times'));
    });

    test('posts a day against the watchers and quorum the chain has when it posts', () async {
      final now = DateTime.utc(2026, 1, 2, 4);
      final payer = FakePayer();
      final on = {for (final n in [2, 3, 4]) Secp256k1.addressOfScalar(key(n))};
      var q = BigInt.two;
      final said = <String>[];
      final served = {for (final n in [2, 3, 4]) 'w$n.example': json(signedDay(n, two()))};
      final k = keeper(served, now: () => now, payer: payer, watchers: on, quorum: () => q, said: said, receipt: (_) async => 1);
      await k.seenOf('2026-01-01');
      // Key 4 is removed between the gathering and the post: it is left out, and named as dropped.
      on.remove(Secp256k1.addressOfScalar(key(4)));
      k.closed('2026-01-01', paid);
      await settled();
      expect(payer.sent.length, 1);
      final ws = [signedDay(2, two()), signedDay(3, two())]..sort((a, b) => a.watcher.compareTo(b.watcher));
      final pr = ProofWords.root([ProofWords.payoutLeaf(day, paid.single)]);
      expect(Eip712.hex0x(payer.sent.single.$2), Eip712.hex0x(ProofWords.postDayCall(day, ws, pr, 1, 21)));
      final j = k.dayOf('2026-01-01')!;
      expect(j['dropped'], [Secp256k1.addressOfScalar(key(4))]);
      expect(j['watchersRoot'], Eip712.hex0x(ProofCheck.watchersRoot(ws)));
      await k.tick();
      expect(k.dayOf('2026-01-01')!['posted'], isTrue);

      // The quorum raised above what is left: the day waits, unsent and uncounted, and says why.
      final k2 = keeper({for (final n in [2, 3]) 'w$n.example': json(signedDay(n, two(), d: day + 1))}, now: () => DateTime.utc(2026, 1, 3, 4), payer: payer, watchers: on, quorum: () => q, said: said);
      await k2.seenOf('2026-01-02');
      q = BigInt.from(3);
      k2.closed('2026-01-02', paid);
      await settled();
      await k2.tick();
      expect(payer.sent.length, 1);
      expect(k2.dayOf('2026-01-02')!['blocked'], contains('fewer than the quorum of 3'));
      expect(k2.dayOf('2026-01-02')!['gaveUp'], isNot(isTrue));
      // Brought back down, it goes.
      q = BigInt.two;
      await k2.tick();
      expect(payer.sent.length, 2);
    });
  });

  group('fetching', () {
    test('a server that sends a byte at a time is cut off at the deadline, not after each byte', () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      server.listen((r) async {
        r.response.headers.contentType = ContentType.json;
        r.response.bufferOutput = false;
        r.response.write('{');
        await r.response.flush();
        for (var i = 0; i < 100; i++) {
          await Future<void>.delayed(const Duration(milliseconds: 200));
          try {
            r.response.write(' ');
            await r.response.flush();
          } catch (_) {
            return;
          }
        }
      });
      final clock = Stopwatch()..start();
      final j = await ProofFetch.get(Uri.parse('http://127.0.0.1:${server.port}/reward'), localForTests: true, within: const Duration(seconds: 1));
      expect(j, isNull);
      expect(clock.elapsed, lessThan(const Duration(seconds: 3)));
      await server.close(force: true);
    });
  });

  group('checking a day', () {
    final ws = [signedDay(2, two()), signedDay(3, two())]..sort((a, b) => a.watcher.compareTo(b.watcher));
    Map<String, Object?> dayJson(List<Payout> rows) => jsonDecode(jsonEncode({
      'n': day,
      'watchers': [for (final w in ws) w.toJson()],
      'payouts': {'total': rows.fold<int>(0, (a, p) => a + p.amount), 'rows': [for (final p in rows) p.toJson()]},
    })) as Map<String, Object?>;
    List<int> rootOf(List<Payout> rows) => ProofWords.root([for (final p in rows) ProofWords.payoutLeaf(day, p)]);

    test('shows a relay paid that too few watchers saw', () {
      final rows = [Payout(relay: 'aa' * 16, amount: 20, seen: 2, probes: 144, up: 140, people: 3, counted: 0), Payout(relay: 'bb' * 16, amount: 20, seen: 2, probes: 144, up: 144, people: 3, counted: 0)];
      final problems = ProofCheck.day(dayJson(rows), domain: domain, chainWatchersRoot: ProofCheck.watchersRoot(ws), chainPayoutRoot: rootOf(rows), quorum: 2);
      expect(problems, [contains('says seen by 2, the watchers\' leaves say 0'), contains('paid 20 but seen up by 0')]);
    });

    test('shows a relay a quorum saw up that the payouts leave out', () {
      final rows = [Payout(relay: 'bb' * 16, amount: 0, seen: 0, probes: 144, up: 10, people: 0, counted: 0)];
      final problems = ProofCheck.day(dayJson(rows), domain: domain, chainWatchersRoot: ProofCheck.watchersRoot(ws), chainPayoutRoot: rootOf(rows), quorum: 2);
      expect(problems, [contains('${'aa' * 16}: seen up by 2 watchers but left out of the payouts')]);
    });

    test('shows a payout more than the keeper\'s own count earns, a pool overspent, and roots that aren\'t the chain\'s', () {
      final rows = [Payout(relay: 'aa' * 16, amount: 150, seen: 2, probes: 144, up: 140, people: 3, counted: 10 << 20)];
      final problems = ProofCheck.day(dayJson(rows), domain: domain, chainWatchersRoot: List.filled(32, 1), chainPayoutRoot: List.filled(32, 2), quorum: 2, pool: 100);
      expect(problems.join('\n'), allOf(contains('the watchers\' root on the chain'), contains('the payouts\' root on the chain'), contains('more than its own count earns (21)'), contains('more than the pool of 100')));
    });
  });

  group('rewards with proofs', () {
    late Directory dir;
    final http = HttpClient();
    setUp(() async => dir = await Directory.systemTemp.createTemp('ghost-proofs-rewards'));
    tearDown(() => dir.delete(recursive: true));

    test('a day waits for its watchers, and only a relay a quorum saw up is paid', () async {
      final maya = Keeper(1), sam = Keeper(2);
      final seen = Far(1, maya.id), alone = Far(2, sam.id);
      final byHost = {'seen.example': seen, 'alone.example': alone};
      var now = DateTime.utc(2026, 1, 1, 0, 5);
      final given = <(String, int, String)>[];
      ({Map<String, int> seen, int quorum})? watchers;
      final closed = <String, List<Payout>>{};
      final rewards = Rewards(
        dataDir: dir,
        give: (to, n, why) {
          given.add((to, n, why));
          return n;
        },
        here: (_) => true,
        pool: 5000,
        signedOnly: true,
        fetch: (u) async => byHost[u.host]?.card(u.queryParameters['c']),
        netOf: (host) async => '4:${host.hashCode}',
        seenOf: (d) async => watchers,
        onClosed: (d, rows) => closed[d] = rows,
        now: () => now,
      );
      final relay = Relay(rewards: rewards);
      final port = await relay.start(port: 0);
      try {
        for (final (k, host) in [(maya, 'seen.example'), (sam, 'alone.example')]) {
          final body = utf8.encode(jsonEncode({'hub': 'wss://$host/hub'}));
          final req = await http.postUrl(Uri.parse('http://127.0.0.1:$port/rewards/claim'));
          k.signed('POST', '/rewards/claim', body, now.millisecondsSinceEpoch).forEach(req.headers.set);
          req.add(body);
          expect((await req.close()).statusCode, 201);
        }
        for (var i = 0; i < 140; i++) {
          await rewards.tick();
          for (final f in [seen, alone]) {
            for (final who in ['p1', 'p2', 'p3']) {
              rewards.carried(f.name, 1 << 20, who + f.name);
            }
          }
          now = now.add(const Duration(minutes: 10));
        }
        now = DateTime.utc(2026, 1, 2, 0, 30);
        await rewards.tick();
        expect(given, isEmpty, reason: 'the watchers have not said yet');
        expect(closed, isEmpty);

        // Two watchers saw `seen` up; `alone` only its own relay would vouch for.
        watchers = (seen: {seen.name: 2, alone.name: 1}, quorum: 2);
        await rewards.tick();
        expect(given.map((g) => g.$1), [maya.id]);
        expect(given.single.$2, 50, reason: '20 for being up, and 30 for 300 MB carried for three people');
        final rows = {for (final p in closed['2026-01-01']!) p.relay: p};
        expect(rows[seen.name]!.amount, 50);
        expect(rows[seen.name]!.seen, 2);
        expect(rows[alone.name]!.amount, 0, reason: 'seen by one: not paid');
        expect(rows[alone.name]!.people, 3);
        final list = rewards.list();
        expect((list['rules'] as Map)['quorum'], 2);
        expect([for (final r in list['relays'] as List) (r as Map)['seen']], containsAll([2, 1]));
        // Paid once.
        await rewards.tick();
        expect(given.length, 1);
      } finally {
        await relay.stop();
      }
    });

    test('a day whose watchers never come pays nothing', () async {
      var now = DateTime.utc(2026, 1, 1, 0, 5);
      final maya = Keeper(1);
      final f = Far(1, maya.id);
      final given = <int>[];
      final closed = <String, List<Payout>>{};
      final rewards = Rewards(
        dataDir: dir,
        give: (to, n, why) {
          given.add(n);
          return n;
        },
        here: (_) => true,
        pool: 5000,
        fetch: (u) async => f.card(u.queryParameters['c']),
        netOf: (_) async => '4:1',
        seenOf: (_) async => null,
        onClosed: (d, rows) => closed[d] = rows,
        now: () => now,
      );
      final relay = Relay(rewards: rewards);
      final port = await relay.start(port: 0);
      try {
        final body = utf8.encode(jsonEncode({'hub': 'wss://f.example/hub'}));
        final req = await http.postUrl(Uri.parse('http://127.0.0.1:$port/rewards/claim'));
        maya.signed('POST', '/rewards/claim', body, now.millisecondsSinceEpoch).forEach(req.headers.set);
        req.add(body);
        expect((await req.close()).statusCode, 201);
        for (var i = 0; i < 140; i++) {
          await rewards.tick();
          for (final who in ['p1', 'p2', 'p3']) {
            rewards.carried(f.name, 1 << 20, who);
          }
          now = now.add(const Duration(minutes: 10));
        }
        now = DateTime.utc(2026, 1, 5);
        await rewards.tick();
        expect(closed, isEmpty, reason: 'waits a while');
        // Kept across a restart while it waits.
        await relay.stop();
        now = DateTime.utc(2026, 1, 9);
        final again = Rewards(dataDir: dir, give: (to, n, why) {
          given.add(n);
          return n;
        }, here: (_) => true, pool: 5000, seenOf: (_) async => null, onClosed: (d, rows) => closed[d] = rows, now: () => now);
        await again.start();
        await again.tick();
        again.stop();
        expect(given, isEmpty);
        expect(closed['2026-01-01']!.single.amount, 0);
      } finally {
        await relay.stop();
      }
    });

    test('proofs turned off with a day waiting: it is paid on this relay\'s own count', () async {
      var now = DateTime.utc(2026, 1, 1, 0, 5);
      final maya = Keeper(1);
      final f = Far(1, maya.id);
      final given = <int>[];
      final rewards = Rewards(
        dataDir: dir,
        give: (to, n, why) {
          given.add(n);
          return n;
        },
        here: (_) => true,
        pool: 5000,
        fetch: (u) async => f.card(u.queryParameters['c']),
        netOf: (_) async => '4:1',
        seenOf: (_) async => null,
        now: () => now,
      );
      final relay = Relay(rewards: rewards);
      final port = await relay.start(port: 0);
      final body = utf8.encode(jsonEncode({'hub': 'wss://f.example/hub'}));
      final req = await http.postUrl(Uri.parse('http://127.0.0.1:$port/rewards/claim'));
      maya.signed('POST', '/rewards/claim', body, now.millisecondsSinceEpoch).forEach(req.headers.set);
      req.add(body);
      expect((await req.close()).statusCode, 201);
      for (var i = 0; i < 140; i++) {
        await rewards.tick();
        for (final who in ['p1', 'p2', 'p3']) {
          rewards.carried(f.name, 1 << 20, who);
        }
        now = now.add(const Duration(minutes: 10));
      }
      now = DateTime.utc(2026, 1, 2, 1);
      await rewards.tick();
      await relay.stop();
      expect(given, isEmpty, reason: 'waiting for its watchers');
      final off = Rewards(dataDir: dir, give: (to, n, why) {
        given.add(n);
        return n;
      }, here: (_) => true, pool: 5000, now: () => now);
      await off.start();
      off.stop();
      expect(given, [50], reason: 'up, and 100 MB counted for each of three people');
    });
  });

  test('the settings name a watcher, a keeper, or neither', () {
    const contract = ProofWords.contract;
    expect(ProofsConfig.from({'GHOST_PROOFS_WATCH': '1'}), isNull, reason: 'no contract');
    for (final chain in ['10143', 'bad', '']) {
      expect(ProofsConfig.from({'GHOST_PROOFS_CONTRACT': contract, 'GHOST_PROOFS_WATCH': '1', 'GHOST_PROOFS_CHAIN': chain}), isNull);
    }
    expect(ProofsConfig.from({'GHOST_PROOFS_CONTRACT': ProofWords.source, 'GHOST_PROOFS_WATCH': '1'}), isNull);
    expect(ProofsConfig.from({'GHOST_PROOFS_CONTRACT': contract}), isNull, reason: 'neither');
    final w = ProofsConfig.from({'GHOST_PROOFS_CONTRACT': contract, 'GHOST_PROOFS_WATCH': '1'})!;
    expect((w.watch, w.keep, w.chainId, w.list.toString()), (true, false, 143, 'https://deepspaceshipping.co/rewards'));
    final k = ProofsConfig.from({'GHOST_PROOFS_CONTRACT': contract, 'GHOST_PROOFS': '1', 'GHOST_PROOFS_WATCHERS': 'ewr.deepspaceshipping.co, fra.deepspaceshipping.co ,bad host'})!;
    expect(k.watchers, ['ewr.deepspaceshipping.co', 'fra.deepspaceshipping.co']);
    expect(ProofsConfig.from({'GHOST_PROOFS_CONTRACT': contract, 'GHOST_PROOFS_WATCH': '1', 'GHOST_PROOFS_LIST': 'http://x/rewards'}), isNull, reason: 'https only');
  });
}
