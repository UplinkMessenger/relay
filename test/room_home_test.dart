import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';
import 'dart:io';

import 'package:ghost_relay/federation.dart';
import 'package:ghost_relay/hub.dart';
import 'package:test/test.dart';

import 'fed_support.dart';

/// Rooms kept on one relay (`GHOST_ROOM_HOME`; Matt, 2026-12-06: someone on another of Uplink's relays saw every member
/// of a circle offline): a relay with a rooms' relay passes its people's rooms there over the link it keeps, and the
/// rooms' relay serves them only for the relays it keeps linked.
void main() {
  const room = '0123456789abcdef0123456789abcdef';
  const urls2 = ['wss://near.test/hub', 'wss://home.test/hub'];
  final token = 'ab' * 32;

  List<int> roomPacket(List<int> bytes) => [Hub.toRoomKept, ...unhex(room), ...bytes];

  test('read from the environment: one of the kept relays, or passed over as a problem', () {
    final c = FedConfig.fromEnvironment({'GHOST_FED': 'open', 'GHOST_FED_KEEP': 'home.test', 'GHOST_ROOM_HOME': 'home.test'});
    expect(c.roomHome, 'wss://home.test/hub');
    final d = FedConfig.fromEnvironment({'GHOST_FED': 'open', 'GHOST_FED_KEEP': 'home.test', 'GHOST_ROOM_HOME': 'other.test'});
    expect(d.roomHome, '');
    expect(d.problems.where((p) => p.startsWith('GHOST_ROOM_HOME')), hasLength(1));
  });

  Future<(FakeNet, TestRelay, TestRelay)> twoRelays() async {
    final net = FakeNet();
    final urls = ['wss://home.test/hub', 'wss://near.test/hub'];
    final home = TestRelay(net, 'home.test', seed: 1, keep: urls);
    final near = TestRelay(net, 'near.test', seed: 2, keep: urls, roomHome: urls.first);
    await net.pass(const Duration(seconds: 1));
    await net.settle();
    expect(near.fed.roomsAway, isTrue);
    return (net, home, near);
  }

  test('an authorized space joins both surviving histories under one replay fence', () async {
    final dir = Directory.systemTemp.createTempSync('edge-recovery-');
    addTearDown(() => dir.deleteSync(recursive: true));
    final isolated = FakeNet();
    final old = TestRelay(isolated, 'near.test', hubData: dir, seed: 2);
    old.hub.start();
    final first = Install();
    await first.signIn(old);
    first.say({'join': room, 'token': token});
    await isolated.settle();
    first.socket.add(Uint8List.fromList(roomPacket([17])));
    await isolated.settle();
    await old.hub.stopAsync();

    final net = FakeNet();
    final home = TestRelay(net, 'home.test', seed: 1, keep: urls2);
    final near = TestRelay(net, 'near.test', seed: 2, keep: urls2, roomHome: home.url, hubData: dir);
    near.hub.start();
    addTearDown(near.hub.stopAsync);
    await net.pass(const Duration(seconds: 1));
    await net.settle();
    expect(near.hub.keptIn(room), 1);
    final writer = Install(), reader = Install();
    await writer.signIn(home);
    writer.say({'join': room, 'token': token});
    await net.settle();
    writer.socket.add(Uint8List.fromList(roomPacket([18])));
    await net.settle();
    await reader.signIn(near);
    reader.say({'join': room, 'token': 'ff' * 32, 'replay': 3, 'recover': true});
    await net.settle();
    expect(reader.frames, isEmpty);
    reader.say({'join': room, 'token': token, 'replay': 4, 'recover': true});
    await net.settle();
    expect(reader.said.last['count'], 2);
    expect(reader.frames.map((f) => f.last), [17, 18, 4]);
    expect(home.hub.keptIn(room), 1);
  });

  test('an edge forwards replay fences, admission receipts and versioned sync to one home', () async {
    final (net, home, near) = await twoRelays();
    final writer = Install(), reader = Install();
    await writer.signIn(near);
    writer.say({'join': room, 'token': token, 'replay': 1, 'after': 0});
    await net.settle();
    expect(writer.said.last['count'], 0);
    expect(writer.frames.last.first, Hub.replayEnd);
    writer.socket.add(Uint8List.fromList([Hub.toRoomConfirmed, ...unhex(room), 0, 0, 0, 5, 42]));
    await net.settle();
    expect(writer.said.last, containsPair('receipt', 5));
    expect(writer.said.last['kept'], true);
    expect([near.hub.keptIn(room), home.hub.keptIn(room)], [0, 1]);
    await reader.signIn(near);
    reader.say({'join': room, 'token': token, 'replay': 6, 'after': 0});
    await net.settle();
    expect(reader.said.last['count'], 1);
    expect(reader.frames.map((f) => f.first), [Hub.toRoom, Hub.replayEnd]);
    expect(reader.frames.map((f) => f.last), [42, 6]);
    writer.say({'dir': 'sync-write', 'v': 2, 'rid': 7, 'slot': 0, 'base': '0', 'blob': 'sealed'});
    await net.settle();
    expect(writer.said.last, containsPair('rid', 7));
    expect(writer.said.last['ok'], true);
    expect([near.handles.keptBytes, home.handles.keptBytes], [0, 6]);
    // A read on this edge cannot be redirected to another account or
    // turned into a write. A normal read still goes to home afterwards.
    await near.handles.said(writer.id, {'dir': 'sync-write', 'slot': 0, 'base': '0', 'blob': 'older'}, (_) {});
    reader.say({'dir': 'edge-read', 'index': 2, 'id': writer.id, 'rid': 5});
    writer.say({'dir': 'edge-read', 'index': 2, 'rid': 6, 'blob': 'overwrite'});
    await net.settle();
    expect(reader.said.last['dir'], 'edge-read');
    expect(reader.said.last['blob'], isNull);
    expect(writer.said.last['blob'], 'older');
    writer.say({'dir': 'sync-read', 'v': 2, 'slot': 0, 'rid': 9});
    await net.settle();
    expect(writer.said.last['blob'], 'sealed');
    final sibling = Install.copyOf(writer);
    await sibling.signIn(home, device: 'b' * 16);
    sibling.say({'dir': 'sync-read', 'v': 2, 'slot': 0, 'rid': 8});
    await net.settle();
    expect(sibling.said.last['blob'], 'sealed');
    expect(sibling.said.last['epoch'], writer.said.last['epoch']);
  });

  test('someone on another relay is in the room with those on the rooms\' relay: who comes and goes, what is said, what was kept', () async {
    final (net, home, near) = await twoRelays();
    final x = Install(), y = Install(), z = Install();
    await x.signIn(home);
    await y.signIn(near);
    x.say({'join': room, 'token': token});
    await net.settle();
    expect(x.said.last, containsPair('ok', true));
    // x keeps something in the room before y comes.
    x.socket.add(Uint8List.fromList(roomPacket([1, 2, 3])));
    await net.settle();

    y.say({'join': room, 'token': token});
    await net.settle();
    final joined = y.said.lastWhere((m) => m['room'] == room && m.containsKey('ok'));
    expect(joined['ok'], isTrue);
    expect(joined['members'], [x.id], reason: 'the room is the one on the rooms\' relay');
    expect(y.frames.any((f) => f.length > 33 && f.sublist(33).join(',') == '1,2,3'), isTrue, reason: 'handed what the room kept');
    expect(x.said.any((m) => m['room'] == room && m['came'] == y.id), isTrue);

    // What y says reaches x, and x's reaches y.
    y.socket.add(Uint8List.fromList([Hub.toRoom, ...unhex(room), 9, 9]));
    x.socket.add(Uint8List.fromList([Hub.toRoom, ...unhex(room), 7, 7]));
    await net.settle();
    expect(x.frames.any((f) => f[0] == Hub.toRoom && f.sublist(17, 33).join(',') == unhex(y.id).join(',') && f.sublist(33).join(',') == '9,9'), isTrue);
    expect(y.frames.any((f) => f[0] == Hub.toRoom && f.sublist(17, 33).join(',') == unhex(x.id).join(',') && f.sublist(33).join(',') == '7,7'), isTrue);

    // A look from a third, on the near relay too, sees both.
    await z.signIn(near);
    z.say({'look': room, 'token': token});
    await net.settle();
    final look = z.said.lastWhere((m) => m['room'] == room && m.containsKey('look'));
    expect((look['look'] as List).toSet(), {x.id, y.id});

    // y's app closes: x is told y went.
    y.leave();
    await net.settle();
    expect(x.said.any((m) => m['room'] == room && m['went'] == y.id), isTrue);
  });

  test('the link to the rooms\' relay going: the near relay\'s people in rooms are closed, to come back to them where they are', () async {
    final (net, home, near) = await twoRelays();
    final x = Install(), y = Install();
    await x.signIn(home);
    await y.signIn(near);
    x.say({'join': room, 'token': token});
    y.say({'join': room, 'token': token});
    await net.settle();
    // Both links between them go (each relay dialled the other), and the rooms' relay can't be dialled.
    net.down.addAll([home.url, near.url]);
    net.cut(home.url);
    net.cut(near.url);
    await net.settle();
    await net.pass(const Duration(seconds: 1));
    await net.settle();
    expect([y.socket.isOpen, y.socket.other.code], [false, 4012], reason: 'its rooms were on the other relay');
    expect(x.said.any((m) => m['room'] == room && m['went'] == y.id), isTrue, reason: 'the rooms\' relay let it go with the link');
  });

  test('rooms deferred while the rooms\' relay was out of reach: closed once it is linked, to be joined there', () async {
    final net = FakeNet();
    final urls = ['wss://home.test/hub', 'wss://near.test/hub'];
    net.down.add(urls.first);
    final near = TestRelay(net, 'near.test', seed: 2, keep: urls, roomHome: urls.first);
    final y = Install();
    await y.signIn(near);
    y.say({'join': room, 'token': token});
    await net.settle();
    expect(y.said.last, containsPair('retry', true));
    y.say({'dir': 'curl-keep', 'blob': 'isolated'});
    await net.settle();
    expect(y.said.last, containsPair('retry', true));
    expect(near.handles.keptBytes, 0);
    TestRelay(net, 'home.test', seed: 1, keep: urls);
    net.down.remove(urls.first);
    await net.pass(const Duration(minutes: 11));
    await net.settle();
    expect(near.fed.roomsAway, isTrue);
    expect([y.socket.isOpen, y.socket.other.code], [false, 4012]);
  });

  // Matt, 2026-12-07: "I'm sending messages in general on one device from NJ relay and not seeing it show up on another
  // device on the NJ relay". Each of two relays that keep each other dials the other, so there are two links between
  // them, made at different moments; a connection is held on the rooms' relay under the link it signed in over.
  test('a second link to the rooms\' relay made after someone joined: what they say still reaches the room', () async {
    final (net, home, near) = await twoRelays();
    // The rooms' relay's own link to the near relay goes, and its next dial is under way until let go: only the near
    // relay's link is up, as when the two start a moment apart.
    final wait = net.held[near.url] = Completer<void>();
    net.cut(near.url);
    await net.pass(const Duration(seconds: 1));
    await net.settle();
    expect(near.fed.roomsAway, isTrue);
    final x = Install(), y = Install();
    await x.signIn(home);
    await y.signIn(near);
    x.say({'join': room, 'token': token});
    y.say({'join': room, 'token': token});
    await net.settle();
    expect(near.fed.links, 1);
    // The second link comes.
    net.held.remove(near.url);
    wait.complete();
    await net.pass(const Duration(minutes: 11));
    await net.settle();
    expect(near.fed.links, 2);
    y.socket.add(Uint8List.fromList([Hub.toRoom, ...unhex(room), 9, 9]));
    x.socket.add(Uint8List.fromList([Hub.toRoom, ...unhex(room), 7, 7]));
    await net.settle();
    if (y.socket.isOpen) {
      expect(x.frames.any((f) => f[0] == Hub.toRoom && f.sublist(33).join(',') == '9,9'), isTrue, reason: 'what y said reached the room');
      expect(y.frames.any((f) => f[0] == Hub.toRoom && f.sublist(33).join(',') == '7,7'), isTrue);
    } else {
      expect(y.socket.other.code, 4012, reason: 'or it was closed to come back');
    }
  });

  test('one of the two links to the rooms\' relay going, the one someone joined over: closed to come back, never left in no room', () async {
    final (net, home, near) = await twoRelays();
    expect(near.fed.links, 2);
    final x = Install(), y = Install();
    await x.signIn(home);
    await y.signIn(near);
    x.say({'join': room, 'token': token});
    y.say({'join': room, 'token': token});
    await net.settle();
    // Each link in turn: whichever y's rooms went over, y is either still in the room or closed to come back.
    for (final url in urls2) {
      net.cut(url);
      await net.settle();
      if (!y.socket.isOpen) break;
      x.socket.add(Uint8List.fromList([Hub.toRoom, ...unhex(room), 7, url.length]));
      await net.settle();
      expect(y.frames.any((f) => f[0] == Hub.toRoom && f.sublist(33).join(',') == '7,${url.length}'), isTrue, reason: 'still in the room after the link by $url went');
      await net.pass(const Duration(seconds: 1));
      await net.settle();
    }
    if (!y.socket.isOpen) expect(y.socket.other.code, 4012);
  });

  test('the sign-in answer says where the rooms are: the rooms\' relay\'s address on the near relay, nothing on the rooms\' relay itself', () async {
    final (_, home, near) = await twoRelays();
    final x = Install(), y = Install();
    expect(await x.signIn(near), containsPair('rooms', 'wss://home.test/hub'));
    expect((await y.signIn(home)).containsKey('rooms'), isFalse);
  });

  test('a connection left in this relay\'s own rooms while the rooms\' relay is linked is closed by the half-minute check', () async {
    final net = FakeNet();
    final urls = ['wss://home.test/hub', 'wss://near.test/hub'];
    net.down.add(urls.first);
    final near = TestRelay(net, 'near.test', seed: 2, keep: urls, roomHome: urls.first);
    // The link's coming goes unheard here, as if its word were lost: only the check puts it right.
    near.fed.onRoomHome = () {};
    final y = Install();
    expect(await y.signIn(near), containsPair('rooms', ''), reason: 'its rooms are here while the link is down');
    TestRelay(net, 'home.test', seed: 1, keep: urls);
    net.down.remove(urls.first);
    await net.pass(const Duration(minutes: 11));
    await net.settle();
    expect(near.fed.roomsAway, isTrue);
    expect(y.socket.isOpen, isTrue, reason: 'nothing closed it yet');
    expect(near.hub.checkRoomHome(), 1);
    await net.settle();
    expect([y.socket.isOpen, y.socket.other.code], [false, 4012]);
    final z = Install();
    expect(await z.signIn(near), containsPair('rooms', 'wss://home.test/hub'), reason: 'back, its rooms are on the rooms\' relay');
    expect(near.hub.checkRoomHome(), 0, reason: 'where they belong, nothing more is closed');
  });

  test('who is here is one across the two: watched from either, someone on the near relay comes, is away and goes', () async {
    final (net, home, near) = await twoRelays();
    final x = Install(), y = Install(), w = Install();
    await x.signIn(home);
    x.say({'watch': [y.id]});
    await net.settle();
    expect(x.said.last['here'], isEmpty);
    await y.signIn(near);
    await net.settle();
    expect(x.said.any((m) => m['came'] == y.id), isTrue, reason: 'y signed in on the near relay');
    // y watches x (on the rooms' relay) and w (on the near relay too): both answered by the rooms' relay.
    await w.signIn(near);
    await net.settle();
    y.say({'watch': [x.id, w.id]});
    await net.settle();
    expect((y.said.lastWhere((m) => m.containsKey('here'))['here'] as List).toSet(), {x.id, w.id});
    y.say({'away': true});
    await net.settle();
    expect(x.said.any((m) => m['away'] == y.id && m['is'] == true), isTrue);
    y.say({'mode': 'busy'});
    await net.settle();
    expect(x.said.any((m) => m['busy'] == y.id && m['is'] == true), isTrue);
    // y on the rooms' relay too, with another device: leaving the near relay doesn't make them gone.
    final y2 = Install.copyOf(y);
    await y2.signIn(home, device: 'second');
    await net.settle();
    y.leave();
    await net.settle();
    expect(x.said.any((m) => m['went'] == y.id), isFalse);
    y2.leave();
    await net.settle();
    expect(x.said.any((m) => m['went'] == y.id), isTrue);
    // w goes: y, watching from the near relay, is told.
    w.leave();
    await net.settle();
    expect(y.socket.isOpen, isFalse, reason: 'y left earlier');
  });

  test('accounts, invite words and invites are asked of the rooms\' relay', () async {
    final (net, home, near) = await twoRelays();
    final y = Install();
    await y.signIn(near);
    for (final dir in ['acct-get', 'word', 'invites']) {
      y.say({'dir': dir});
    }
    await net.settle();
    expect(y.said.where((m) => m['dir'] == 'err').map((m) => m['about']), ['acct-get', 'word', 'invites'], reason: 'answered (by a relay keeping none) after going there and back');
    expect(home.hub.guestsOf(y.id), 1, reason: 'asked of the rooms\' relay, which holds y\'s connection');
  });

  test('a relay the rooms\' relay doesn\'t keep linked can\'t put anyone in its rooms', () async {
    final net = FakeNet();
    final home = TestRelay(net, 'home.test', seed: 1, keep: ['wss://home.test/hub']);
    // It links (federation is open) and names the rooms' relay its own; the rooms' relay doesn't keep it.
    final rogue = TestRelay(net, 'rogue.test', seed: 3, keep: ['wss://home.test/hub'], roomHome: 'wss://home.test/hub');
    await net.pass(const Duration(seconds: 1));
    await net.settle();
    expect(rogue.fed.roomsAway, isTrue);
    final x = Install(), y = Install();
    await x.signIn(home);
    x.say({'watch': [y.id]});
    await net.settle();
    await y.signIn(rogue);
    x.say({'join': room, 'token': token});
    y.say({'join': room, 'token': token});
    await net.settle();
    expect(x.said.any((m) => m['came'] == y.id), isFalse);
    expect(jsonEncode(x.said), isNot(contains(y.id)), reason: 'neither in the room nor shown as here');
    expect(home.hub.guestsOf(y.id), 0);
  });
}
