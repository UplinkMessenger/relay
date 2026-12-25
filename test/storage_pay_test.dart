import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:ghost_relay/circle_grants.dart';
import 'package:ghost_relay/circle_link.dart' show CircleGrantsFile, shapeOnlyGrants, shapeOnlyWithdraws;
import 'package:ghost_relay/files.dart' show Files;
import 'package:ghost_relay/files_roster.dart';
import 'package:ghost_relay/sha256.dart' show sha256;
import 'package:ghost_relay/p256.dart';
import 'package:ghost_relay/storage_pay.dart';
import 'package:test/test.dart';

import 'fed_support.dart';

/// Stardust for the storage circle relays give (lib/storage_pay.dart; the app's docs/payments/circle-storage-pay.md): counted
/// from the Files index, only what others wrote, checked by asking for a chunk, paid by the day out of a pool.
final _random = Random(11);
List<int> _bytes() => List.generate(32, (_) => _random.nextInt(256));

class _Key {
  _Key() : scalar = _bytes() {
    public = P256.publicOf(scalar);
  }
  final List<int> scalar;
  late final List<int> public;
  String get id => FilesRoster.idOf(public);

  Map<String, Object?> card(String relay, DateTime at) {
    final m = <String, Object?>{'t': 'relay-keeper', 'v': 1, 'relay': relay, 'at': at.millisecondsSinceEpoch, 'by': id, 'key': hexOf(public)};
    return {...m, 'sig': base64.encode(P256.sign(scalar, CircleGrant.canonical(m), _bytes()))};
  }
}

String hexOf(List<int> b) => b.map((x) => x.toRadixString(16).padLeft(2, '0')).join();

const gb = StoragePay.gb;
final room = 'aa' * 32;

