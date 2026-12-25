// A circle relay's limits (docs/network/circle-relays.md, section 2): the host's disk and bandwidth caps, the month's count in
// usage.json by room, and the drive's free space. Over a cap, reads and writes wait rather than fail; at the month's
// cap everything trickles and no new file is taken; within 5% of a full drive nothing new is written. And a relay given
// no limits is exactly as it was.
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:ghost_relay/files.dart';
import 'package:ghost_relay/host_limits.dart';
import 'package:ghost_relay/hub.dart';
import 'package:ghost_relay/p256.dart';
import 'package:ghost_relay/relay.dart';
import 'package:ghost_relay/sha256.dart';
import 'package:ghost_relay/traffic.dart';
import 'package:ghost_relay/windows_drive.dart';
import 'package:ghost_relay/ws_door.dart';
import 'package:test/test.dart';

final _rnd = Random(11);
List<int> _bytes(int n) => [for (var i = 0; i < n; i++) _rnd.nextInt(256)];
List<int> _unhex(String s) => [for (var i = 0; i + 1 < s.length; i += 2) int.parse(s.substring(i, i + 2), radix: 16)];

const _gb = 1000000000;
const _room = 'abababababababababababababababab';
final _token = 'cd' * 32;

/// An install signed in to the hub, counting the room packets it is handed.
class _Install {
  _Install() : scalar = _bytes(32) {
    key = P256.publicOf(scalar);
    id = Hub.nameOf(key);
  }
  final List<int> scalar;
  late final List<int> key;
  late final String id;
  late WebSocket ws;
  final frames = <List<int>>[];
  bool closed = false;

  Future<void> connect(String url) async {
    ws = await WebSocket.connect(url);
    ws.done.then((_) => closed = true);
    final first = Completer<Map>(), hello = Completer<Map>();
    ws.listen((d) {
      if (d is List<int>) return frames.add(d);
      final m = jsonDecode(d as String) as Map;
      if (!first.isCompleted) {
        first.complete(m);
      } else if (!hello.isCompleted) {
        hello.complete(m);
      }
    });
    final nonce = _unhex((await first.future)['hello'] as String);
    final sig = P256.sign(scalar, [...utf8.encode(Hub.greeting), ...nonce], _bytes(32));
    ws.add(jsonEncode({'id': id, 'key': base64Encode(key), 'sig': base64Encode(sig)}));
    await hello.future.timeout(const Duration(seconds: 5));
    ws.add(jsonEncode({'join': _room, 'token': _token}));
    await Future<void>.delayed(const Duration(milliseconds: 150));
  }

  void say(int kind, List<int> bytes) => ws.add(Uint8List.fromList([kind, ..._unhex(_room), ...bytes]));
}

/// Someone signing Files requests with their hub key.
class _Person {
  _Person(int n) : scalar = List.generate(32, (i) => (n * 31 + i * 7 + 5) & 0xff) {
    key = P256.publicOf(scalar);
  }
  final List<int> scalar;
  late final List<int> key;
  int _nonce = 1;

  Map<String, String> signed(String method, String path, List<int> body) {
    final time = DateTime.now().millisecondsSinceEpoch;
    final words = Files.signedWords(method, path, time, hexOf(sha256(body)));
    final nonce = sha256([...scalar, for (var i = 0; i < 8; i++) (_nonce >> (8 * i)) & 0xff, ...utf8.encode(words)]);
    _nonce++;
    return {'x-ghost-key': base64Encode(key), 'x-ghost-time': '$time', 'x-ghost-sig': base64Encode(P256.sign(scalar, utf8.encode(words), nonce))};
  }
}

