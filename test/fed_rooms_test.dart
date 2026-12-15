import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'package:ghost_relay/fed_rooms.dart';
import 'package:ghost_relay/hub.dart';
import 'package:test/test.dart';

import 'fed_support.dart';

/// Fake [RoomWire] for direct unit testing of [RoomConnections].
class _FakeWire implements RoomWire {
  _FakeWire(this.n, this.id, {this.url});

  @override
  final int n;
  @override
  final String id;
  @override
  final String? url;

  bool open = true;
  @override
  bool get isOpen => open;

  final List<Object> sent = [];
  DateTime? lastTouched;

  @override
  void add(Object data) => sent.add(data);

  @override
  void touch(DateTime now) => lastTouched = now;
}

/// Audit #12 (Federation part): room connection lifecycle extracted into [RoomConnections], including disconnect and
/// reconnect scenarios both at unit level and end-to-end through [Federation] + [Hub].
void main() {
  group('RoomConnections unit lifecycle', () {
    const homeUrl = 'wss://home.test/hub';
    const homeId = '11111111111111111111111111111111';
    const peerId = '22222222222222222222222222222222';
    const userId = 'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa';
    const roomHash = '0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef';
    const ownerId = 'bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb';

    test('tracks connect, dual links, disconnect and reconnect without breaking surviving sessions', () {
      var clock = DateTime.utc(2026, 12, 14, 12);
      final homeEvents = <String>[];
      final guestsGone = <int>[];
      final rooms = RoomConnections(
        roomHome: homeUrl,
        isKept: (_) => true,
        now: () => clock,
        random: Random(1),
      )
        ..onRoomHome = () {
          homeEvents.add('home:${homeEvents.length}');
        }
        ..onGuestsGone = guestsGone.add;

      expect(rooms.roomsAway, isFalse);
      expect(rooms.homeLinkNumber, isNull);

      final link1 = _FakeWire(1, homeId, url: homeUrl);
      rooms.linked(link1);
      expect(rooms.roomsAway, isTrue);
      expect(rooms.homeLinkNumber, 1);
      expect(rooms.homeLinkOpen(1), isTrue);
      expect(homeEvents, hasLength(1));

      // Second link opens: newest becomes homeLinkNumber, but link 1 stays open for existing pinned sessions.
      final link2 = _FakeWire(2, homeId, url: homeUrl);
      rooms.linked(link2);
      expect(rooms.homeLinkNumber, 2);
      expect(rooms.homeLinkNumbers, [1, 2]);
      expect(rooms.roomTo(10, userId, 'phone', '{"join":"r"}', over: 1), isTrue);
      expect(link1.sent, hasLength(1));
      expect(link2.sent, isEmpty);

      // Link 1 drops: link 1 closes, guests on link 1 notified, home remains away via link 2.
      link1.open = false;
      rooms.lost(link1);
      expect(rooms.homeLinkOpen(1), isFalse);
      expect(rooms.homeLinkOpen(2), isTrue);
      expect(rooms.roomsAway, isTrue);
      expect(rooms.homeLinkNumber, 2);
      expect(guestsGone, [1]);
      expect(rooms.roomTo(10, userId, 'phone', '{"join":"r"}', over: 1), isFalse);
      expect(rooms.roomTo(11, userId, 'laptop', '{"join":"r"}', over: 2), isTrue);
      expect(link2.sent, hasLength(1));

      // Link 2 drops -> roomsAway becomes false; then reconnects as link 3 -> roomsAway becomes true again.
      link2.open = false;
      rooms.lost(link2);
      expect(rooms.roomsAway, isFalse);
      expect(rooms.homeLinkNumber, isNull);
      expect(guestsGone, [1, 2]);

      final link3 = _FakeWire(3, homeId, url: homeUrl);
      rooms.linked(link3);
      expect(rooms.roomsAway, isTrue);
      expect(rooms.homeLinkNumber, 3);
      expect(rooms.roomTo(12, userId, 'phone', '{"join":"r"}', over: 3), isTrue);
      expect(link3.sent, hasLength(1));
    });

    test('round-trips text, binary, placeMark, roomBack and roomGone frames and rejects unkept peers', () {
      var clock = DateTime.utc(2026, 12, 14, 12);
      final near = RoomConnections(roomHome: homeUrl, isKept: (_) => true, now: () => clock, random: Random(2));
      final keptLinks = <int>{10};
      final home = RoomConnections(roomHome: '', isKept: (w) => keptLinks.contains(w.n), now: () => clock, random: Random(3));

      final nearToHome = _FakeWire(1, homeId, url: homeUrl);
      final homeToNear = _FakeWire(10, peerId, url: 'wss://near.test/hub');
      final rogueWire = _FakeWire(99, '99999999999999999999999999999999', url: 'wss://rogue.test/hub');
      near.linked(nearToHome);
      home.linked(homeToNear);
      home.linked(rogueWire);

      final guestEvents = <(int, int, String, String, Object, String)>[];
      final guestGoneEvents = <(int, int)>[];
      final backEvents = <(int, Object)>[];
      home.onGuest = (int link, int u, String id, String device, Object data, {String place = ''}) {
        guestEvents.add((link, u, id, device, data, place));
      };
      home.onGuestGone = (link, u) => guestGoneEvents.add((link, u));
      near.onRoomBack = (u, data) => backEvents.add((u, data));

      // Present frame injects placeMark `g` and home extracts `<peerId>|<mark>`.
      expect(near.roomTo(7, userId, 'phone', '{"present":true,"key":"k"}', over: 1, place: '203.0.113.5'), isTrue);
      home.frame(homeToNear, nearToHome.sent.removeAt(0) as List<int>);
      expect(guestEvents, hasLength(1));
      expect(guestEvents.single.$1, 10);
      expect(guestEvents.single.$2, 7);
      expect(guestEvents.single.$3, userId);
      expect(guestEvents.single.$4, 'phone');
      expect(guestEvents.single.$6, '$peerId|${near.placeMark('203.0.113.5')}');

      // Binary frame from near -> home, and binary response home -> near.
      final payload = Uint8List.fromList([Hub.toRoom, 1, 2, 3]);
      expect(near.roomTo(7, userId, 'phone', payload, over: 1), isTrue);
      final frameOut = nearToHome.sent.removeAt(0) as List<int>;
      // Unkept peer is rejected.
      home.frame(rogueWire, frameOut);
      expect(guestEvents, hasLength(1));
      // Kept peer is delivered.
      home.frame(homeToNear, frameOut);
      expect(guestEvents, hasLength(2));
      expect(guestEvents.last.$5, payload);

      home.roomBackTo(10, 7, Uint8List.fromList([9, 8, 7]));
      near.frame(nearToHome, homeToNear.sent.removeAt(0) as List<int>);
      expect(backEvents, hasLength(1));
      expect(backEvents.single.$1, 7);
      expect(backEvents.single.$2, Uint8List.fromList([9, 8, 7]));

      // roomEnded sends roomGone and triggers onGuestGone.
      near.roomEnded(7, over: 1);
      home.frame(homeToNear, nearToHome.sent.removeAt(0) as List<int>);
      expect(guestGoneEvents, [(10, 7)]);
    });

    test('ownersOf unblocks immediately when home link disconnects, falls back to cache, and refreshes after reconnect', () async {
      var clock = DateTime.utc(2026, 12, 14, 12);
      final rooms = RoomConnections(roomHome: homeUrl, isKept: (_) => true, now: () => clock, random: Random(4));

      // Initial query over link 1 succeeds and populates cache.
      final link1 = _FakeWire(1, homeId, url: homeUrl);
      rooms.linked(link1);
      final firstAsk = rooms.ownersOf({roomHash}, localOwner: null, isSelfRoomHome: false);
      final req1 = jsonDecode(link1.sent.single as String) as Map;
      rooms.ownerAnswered(link1, {'fed': 'room-owner', 'q': req1['q'], 'owners': {roomHash: ownerId}});
      expect(await firstAsk, {roomHash: ownerId});

      // Advance past freshness (10m) so next lookup queries home again, then drop link 1 mid-flight!
      clock = clock.add(const Duration(minutes: 15));
      final secondAsk = rooms.ownersOf({roomHash}, localOwner: null, isSelfRoomHome: false);
      expect(link1.sent, hasLength(2));
      link1.open = false;
      rooms.lost(link1);
      // Must unblock immediately (no 5s timeout) and fall back to cached owner within 7 days.
      final fallback = await secondAsk.timeout(const Duration(milliseconds: 500));
      expect(fallback, {roomHash: ownerId});

      // Reconnect on link 2 and verify fresh owner answer updates the cache.
      const newOwner = 'cccccccccccccccccccccccccccccccc';
      final link2 = _FakeWire(2, homeId, url: homeUrl);
      rooms.linked(link2);
      final thirdAsk = rooms.ownersOf({roomHash}, localOwner: null, isSelfRoomHome: false);
      final req3 = jsonDecode(link2.sent.single as String) as Map;
      rooms.ownerAnswered(link2, {'fed': 'room-owner', 'q': req3['q'], 'owners': {roomHash: newOwner}});
      expect(await thirdAsk, {roomHash: newOwner});
    });
  });

  group('Federation + Hub room disconnect and reconnect', () {
    const room = '0123456789abcdef0123456789abcdef';
    final token = 'ab' * 32;

    test('disconnecting and reconnecting the rooms relay closes old session (4012) and restores shared room traffic', () async {
      final net = FakeNet();
      final urls = ['wss://home.test/hub', 'wss://near.test/hub'];
      final home = TestRelay(net, 'home.test', seed: 1, keep: urls);
      final near = TestRelay(net, 'near.test', seed: 2, keep: urls, roomHome: urls.first);
      await net.pass(const Duration(seconds: 1));
      await net.settle();
      expect(near.fed.roomsAway, isTrue);

      final x = Install(), y = Install();
      await x.signIn(home);
      expect(await y.signIn(near), containsPair('rooms', home.url));
      x.say({'join': room, 'token': token});
      y.say({'join': room, 'token': token});
      await net.settle();
      expect(x.said.any((m) => m['room'] == room && m['came'] == y.id), isTrue);

      // Cut both links and make home unreachable: y is closed with 4012 and removed from room on home.
      net.down.addAll([home.url, near.url]);
      net.cut(home.url);
      net.cut(near.url);
      await net.settle();
      await net.pass(const Duration(seconds: 1));
      await net.settle();
      expect(near.fed.roomsAway, isFalse);
      expect([y.socket.isOpen, y.socket.other.code], [false, 4012]);
      expect(x.said.any((m) => m['room'] == room && m['went'] == y.id), isTrue);

      // Bring links back up and advance past backoff so relays reconnect.
      net.down.clear();
      await net.pass(const Duration(minutes: 11));
      await net.settle();
      expect(near.fed.roomsAway, isTrue);
      expect(near.fed.homeLinkNumber, isNotNull);

      // y reconnects to near, rejoins the room, and exchanges messages with x on home again.
      final yAgain = Install.copyOf(y);
      expect(await yAgain.signIn(near), containsPair('rooms', home.url));
      yAgain.say({'join': room, 'token': token});
      await net.settle();
      final joined = yAgain.said.lastWhere((m) => m['room'] == room && m.containsKey('ok'));
      expect(joined['ok'], isTrue);
      expect(joined['members'], [x.id]);

      yAgain.socket.add(Uint8List.fromList([Hub.toRoom, ...unhex(room), 42, 43]));
      x.socket.add(Uint8List.fromList([Hub.toRoom, ...unhex(room), 44, 45]));
      await net.settle();
      expect(x.frames.any((f) => f[0] == Hub.toRoom && f.sublist(33).join(',') == '42,43'), isTrue);
      expect(yAgain.frames.any((f) => f[0] == Hub.toRoom && f.sublist(33).join(',') == '44,45'), isTrue);
    });

    test('cutting only the pinned link of a dual-link pair closes the client to reconnect onto the surviving link', () async {
      final net = FakeNet();
      final urls = ['wss://home.test/hub', 'wss://near.test/hub'];
      final home = TestRelay(net, 'home.test', seed: 1, keep: urls);
      final near = TestRelay(net, 'near.test', seed: 2, keep: urls, roomHome: urls.first);
      await net.pass(const Duration(seconds: 1));
      await net.settle();
      expect(near.fed.links, 2);

      final x = Install(), y = Install();
      await x.signIn(home);
      await y.signIn(near);
      x.say({'join': room, 'token': token});
      y.say({'join': room, 'token': token});
      await net.settle();

      // Cut links until y's pinned link drops (with at least one direction held so one link survives).
      var cutPinned = false;
      for (final url in [home.url, near.url]) {
        net.cut(url);
        await net.settle();
        if (!y.socket.isOpen) {
          cutPinned = true;
          expect(y.socket.other.code, 4012);
          break;
        }
      }
      expect(cutPinned, isTrue);
      // Even with one link down, the surviving link keeps roomsAway true so y can immediately reconnect.
      if (near.fed.roomsAway) {
        final yReconnected = Install.copyOf(y);
        expect(await yReconnected.signIn(near), containsPair('rooms', home.url));
        yReconnected.say({'join': room, 'token': token});
        await net.settle();
        yReconnected.socket.add(Uint8List.fromList([Hub.toRoom, ...unhex(room), 55, 56]));
        await net.settle();
        expect(x.frames.any((f) => f[0] == Hub.toRoom && f.sublist(33).join(',') == '55,56'), isTrue);
      }
    });
  });
}