void main() {
  group('the keeper card', () {
    final k = _Key();
    final relay = 'ab' * 16;
    final now = DateTime.utc(2026, 12, 12);

    test('a card signed by the keeper for this relay names them; changed, for another relay, or too old, it does not', () {
      final card = k.card(relay, now);
      expect(KeeperCard.keeperOf(card, relay, now), k.id);
      expect(KeeperCard.keeperOf(card, 'cd' * 16, now), isNull);
      expect(KeeperCard.keeperOf({...card, 'at': (card['at'] as int) + 1}, relay, now), isNull);
      expect(KeeperCard.keeperOf({...card, 'by': _Key().id}, relay, now), isNull);
      expect(KeeperCard.keeperOf(card, relay, now.add(const Duration(days: 91))), isNull);
      expect(KeeperCard.keeperOf(k.card(relay, now.add(const Duration(hours: 1))), relay, now), isNull, reason: 'from the future');
      expect(KeeperCard.keeperOf('not a card', relay, now), isNull);
    });

    test('the circle relay\'s grants file carries it, only beside a grant', () {
      final dir = Directory.systemTemp.createTempSync('keeper_file');
      addTearDown(() => dir.deleteSync(recursive: true));
      final f = File('${dir.path}/grants.json');
      final grant = {
        't': 'relay-grant', 'v': 1, 'relay': relay, 'room': room, 'owner': 'a' * 32, 'disk': 1, 'up': 0, 'down': 0,
        'until': now.millisecondsSinceEpoch, 'by': 'a' * 32, 'key': '02${'b' * 64}', 'sig': 'c2ln', //
      };
      f.writeAsStringSync(jsonEncode({'grants': [grant], 'keeper': k.card(relay, now)}));
      final file = CircleGrantsFile(f);
      expect(file.reload(), isTrue);
      expect(file.keeper?['by'], k.id);
      f.writeAsStringSync(jsonEncode({'grants': [], 'keeper': k.card(relay, now)}));
      f.setLastModifiedSync(DateTime.now().add(const Duration(seconds: 5)));
      file.reload();
      expect(file.keeper, isNull);
    });
  });

  group('the count and the pay', () {
    late Directory dir;
    late DateTime clock;
    late List<PlacedChunk> placed;
    late Set<String> linked, dropped, fetching;
    late List<(String, int, String)> paid;
    final keeper = _Key(), other = _Key();
    final a = 'a1' * 16, b = 'b1' * 16, c = 'c1' * 16;
    final writers = ['w1' * 16, 'w2' * 16, 'w3' * 16, 'w4' * 16];

    setUp(() {
      dir = Directory.systemTemp.createTempSync('storage_pay');
      clock = DateTime.utc(2026, 12, 12, 0, 30);
      placed = [];
      linked = {a, b, c};
      dropped = {};
      fetching = {};
      paid = [];
    });
    tearDown(() => dir.deleteSync(recursive: true));

    StoragePay pay({int pool = StoragePay.defaultPool, String? Function(String)? personOf}) => StoragePay(
          dataDir: dir,
          chunks: (each) => placed.forEach(each),
          check: (relay, room, hash) async => !dropped.contains(relay),
          linked: linked.contains,
          fetchedSince: (room, hash, since) => fetching.contains(hash),
          earn: (to, n, why, ref) {
            paid.add((to, n, ref));
            return n;
          },
          pool: pool,
          personOf: personOf,
          now: () => clock,
          random: Random(1),
        );

    /// [gbs] GB written by each of [by] on [relays], one chunk each.
    void hold(List<String> relays, List<String> by, int gbs) {
      for (final w in by) {
        placed.add(PlacedChunk(room: room, hash: '$w${relays.join()}', bytes: gbs * gb, by: w, relays: relays));
      }
    }

    /// A whole day of counts, then the day's close, which pays it.
    Future<void> day(StoragePay p) async {
      for (var i = 0; i < StoragePay.countsADay; i++) {
        await p.tick();
        clock = clock.add(StoragePay.countEvery);
      }
      p.roll();
    }

    test('a GB held all day by each of three others pays a Stardust each, held 30 days under the relay and day', () async {
      final p = pay()..keeper(a, keeper.card(a, clock));
      hold([a], writers.take(3).toList(), 10);
      await day(p);
      expect(paid, [(keeper.id, 30, 'storage:$a:2026-12-12')]);
    });

    test('the keeper\'s own files, and a relay with fewer than three writers, pay nothing', () async {
      final p = pay()..keeper(a, keeper.card(a, clock));
      hold([a], [keeper.id, writers[0], writers[1]], 10);
      await day(p);
      expect(paid, isEmpty);
    });

    test('25 GB of one writer counts, no more; a keeper is paid at most 200 a day', () async {
      final p = pay()..keeper(a, keeper.card(a, clock));
      hold([a], writers.take(3).toList(), 100);
      await day(p);
      expect(paid.single.$2, 75);
      paid.clear();
      hold([a], [for (var i = 0; i < 20; i++) 'e${i.toString().padLeft(2, '0')}${'0' * 29}'], 25);
      await day(p);
      expect(paid.single.$2, StoragePay.mostADay);
    });

    test('the same chunk in many files, or written by many people, is kept once by the relay and counted once', () async {
      final p = pay()..keeper(a, keeper.card(a, clock));
      // A 25 GB file of zeros is one chunk over and over; the same file put up again is the same chunks.
      for (final w in writers.take(3)) {
        for (var i = 0; i < 25; i++) {
          placed.add(PlacedChunk(room: room, hash: 'zeros', bytes: gb, by: w, relays: [a]));
        }
      }
      await day(p);
      expect(paid, isEmpty, reason: 'one gigabyte, by one writer: fewer than three counted');
      // Three distinct chunks by three writers: three GB-days, once each however often repeated.
      placed.clear();
      for (var i = 0; i < 3; i++) {
        for (var j = 0; j < 5; j++) {
          placed.add(PlacedChunk(room: room, hash: 'c$i', bytes: gb, by: writers[i], relays: [a]));
        }
      }
      await day(p);
      expect(paid.single.$2, 3);
    });

    test('a keeper card changed during the day starts the day again, and the keeper\'s own files never count', () async {
      final p = pay()..keeper(a, other.card(a, clock));
      // Counted for "other" all day long, including files the next keeper wrote.
      hold([a], [keeper.id, ...writers.take(2)], 10);
      for (var i = 0; i < 23; i++) {
        await p.tick();
        clock = clock.add(StoragePay.countEvery);
      }
      p.keeper(a, keeper.card(a, clock));
      await p.tick();
      clock = clock.add(StoragePay.countEvery);
      p.roll();
      expect(paid, isEmpty, reason: 'an hour under the new keeper, and their own files out of it: two writers');
    });

    test('a check answered while the chunk was being fetched through the box from another copy proves nothing', () async {
      final p = pay()..keeper(a, keeper.card(a, clock));
      hold([a], writers.take(3).toList(), 10);
      fetching.addAll(placed.map((c) => c.hash));
      await day(p);
      expect(paid, isEmpty);
      expect(p.avoid, isEmpty, reason: 'not counted, but not a miss either');
    });

    test('kept only half the day, half is counted', () async {
      final p = pay()..keeper(a, keeper.card(a, clock));
      for (var i = 0; i < 12; i++) {
        await p.tick();
        clock = clock.add(StoragePay.countEvery);
      }
      hold([a], writers.take(3).toList(), 20);
      for (var i = 12; i < 24; i++) {
        await p.tick();
        clock = clock.add(StoragePay.countEvery);
      }
      p.roll();
      expect(paid.single.$2, 30);
    });

    test('a relay that loses a chunk misses its check and its day; three days of it and no file is placed on it', () async {
      final p = pay()..keeper(a, keeper.card(a, clock));
      hold([a], writers.take(3).toList(), 10);
      dropped.add(a);
      await day(p);
      expect(paid, isEmpty);
      expect(p.avoid, isEmpty);
      await day(p);
      await day(p);
      expect(p.avoid, {a});
      dropped.clear();
      await day(p);
      expect(paid.single.$2, 30);
      expect(p.avoid, isEmpty);
    });

    test('a relay not linked counts nothing for that hour, and isn\'t checked', () async {
      final p = pay()..keeper(a, keeper.card(a, clock));
      hold([a], writers.take(3).toList(), 10);
      linked.remove(a);
      dropped.add(a);
      await day(p);
      expect(paid, isEmpty);
      expect(p.about(a)['relay'], allOf(containsPair('counts', 0), containsPair('checks', 0), containsPair('paid', 0)));
    });

    test('no keeper card, or a keeper who is not an established person, is paid nothing', () async {
      var p = pay();
      hold([a], writers.take(3).toList(), 10);
      await day(p);
      expect(paid, isEmpty);
      p = pay(personOf: (id) => id == keeper.id ? null : id)..keeper(a, keeper.card(a, clock));
      await day(p);
      expect(paid, isEmpty);
    });

    test('one keeper\'s relays: a chunk on two of them counts once, and the second relay is weighed by half', () async {
      final p = pay()
        ..keeper(a, keeper.card(a, clock))
        ..keeper(b, keeper.card(b, clock));
      hold([a, b], writers.take(3).toList(), 10);
      await day(p);
      expect(paid.map((x) => x.$2), [30], reason: 'the second copy is the same keeper\'s');
      paid.clear();
      // Other files on b alone: weighed by half, b being second best.
      hold([b], writers.skip(1).toList(), 4);
      await day(p);
      expect({for (final x in paid) x.$3.split(':')[1]: x.$2}, {a: 30, b: 6});
    });

    test('two keepers holding a copy each are both paid; past the pool, shares shrink by weight', () async {
      final p = pay(pool: 40)
        ..keeper(a, keeper.card(a, clock))
        ..keeper(c, other.card(c, clock));
      hold([a, c], writers.take(3).toList(), 20);
      await day(p);
      expect(paid.map((x) => x.$2), [20, 20]);
    });

    test('a relay\'s day is told only to its keeper, signed; anyone else, or a signature seen before, gets the rules', () async {
      final p = pay()..keeper(a, keeper.card(a, clock));
      hold([a], writers.take(3).toList(), 10);
      await p.tick();
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      server.listen(p.handle);
      final http = HttpClient();
      addTearDown(() => http.close(force: true));
      Future<Map> ask(Map<String, String> headers) async {
        final req = await http.getUrl(Uri.parse('http://127.0.0.1:${server.port}/rewards/storage?relay=$a'));
        headers.forEach(req.headers.set);
        final res = await req.close();
        return jsonDecode(await utf8.decodeStream(res)) as Map;
      }

      Map<String, String> signed(_Key k) {
        final time = clock.millisecondsSinceEpoch;
        final words = Files.signedWords('GET', '/rewards/storage?relay=$a', time, hexOf(sha256(const [])));
        return {'x-ghost-key': base64Encode(k.public), 'x-ghost-time': '$time', 'x-ghost-sig': base64Encode(P256.sign(k.scalar, utf8.encode(words), _bytes()))};
      }

      expect((await ask({})).containsKey('relay'), isFalse, reason: 'the name alone is not enough');
      expect((await ask(signed(other))).containsKey('relay'), isFalse, reason: 'not its keeper');
      final mine = signed(keeper);
      expect((await ask(mine))['relay'], containsPair('people', 3));
      expect((await ask(mine)).containsKey('relay'), isFalse, reason: 'the same signature again');
    });

    test('what it knows is kept across a restart, and the day so far is told by the relay\'s name only', () async {
      var p = pay()..keeper(a, keeper.card(a, clock));
      hold([a], writers.take(3).toList(), 24);
      await p.tick();
      p.stop();
      p = pay();
      await p.start();
      p.stop();
      final about = p.about(a);
      expect((about['relay'] as Map)['gbDays'], 3.0, reason: '72 GB held one hour of 24');
      expect((about['relay'] as Map)['people'], 3);
      expect(p.about(null).containsKey('relay'), isFalse);
      expect((p.about(null)['rules'] as Map)['pool'], StoragePay.defaultPool);
    });
  });

  group('over the link', () {
    late FakeNet net;
    late Directory dir;
    setUp(() {
      net = FakeNet()..anyOwner = 'a' * 32;
      dir = Directory.systemTemp.createTempSync('storage_link');
    });
    tearDown(() => dir.deleteSync(recursive: true));

    test('a circle relay shows its keeper\'s card as it dials and with its grants; a relay with no grant is not heard', () async {
      final o = TestRelay(net, 'o.test', seed: 1, circles: true, grantCheck: shapeOnlyGrants, withdrawCheck: shapeOnlyWithdraws);
      final cards = <(String, Map)>[];
      o.fed.onKeeper = (relay, card) => cards.add((relay, card));
      final c = TestRelay(net, 'c.test', seed: 7, public: false, via: o.url, grantsFile: '${dir.path}/c.json');
      final k = _Key();
      final grant = {
        't': 'relay-grant', 'v': 1, 'relay': c.id, 'room': room, 'owner': 'a' * 32, 'disk': 1 << 30, 'up': 0, 'down': 0,
        'until': net.clock.add(const Duration(days: 90)).millisecondsSinceEpoch, 'by': 'a' * 32, 'key': '02${'b' * 64}', 'roster': '',
        'addr': 'ghost-relay://${c.id}?via=${Uri.encodeQueryComponent('wss://o.test/hub')}', 'sig': 'c2ln', //
      };
      final card = k.card(c.id, net.clock);
      File('${dir.path}/c.json').writeAsStringSync(jsonEncode({'grants': [grant], 'keeper': card}));
      await net.pass(const Duration(seconds: 11));
      await net.settle();
      await net.pass(const Duration(seconds: 10));
      expect(o.fed.linkedWith(c.id), isTrue);
      expect(cards, isNotEmpty);
      expect(cards.last.$1, c.id);
      expect(KeeperCard.keeperOf(cards.last.$2, c.id, net.clock), k.id);
    });
  });
}