void main() {
  group('limits.json', () {
    test('read as written, split 20/70/10, and anything else refused', () {
      const l = HostLimits(disk: 50 * _gb, up: 2 << 20, down: 0, month: 500 * _gb, resetDay: 14, wifiOnly: true, drive: '/Volumes/Big/Uplink Relay', directWhenDown: true, public: true);
      final j = jsonDecode(l.encode()) as Map;
      expect(j.keys.toSet(), {'v', 'disk', 'up', 'down', 'month', 'resetDay', 'wifiOnly', 'drive', 'directWhenDown', 'public', 'shares'});
      expect(j['v'], 1);
      expect(HostLimits.decode(l.encode()), l);
      expect(HostLimits.decode(jsonEncode({...j}..remove('directWhenDown')))!.directWhenDown, isFalse, reason: 'off unless chosen');
      expect([l.historyBytes, l.filesBytes, l.heldBytes], [10 * _gb, 35 * _gb, 5 * _gb]);
      expect(l.historyBytes + l.filesBytes + l.heldBytes, l.disk);
      // A big drive goes to files: history and held DMs stop at 100 GB and 50 GB.
      const big = HostLimits(disk: 8000 * _gb, up: 0, down: 0);
      expect([big.historyBytes, big.filesBytes, big.heldBytes], [100 * _gb, 7850 * _gb, 50 * _gb]);
      for (final bad in [
        {...j, 'v': 2},
        {...j, 'disk': _gb - 1},
        {...j, 'resetDay': 29},
        {...j, 'resetDay': 0},
        {...j, 'up': -1},
        {...j, 'month': 'lots'},
      ]) {
        expect(HostLimits.fromJson(bad), isNull, reason: '$bad');
      }
      expect(HostLimits.decode('not json'), isNull);
    });

    test('a month runs from the reset day; the room hash is SHA-256 of the room id', () {
      expect(HostUsage.monthOf(DateTime(2026, 12, 6), 1), '2026-12');
      expect(HostUsage.monthOf(DateTime(2026, 12, 6), 14), '2026-11');
      expect(HostUsage.monthOf(DateTime(2027, 1, 3), 14), '2026-12');
      expect(HostUsage.nextReset('2026-12', 14), DateTime(2027, 1, 14));
      expect(roomHashOf(_room), hexOf(sha256(utf8.encode(_room))));
      expect(roomHashOf(_room), hasLength(64));
    });
  });

  group('shares of the disk', () {
    test('weights divide the disk, one missing counting 1; an 8 TB drive has no ceiling of its own', () {
      const l = HostLimits(disk: 8000 * _gb, public: true, shares: {'public': 2, 'aa': 1});
      final s = l.shareBytes(['public', 'aa', 'bb']);
      expect(s, {'public': 4000 * _gb, 'aa': 2000 * _gb, 'bb': 2000 * _gb});
      expect(const HostLimits(disk: 10 * _gb).shareBytes(['a', 'b', 'c']).values.fold<int>(0, (a, b) => a + b), 10 * _gb, reason: 'nothing lost to rounding');
      expect(const HostLimits(disk: 10 * _gb, shares: {'a': 0}).shareBytes(['a', 'b'])['a'], 0);
      final j = jsonDecode(l.encode()) as Map;
      expect(j['shares'], {'aa': 1, 'public': 2});
      expect(HostLimits.decode(jsonEncode({...j, 'shares': {'x': -1, 'y': 'lots', 'z': 3}}))!.shares, {'z': 3});
      expect(HostLimits.decode(jsonEncode({...j}..remove('shares')))!.shares, isEmpty);
    });

    test('rooms counted under their circle or the public; a share used to its end borrows what others leave, and says so', () {
      final dir = Directory.systemTemp.createTempSync('ghost-shares');
      addTearDown(() => dir.deleteSync(recursive: true));
      final t = Traffic(limits: const HostLimits(disk: 3 * _gb, public: true), usageFile: File('${dir.path}/usage.json'));
      final circle = roomHashOf('circle-room');
      t.circles({circle: {roomHashOf('space-room')}});
      expect(t.keyOf('space-room'), circle);
      expect(t.keyOf('circle-room'), circle);
      expect(t.keyOf('someone-else'), 'public');
      expect(t.shares, {circle: 1500000000, 'public': 1500000000});
      t.room('space-room', up: 10, down: 5);
      t.room('stranger', down: 7);
      t.roomsKeep({'space-room': 1000000000, 'circle-room': 400000000, 'stranger': 100000000});
      expect([t.keptBy(circle), t.keptBy('public'), t.keptAll], [1400000000, 100000000, 1500000000]);
      expect(t.usage.byRoom.keys.toSet(), {circle, 'public'});
      expect(t.mayKeep('space-room', 100000000), isTrue, reason: 'within its share');
      expect(t.mayKeep('space-room', 1000000000), isTrue, reason: 'past it, borrowing what the public leaves');
      expect(t.mayKeep('space-room', 1600000000), isFalse, reason: 'past the disk given');
      t.roomsKeep({'space-room': 2500000000});
      expect(t.borrowed, {circle: 1000000000});
      expect(t.mayKeep('stranger', 400000000), isTrue, reason: 'the public takes back its own share');
      expect(t.mayKeep('stranger', 1600000000), isFalse);
    });
  });

  group('the token bucket', () {
    test('a quarter second spent at once, then each byte waits its turn; none at all with no cap', () {
      var clock = DateTime(2026, 12, 6);
      final b = TokenBucket(100000, now: () => clock);
      expect(b.burst, 25000);
      // It starts empty: a relay just started doesn't spend a burst it never saved.
      expect(b.reserve(10000), const Duration(milliseconds: 100));
      clock = clock.add(const Duration(seconds: 2));
      expect(b.reserve(25000), Duration.zero, reason: 'a full bucket');
      expect(b.reserve(50000), const Duration(milliseconds: 500));
      clock = clock.add(const Duration(milliseconds: 500));
      expect(b.reserve(100000), const Duration(seconds: 1));
      final none = TokenBucket(0, now: () => clock);
      expect(none.reserve(1 << 30), Duration.zero);
    });
  });

  group('the month\'s count', () {
    late Directory dir;
    late DateTime clock;
    setUp(() {
      dir = Directory.systemTemp.createTempSync('ghost-traffic');
      clock = DateTime(2026, 12, 6, 12);
    });
    tearDown(() => dir.deleteSync(recursive: true));

    Traffic make(HostLimits l) => Traffic(limits: l, usageFile: File('${dir.path}/usage.json'), now: () => clock);

    /// [seconds] of [t]'s clock, [each] run before each of its ticks: what was written, as it was each time the file
    /// was there again after it had been taken away.
    List<Map> written(Traffic t, int seconds, [void Function(int s)? each]) {
      final out = <Map>[], f = File('${dir.path}/usage.json');
      for (var s = 1; s <= seconds; s++) {
        clock = clock.add(const Duration(seconds: 1));
        each?.call(s);
        t.tick();
        if (!f.existsSync()) continue;
        out.add(jsonDecode(f.readAsStringSync()) as Map);
        f.deleteSync();
      }
      return out;
    }

    int diskOf(Map j, String key) => ((j['byRoom'] as Map)[key] as Map)['disk'] as int;

    test('both ways counted, by room hash, written to usage.json as the contract says, and read back', () {
      final t = make(const HostLimits(disk: 2 * _gb));
      t.outWait(3000);
      t.inWait(1000);
      t.room(_room, up: 2000, down: 500);
      t.roomsKeep({_room: 4096});
      t.save();
      final j = jsonDecode(File('${dir.path}/usage.json').readAsStringSync()) as Map;
      expect(j, {
        'month': '2026-12',
        'up': 3000,
        'down': 1000,
        'byRoom': {
          roomHashOf(_room): {'up': 2000, 'down': 500, 'disk': 4096},
        },
      });
      expect(jsonEncode(j), isNot(contains(_room)), reason: 'rooms by hash, never by id');
      final again = make(const HostLimits(disk: 2 * _gb));
      expect([again.usage.up, again.usage.down, again.usage.byRoom[roomHashOf(_room)]!.disk], [3000, 1000, 4096]);
    });

    test('at rest nothing is written; what changed is, within ten seconds, and a few bytes within five minutes', () {
      final t = make(const HostLimits(disk: 2 * _gb));
      final kept = {for (var i = 0; i < 12; i++) 'room $i': 1000 + i};
      // What its rooms keep, handed in every two seconds as RelayHost does.
      void look(int s) {
        if (s.isEven) t.roomsKeep(kept);
      }

      expect(written(t, 60, look), hasLength(1), reason: 'as it starts');
      expect(written(t, 600, look), isEmpty);
      kept['room 3'] = 1004;
      var j = written(t, 10, look);
      expect([for (final w in j) diskOf(w, roomHashOf('room 3'))], [1004], reason: 'one byte more kept');
      kept.remove('room 3');
      j = written(t, 10, look);
      expect([for (final w in j) diskOf(w, roomHashOf('room 3'))], [0], reason: 'a room that is gone keeps nothing');
      t.inWait(300 << 10);
      expect(written(t, 10, look).single['down'], 300 << 10);
      // The pings that keep a link up: a write every five minutes, not one for each.
      j = written(t, 600, (s) {
        look(s);
        if (s % 20 != 1) return;
        t.outWait(40);
        t.inWait(40);
      });
      expect([for (final w in j) w['up']], [600, 1200]);
      expect(j.last['down'], (300 << 10) + 1200);
      expect(written(t, 600, look), isEmpty);
      // One byte, after a rest: within the next ten seconds, and the next one within five minutes.
      t.outWait(1);
      expect(written(t, 10, look).single['up'], 1201);
      t.outWait(1);
      expect(written(t, 290, look), isEmpty);
      expect(written(t, 10, look).single['up'], 1202);
    });

    test('a crash loses the last ten seconds and less than 16 KB more, whatever the pace, and nothing five minutes old', () {
      for (final pace in const [1, 100, 1600, 1638, 5000, 1000000]) {
        final t = make(const HostLimits(disk: 2 * _gb));
        var saved = 0, savedAt = 0;
        for (var second = 1; second <= 700; second++) {
          final w = written(t, 1, (_) => t.inWait(pace));
          if (w.isNotEmpty) {
            saved = w.single['down'] as int;
            savedAt = second;
          }
          expect(t.usage.total - saved, lessThan(pace * 10 + Traffic.worth), reason: '$pace a second, second $second');
          expect(second - savedAt, lessThan(300), reason: '$pace a second');
        }
        t.inWait(pace);
        t.close();
        expect(make(const HostLimits(disk: 2 * _gb)).usage.down, pace * 701, reason: 'closed, nothing is lost');
        File('${dir.path}/usage.json').deleteSync();
      }
    });

    test('a room\'s bytes are written by themselves, by its id or by the key it is counted under', () {
      final t = make(const HostLimits(disk: 2 * _gb));
      final circle = roomHashOf('circle');
      t.countFor(circle, up: 3, down: 20 << 10);
      expect((written(t, 10).single['byRoom'] as Map)[circle], {'up': 3, 'down': 20 << 10, 'disk': 0});
      t.room('circle', up: 20 << 10);
      expect((written(t, 10).single['byRoom'] as Map)[circle], {'up': 3 + (20 << 10), 'down': 20 << 10, 'disk': 0});
      // A few: with whatever is written next, within five minutes.
      t.countFor(circle, down: 1);
      expect(((written(t, 300).single['byRoom'] as Map)[circle] as Map)['down'], (20 << 10) + 1);
    });

    test('what is known by its key is kept beside its room, once however often it is said; a circle that left keeps nothing', () {
      final t = make(const HostLimits(disk: 2 * _gb, public: true));
      final circle = roomHashOf('circle');
      t.circles({circle: {}});
      for (var i = 0; i < 3; i++) {
        t.roomsKeep({'circle': 1, 'stranger': 2, 'another': 4}, byKey: {circle: 8, HostLimits.publicShare: 16});
        expect([t.keptBy(circle), t.keptBy(HostLimits.publicShare), t.keptAll], [9, 22, 31]);
      }
      expect([for (final w in written(t, 60)) diskOf(w, HostLimits.publicShare)], [22]);
      t.countFor(circle, down: 5);
      t.circles({});
      t.roomsKeep({'stranger': 2});
      expect([t.keptBy(circle), t.keptAll], [0, 2]);
      expect((written(t, 10).single['byRoom'] as Map)[circle], {'up': 0, 'down': 5, 'disk': 0}, reason: 'what it passed is still counted');
      // As many as are counted at all: the rest are added to none, and are no change.
      final many = {for (var i = 0; i < HostUsage.mostRooms + 9; i++) 'x$i': 1};
      final full = make(const HostLimits(disk: 2 * _gb));
      full.roomsKeep(many, byKey: {circle: 8});
      expect([full.usage.byRoom.length, full.keptAll, full.keptBy(circle)], [HostUsage.mostRooms, HostUsage.mostRooms, 0]);
      expect(written(full, 10), hasLength(1));
      full.roomsKeep(many, byKey: {circle: 8});
      expect(written(full, 60), isEmpty);
    });

    test('a write that fails is made again, though nothing more comes', () {
      final t = make(const HostLimits(disk: 2 * _gb));
      final inTheWay = Directory('${dir.path}/usage.json.tmp')..createSync();
      t.inWait(20 << 10);
      expect(written(t, 30), isEmpty);
      inTheWay.deleteSync();
      expect(written(t, 10).single['down'], 20 << 10);
      expect(written(t, 60), isEmpty, reason: 'once');
    });

    test('closed, the last bytes are written before it returns; a new month at once, with what its rooms keep at the next look', () {
      final t = make(const HostLimits(disk: 2 * _gb, resetDay: 7));
      t.roomsKeep({_room: 9});
      t.inWait(5);
      t.close();
      expect((jsonDecode(File('${dir.path}/usage.json').readAsStringSync()) as Map)['down'], 5);
      final again = make(const HostLimits(disk: 2 * _gb, resetDay: 7));
      expect([again.usage.month, again.usage.down, again.keptAll], ['2026-11', 5, 9]);
      File('${dir.path}/usage.json').deleteSync();
      again.outWait(3);
      clock = DateTime(2026, 12, 7);
      expect(written(again, 1).single, {'month': '2026-12', 'up': 0, 'down': 0, 'byRoom': <String, Object?>{}}, reason: 'at once');
      again.roomsKeep({_room: 9});
      final j = written(again, 10).single;
      expect([j['month'], diskOf(j, roomHashOf(_room))], ['2026-12', 9]);
    });

    test('at the month\'s cap everything trickles; the next month starts again at the reset day', () {
      final t = make(const HostLimits(disk: 2 * _gb, up: 10 << 20, month: 100000, resetDay: 10));
      expect(t.usage.month, '2026-11');
      expect(t.capped, isFalse);
      t.outWait(100000);
      expect(t.capped, isTrue);
      // 16 KB a second now, not 10 MB.
      final w = t.outWait(16 << 10);
      expect(w, greaterThan(const Duration(milliseconds: 900)));
      clock = DateTime(2026, 12, 10, 0, 1);
      t.tick();
      expect([t.usage.month, t.usage.total, t.capped], ['2026-12', 0, isFalse]);
      expect(t.outWait(50000), lessThan(const Duration(milliseconds: 10)), reason: 'back at 10 MB a second');
    });

    test('the dashboard\'s series: a second each for the last minute, a minute each for the hour, by kind', () {
      final t = make(const HostLimits(disk: 2 * _gb));
      for (var s = 0; s < 125; s++) {
        t.outWait(1000);
        t.inWait(10);
        clock = clock.add(const Duration(seconds: 1));
        t.tick();
      }
      expect(t.series(TrafficSpan.minute), hasLength(60));
      expect(t.series(TrafficSpan.minute).last, (1000, 10));
      expect(t.series(TrafficSpan.hour), [(60000, 600), (60000, 600)]);
      expect(t.rate, (1000, 10));
      t.kind(TrafficKind.history, 5000);
      t.kind(TrafficKind.files, 20000);
      final k = t.kinds;
      expect(k[TrafficKind.messages], 125 * 1010 - 25000);
      t.hopOpened();
      t.hopOpened();
      t.hopClosed();
      expect([t.hopsNow, t.hopsAll], [1, 2]);
    });

    test('the drive: no new writes within 5% of full', () async {
      var free = 40 * _gb;
      final t = Traffic(limits: const HostLimits(disk: 2 * _gb), drivePath: dir.path, spaceOf: (_) async => DriveSpace(mount: '/', total: 100 * _gb, free: free), now: () => clock);
      await t.lookAtDrive();
      expect([t.diskLow, t.roomFor(30 * _gb), t.roomFor(36 * _gb)], [false, true, false]);
      free = 4 * _gb;
      await t.lookAtDrive();
      expect([t.diskLow, t.roomFor(1)], [true, false]);
    });

    test('the drive is looked at every five minutes at rest, every thirty seconds in use, and as use begins', () async {
      var free = 40 * _gb, looks = 0;
      final t = Traffic(limits: const HostLimits(disk: 2 * _gb), drivePath: dir.path, now: () => clock, spaceOf: (_) async {
        looks++;
        return DriveSpace(mount: '/', total: 100 * _gb, free: free);
      });
      Future<int> run(int seconds, [void Function(int s)? each]) async {
        final before = looks;
        for (var s = 1; s <= seconds; s++) {
          each?.call(s);
          t.tick();
          await Future<void>.delayed(Duration.zero);
        }
        return looks - before;
      }

      await t.lookAtDrive();
      expect(await run(600), 2, reason: 'at rest');
      expect(await run(600, (s) => s % 20 == 1 ? t.inWait(80) : null), 2, reason: 'its link\'s pings are no use of it');
      expect(await run(600, (_) => t.inWait(1000)), 20, reason: 'in use');
      // Another program fills the drive while the relay rests: seen as soon as it is used again.
      await run(100);
      free = 4 * _gb;
      expect(await run(60), 0);
      expect(t.diskLow, isFalse);
      expect(await run(1, (_) => t.inWait(1 << 20)), 1);
      expect([t.diskLow, t.roomFor(1)], [true, false]);
      // Low, it is looked at as often as ever until it has room.
      expect(await run(60), 2);
      free = 40 * _gb;
      expect(await run(30), 1);
      expect(t.diskLow, isFalse);
      expect(await run(60), 0);
    });

    test('what goes by the drive\'s room gets a look no older than thirty seconds, one for all who wait', () async {
      var free = 40 * _gb, looks = 0;
      final t = Traffic(limits: const HostLimits(disk: 2 * _gb), drivePath: dir.path, now: () => clock, spaceOf: (_) async {
        looks++;
        return DriveSpace(mount: '/', total: 100 * _gb, free: free);
      });
      await t.lookAtDrive();
      free = 4 * _gb;
      for (var s = 0; s < 29; s++) {
        t.tick();
      }
      await t.lookIfOld();
      expect([looks, t.diskLow], [1, false]);
      t.tick();
      await Future.wait([t.lookIfOld(), t.lookIfOld()]);
      expect([looks, t.diskLow], [2, true]);
    });

    test('this machine\'s drives are found', () async {
      final d = await DriveSpace.of(dir.path);
      expect(d, isNotNull);
      expect(d!.total, greaterThan(d.free));
      expect(await DriveSpace.all(), isNotEmpty);
    }, testOn: 'mac-os || linux');

    test('Windows is asked for a drive\'s room itself, and PowerShell only where it doesn\'t say', () async {
      final before = DriveSpace.debugProcesses;
      final d = (await DriveSpace.of('${dir.path}\\not there yet'))!;
      expect(DriveSpace.debugProcesses, before, reason: 'no program started');
      final said = (await DriveSpace.all()).firstWhere((x) => x.mount == d.mount);
      expect(d.total, said.total);
      expect((d.free - said.free).abs(), lessThan(_gb));
    }, testOn: 'windows');

    test('where there is no Windows to ask, nothing is said, and it is asked as it was', () async {
      expect(await windowsDriveRoom(dir.path), isNull);
    }, testOn: 'mac-os || linux');
  });

  group('the hub under its caps', () {
    late Relay relay;
    late Hub hub;
    late String url;
    late Traffic traffic;
    late Directory dir;

    Future<void> boot(HostLimits l) async {
      dir = Directory.systemTemp.createTempSync('ghost-hub-limits');
      traffic = Traffic(limits: l, usageFile: File('${dir.path}/usage.json'));
      hub = Hub(wire: WireBudget(traffic: traffic), dataDir: dir, keepHeld: true);
      relay = Relay(hub: hub);
      url = 'ws://127.0.0.1:${await relay.start(port: 0)}/hub';
    }

    tearDown(() async {
      await relay.stop();
      traffic.close();
      dir.deleteSync(recursive: true);
    });

    test('over the download cap a sender waits, nothing is lost or closed, and the room\'s share is counted', () async {
      await boot(const HostLimits(disk: 2 * _gb, down: 64 << 10));
      final a = _Install(), b = _Install();
      await a.connect(url);
      await b.connect(url);
      final start = DateTime.now();
      // 6 x 32 KB: about 3 seconds at 64 KB a second, the bucket's 16 KB at once aside.
      for (var i = 0; i < 6; i++) {
        a.say(Hub.toRoom, _bytes(32 << 10));
      }
      for (var i = 0; i < 100 && b.frames.length < 6; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 100));
      }
      final took = DateTime.now().difference(start);
      expect(b.frames, hasLength(6), reason: 'waited, not refused');
      expect(took, greaterThan(const Duration(milliseconds: 2200)));
      expect([a.closed, b.closed], [false, false]);
      final r = traffic.usage.byRoom[roomHashOf(_room)]!;
      expect(r.down, greaterThanOrEqualTo(6 * (32 << 10)));
      expect(r.up, greaterThanOrEqualTo(6 * (32 << 10)));
      expect(traffic.usage.down, greaterThanOrEqualTo(6 * (32 << 10)));
    }, timeout: const Timeout(Duration(seconds: 30)));

    test('over the upload cap a joiner is handed the room\'s history slowly, counted as history; what is kept is on disk', () async {
      await boot(const HostLimits(disk: 2 * _gb, up: 64 << 10));
      final a = _Install();
      await a.connect(url);
      for (var i = 0; i < 6; i++) {
        a.say(Hub.toRoomKept, _bytes(32 << 10));
      }
      await Future<void>.delayed(const Duration(milliseconds: 300));
      expect(hub.keptIn(_room), 6);
      expect(hub.keptByRoom()[_room], greaterThan(6 * (32 << 10)));
      hub.heldStore!.flushNow();
      expect(hub.heldStore!.live, 6, reason: 'kept on disk too');
      final b = _Install();
      final start = DateTime.now();
      await b.connect(url);
      for (var i = 0; i < 100 && b.frames.length < 6; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 100));
      }
      expect(b.frames, hasLength(6));
      expect(DateTime.now().difference(start), greaterThan(const Duration(milliseconds: 2000)));
      expect(traffic.kinds[TrafficKind.history], greaterThanOrEqualTo(6 * (32 << 10)));
      expect(b.closed, isFalse);
    }, timeout: const Timeout(Duration(seconds: 30)));

    test('with the drive nearly full, what comes is held in memory and nothing more written', () async {
      dir = Directory.systemTemp.createTempSync('ghost-hub-low');
      traffic = Traffic(limits: const HostLimits(disk: 2 * _gb), drivePath: dir.path, spaceOf: (_) async => const DriveSpace(mount: '/', total: 100 * _gb, free: 2 * _gb));
      await traffic.lookAtDrive();
      hub = Hub(wire: WireBudget(traffic: traffic), dataDir: dir, keepHeld: true);
      relay = Relay(hub: hub);
      url = 'ws://127.0.0.1:${await relay.start(port: 0)}/hub';
      final a = _Install();
      await a.connect(url);
      a.say(Hub.toRoomKept, _bytes(100));
      await Future<void>.delayed(const Duration(milliseconds: 200));
      expect(hub.keptIn(_room), 1);
      hub.heldStore!.flushNow();
      expect(hub.heldStore!.live, 0);
    });

    test('asked whether it is ready, it goes by the drive as it is, though nothing has passed for a while', () async {
      var free = 50 * _gb;
      dir = Directory.systemTemp.createTempSync('ghost-hub-ready');
      traffic = Traffic(limits: const HostLimits(disk: 2 * _gb), drivePath: dir.path, spaceOf: (_) async => DriveSpace(mount: '/', total: 100 * _gb, free: free));
      await traffic.lookAtDrive();
      hub = Hub(wire: WireBudget(traffic: traffic), dataDir: dir, keepHeld: true);
      relay = Relay(hub: hub);
      final port = await relay.start(port: 0), http = HttpClient();
      addTearDown(() => http.close(force: true));
      Future<(int, Object?)> ready() async {
        final res = await (await http.getUrl(Uri.parse('http://127.0.0.1:$port/readyz'))).close();
        return (res.statusCode, (jsonDecode(await utf8.decodeStream(res)) as Map)['diskLow']);
      }

      expect(await ready(), (HttpStatus.ok, false));
      free = 2 * _gb;
      for (var s = 0; s < 60; s++) {
        traffic.tick();
      }
      expect(traffic.diskLow, isFalse);
      expect(await ready(), (HttpStatus.serviceUnavailable, true));
    });
  });

  group('Files under its caps', () {
    late Directory dir;
    late Relay relay;
    late int port;
    late HttpClient http;
    late Traffic traffic;
    const space = 'abcdef0123456789abcdef0123456789';
    final token = 'e' * 64;
    final maya = _Person(1);
    var free = 50 * _gb;
    // What the drive's answer waits for, where it does.
    Future<void>? slow;

    Future<void> boot(HostLimits l) async {
      traffic = Traffic(limits: l, drivePath: dir.path, spaceOf: (_) async {
        await slow;
        return DriveSpace(mount: '/', total: 100 * _gb, free: free);
      });
      await traffic.lookAtDrive();
      relay = Relay(files: Files(dir: Directory('${dir.path}/files'), config: const FilesConfig(writesPerMinute: 5000), traffic: traffic));
      port = await relay.start(port: 0);
    }

    setUp(() async {
      free = 50 * _gb;
      slow = null;
      dir = await Directory.systemTemp.createTemp('ghost-files-caps');
      http = HttpClient();
    });
    tearDown(() async {
      http.close(force: true);
      await relay.stop();
      traffic.close();
      await dir.delete(recursive: true);
    });

    Future<({int status, Map json, List<int> bytes})> call(String method, String path, {bool sign = false, List<int> body = const []}) async {
      final req = await http.openUrl(method, Uri.parse('http://127.0.0.1:$port$path'));
      req.headers.set('authorization', 'Ghost $token');
      if (sign) maya.signed(method, path, body).forEach(req.headers.set);
      req.contentLength = body.length;
      req.add(body);
      final res = await req.close();
      final bytes = await res.fold<List<int>>([], (a, b) => a..addAll(b));
      Map json = const {};
      try {
        json = jsonDecode(utf8.decode(bytes)) as Map;
      } catch (_) {}
      return (status: res.statusCode, json: json, bytes: bytes);
    }

    List<int> json(Object o) => utf8.encode(jsonEncode(o));

    test('a file goes up and comes down at the caps\' pace, counted as files by its space', () async {
      await boot(const HostLimits(disk: 2 * _gb, up: 128 << 10, down: 128 << 10));
      await call('PUT', '/files/$space', sign: true, body: json({}));
      const size = 256 << 10;
      final id = (await call('POST', '/files/$space/blobs', sign: true, body: json({'size': size}))).json['id'] as String;
      final body = _bytes(size);
      var start = DateTime.now();
      expect((await call('PUT', '/files/$space/blobs/$id?offset=0', sign: true, body: body)).json['have'], size);
      expect(DateTime.now().difference(start), greaterThan(const Duration(milliseconds: 1500)));
      expect((await call('POST', '/files/$space/blobs/$id/done', sign: true)).json['done'], isTrue);
      start = DateTime.now();
      final got = await call('GET', '/files/$space/blobs/$id');
      expect(got.bytes, body);
      expect(DateTime.now().difference(start), greaterThan(const Duration(milliseconds: 1500)));
      expect(traffic.kinds[TrafficKind.files], greaterThanOrEqualTo(2 * size));
      final r = traffic.usage.byRoom[roomHashOf(space)]!;
      expect([r.up, r.down], [size, size]);
      expect(relay.files!.usedBySpace()[space], greaterThanOrEqualTo(size));
    }, timeout: const Timeout(Duration(seconds: 30)));

    test('no new file within 5% of a full drive, nor past the month\'s cap', () async {
      free = 6 * _gb;
      await boot(const HostLimits(disk: 2 * _gb));
      await call('PUT', '/files/$space', sign: true, body: json({}));
      expect((await call('POST', '/files/$space/blobs', sign: true, body: json({'size': 2 * _gb}))).status, HttpStatus.insufficientStorage);
      expect((await call('POST', '/files/$space/blobs', sign: true, body: json({'size': 1000}))).status, HttpStatus.created);
      traffic.setLimits(const HostLimits(disk: 2 * _gb, month: 10));
      traffic.inWait(10);
      final refused = await call('POST', '/files/$space/blobs', sign: true, body: json({'size': 1000}));
      expect(refused.status, HttpStatus.insufficientStorage);
      expect(refused.json['err'], contains('month'));
    });

    test('after a rest a file goes by the drive as it is, not as last looked at', () async {
      await boot(const HostLimits(disk: 2 * _gb));
      await call('PUT', '/files/$space', sign: true, body: json({}));
      // Filled by something else while nothing passed here.
      free = 6 * _gb;
      for (var s = 0; s < 60; s++) {
        traffic.tick();
      }
      expect(traffic.drive!.free, 50 * _gb);
      expect((await call('POST', '/files/$space/blobs', sign: true, body: json({'size': 2 * _gb}))).status, HttpStatus.insufficientStorage);
      expect(traffic.drive!.free, 6 * _gb);
      expect((await call('POST', '/files/$space/blobs', sign: true, body: json({'size': 1000}))).status, HttpStatus.created);
      // A drive that doesn't answer keeps nobody waiting: it stands as it last was.
      slow = Completer<void>().future;
      free = 4 * _gb;
      for (var s = 0; s < 60; s++) {
        traffic.tick();
      }
      expect((await call('POST', '/files/$space/blobs', sign: true, body: json({'size': 1000}))).status, HttpStatus.created);
      expect(traffic.drive!.free, 6 * _gb);
    }, timeout: const Timeout(Duration(seconds: 30)));
  });

  test('given no limits, every door is as it was: no traffic anywhere', () {
    expect(WireBudget().traffic, isNull);
    expect(WireBudget.shared.traffic, isNull);
    expect(Hub().traffic, isNull);
    expect(Files(dir: Directory.systemTemp).traffic, isNull);
  });
}
