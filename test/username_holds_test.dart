import 'dart:convert';
import 'dart:io';

import 'package:ghost_relay/handles.dart';
import 'package:ghost_relay/hub.dart';
import 'package:ghost_relay/relay.dart';
import 'package:ghost_relay/username_holds.dart';
import 'package:test/test.dart';

void main() {
  test(
    'a sealed batch survives restart with pinned terms and a single expiration',
    () {
      final dir = Directory.systemTemp.createTempSync('holds-test-');
      addTearDown(() => dir.deleteSync(recursive: true));
      final id = 'a' * 32,
          helper = '0x' + '1' * 40,
          payer = '0x' + '2' * 40,
          recipient = '0x' + '3' * 40;
      const now = 1800000000000;
      final keys = [
        for (final name in ['maya', 'mira', 'river']) Handles.nameKey(name),
      ];
      final rows = {
        for (final key in keys)
          key: (
            payer: payer,
            recipient: recipient,
            nonce: '0x' + ('0' * 64),
            deadline: now ~/ 1000 + 600,
          ),
      };
      final first = UsernameHolds(dir);
      expect(
        first.lockBatch(
          id,
          'place',
          helper,
          rows,
          now,
          secondary: true,
          issued: null,
        ),
        isTrue,
      );
      final store = UsernameHolds(dir)..load(now + 5000);
      expect(store.broken, isFalse);
      expect(
        store.lockBatch(
          id,
          'place',
          helper,
          rows,
          now + 5000,
          secondary: true,
          issued: null,
        ),
        isTrue,
      );
      expect(
        store.lockBatch(
          id,
          'place',
          helper,
          rows,
          now + 5000,
          secondary: false,
          issued: null,
        ),
        isFalse,
      );
      for (final k in keys) {
        expect(store.at(k, now + 5000)!.batch, rows[k]);
        expect(store.blocks(k, 'b' * 32, now + 5000), isTrue);
        expect(store.cancel(k, id), isFalse);
        expect(store.seal(k, id, now + 600000, helper, now + 5000), isFalse);
        expect(store.at(k, now + 600000), isNull);
      }
      final next = Handles.nameKey('fourth');
      expect(
        store.reserve(
          next,
          id,
          'place',
          now + 5000,
          issued: (k) => k != keys.first,
        ),
        'conflict',
      );
      expect(
        first.reserve(next, id, 'place', now + 5000, issued: (k) => true),
        isNull,
      );
      first.sweep(now + 8000);
      expect(first.at(next, now + 8000)!.batch, isNull);
    },
  );
  test(
    'the three simultaneous rows still count towards the hourly limit after finality',
    () {
      final holds = UsernameHolds(null);
      final id = 'a' * 32, helper = '0x' + '1' * 40, payer = '0x' + '2' * 40;
      for (var i = 0; i < 5; i++) {
        final now = 1800000000000 + i * 5000;
        final rows = {
          for (var j = 0; j < 3; j++)
            Handles.nameKey('name' + (i * 3 + j).toString()): (
              payer: payer,
              recipient: payer,
              nonce: '0x' + ('0' * 64),
              deadline: now ~/ 1000 + 600,
            ),
        };
        expect(
          holds.lockBatch(
            id,
            '',
            helper,
            rows,
            now,
            secondary: true,
            issued: (_) => true,
          ),
          i < 4,
        );
        holds.sweep(now + 20);
        if (i == 4) expect(holds.at(rows.keys.first, now + 20), isNull);
      }
    },
  );

  var clock = DateTime.utc(2026, 12, 1);
  const config = HandlesConfig(collectibles: true, adminNames: ['ops']);
  Handles open([Directory? directory]) =>
      Handles(config: config, dataDir: directory, now: () => clock)..load();
  late Handles h;
  setUp(() {
    h = open();
    h.came('a', (_) {}, key: [1]);
    h.came('b', (_) {}, key: [2]);
  });
  tearDown(() => h.save());

  Future<Map> message(String id, String name, String op) async {
    late Map result;
    await h.said(id, {
      'dir': op == 'claim' ? 'claim' : 'collectible',
      'op': op,
      'name': name,
      'id': 'a',
    }, (m) => result = m);
    return result;
  }

  test(
    'same canonical key for holds and claims; the sender is the authenticated connection',
    () async {
      final answers = await Future.wait([
        message('a', ' @MAYA ', 'reserve'),
        message('b', 'maya', 'reserve'),
      ]);
      expect(answers.first['status'], 'held');
      expect(answers.last['err'], 'unavailable');
      expect((await message('b', 'maya', 'cancel'))['ok'], false);
      expect((await message('b', 'maya', 'claim'))['err'], 'taken');
      expect(h.holder('maya'), isNull);
      expect((await message('a', 'maya', 'claim'))['ok'], true);
      expect((await message('b', 'maya', 'reserve'))['ok'], false);
      expect((await message('a', 'maya', 'cancel'))['status'], 'owned');
      expect(h.ownsName('a', 'maya'), true);
    },
  );

  test(
    'protected, malformed, unproved and disabled requests cannot hold names',
    () async {
      for (final name in [
        'ops',
        'ADMIN',
        'matt',
        '@@Support',
        'a..b',
        '_dot',
        ' ab ',
        'ab🙂',
      ]) {
        expect(
          (await message('a', name, 'reserve'))['ok'],
          false,
          reason: name,
        );
      }
      expect((await message('c', 'maya', 'reserve'))['dir'], 'err');
      expect(
        Handles().collectible('a', '', 'maya', 'reserve')['err'],
        'disabled',
      );
      expect(h.collectible(null, 'localhost', 'maya', 'reserve')['ok'], false);
    },
  );

  test(
    'a retry cannot extend a hold; no second hold before cancellation or expiry',
    () async {
      final deadline = (await message('a', 'maya', 'reserve'))['expires'];
      clock = clock.add(const Duration(minutes: 9));
      expect((await message('a', 'maya', 'reserve'))['expires'], deadline);
      expect((await message('a', 'sam', 'reserve'))['err'], 'conflict');
      clock = clock.add(const Duration(minutes: 1));
      expect((await message('b', 'maya', 'claim'))['ok'], true);
      expect((await message('a', 'sam', 'reserve'))['status'], 'held');
      expect((await message('a', 'sam', 'cancel'))['status'], 'available');
      expect((await message('a', 'tim', 'reserve'))['status'], 'held');
      await message('a', 'tim', 'cancel');
      expect((await message('a', 'bob', 'reserve'))['err'], 'limit');
    },
  );

  test(
    'restart preserves the deadline without name text, corrupt state fails closed',
    () {
      final directory = Directory.systemTemp.createTempSync();
      addTearDown(() => directory.deleteSync(recursive: true));
      final hold = open(directory).collectible('a', '', 'maya', 'reserve');
      final file = File('${directory.path}/username-holds.json');
      expect(file.readAsStringSync(), isNot(contains('maya')));
      expect(
        open(directory).collectible('a', '', 'maya', 'lookup')['expires'],
        hold['expires'],
      );
      expect(
        open(directory).collectible('b', '', 'maya', 'lookup')['status'],
        'busy',
      );
      clock = clock.add(UsernameHolds.lifetime);
      expect(
        open(directory).collectible('b', '', 'maya', 'lookup')['status'],
        'available',
      );
      file.writeAsStringSync('bad');
      expect(
        open(directory).collectible('a', '', 'maya', 'reserve')['err'],
        'down',
      );
    },
  );

  test(
    'the web portal can only query availability, never the holder, wallet or expiry',
    () async {
      final relay = Relay(hub: Hub(handles: h));
      final port = await relay.start(port: 0);
      addTearDown(relay.stop);
      final client = HttpClient();
      addTearDown(client.close);
      final url = Uri.parse('http://127.0.0.1:$port/usernames/lookup');
      Future<Map> get() async {
        final request = await client.postUrl(url);
        request.headers.contentType = ContentType.json;
        request.write(jsonEncode({'name': 'Maya', 'op': 'reserve', 'id': 'a'}));
        final response = await request.close();
        expect(response.statusCode, 200);
        expect(response.headers.value('cache-control'), 'no-store');
        return jsonDecode(await response.transform(utf8.decoder).join()) as Map;
      }

      expect((await get())['status'], 'available');
      expect((await get())['status'], 'available');
      h.collectible('a', '', 'maya', 'reserve');
      expect(await get(), {
        'dir': 'collectible',
        'op': 'lookup',
        'name': 'maya',
        'ok': true,
        'status': 'busy',
      });
      final post = await (await client.getUrl(url)).close();
      expect(post.statusCode, 405);
      await post.drain<void>();
    },
  );
}
