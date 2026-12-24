// What the relay promises an account's synced data: no write over a newer one, nothing lost in a restart, and a refusal
// rather than a guess when its journal is damaged.
import 'dart:convert';
import 'dart:io';

import 'package:ghost_relay/handles.dart';
import 'package:ghost_relay/hub.dart';
import 'package:ghost_relay/relay.dart';
import 'package:test/test.dart';

void main() {
  late Directory dir;
  late Handles h;
  final id = 'b' * 32;

  setUp(() {
    dir = Directory.systemTemp.createTempSync('relay-sync-');
    h = Handles(dataDir: dir)..load();
  });

  tearDown(() async {
    await h.finishSync();
    dir.deleteSync(recursive: true);
  });

  Future<Map<String, Object?>> ask(
    Handles handles,
    String op, {
    String? base,
    String? blob,
    String? known,
    int slot = 0,
  }) async {
    late Map<String, Object?> result;
    await handles.said(id, {
      'dir': op,
      'v': 2,
      'rid': 42,
      'slot': slot,
      'base': ?base,
      'blob': ?blob,
      'known': ?known,
    }, (m) => result = m);
    expect(result['rid'], 42);
    return result;
  }

  test('satellite recovery is read-only, account bound and survives a restart', () async {
    for (final slot in [4, 5]) {
      expect((await ask(h, 'sync-write', base: '0', blob: 'sealed$slot', slot: slot))['ok'], true);
    }
    await h.finishSync();
    h = Handles(dataDir: dir)..load();
    for (final account in [id, 'a' * 32]) {
      late Map reply;
      await h.readLocal(account, {'index': 7, 'rid': 42, 'id': id, 'blob': 'replace'}, '', (m) => reply = m);
      expect(reply['dir'], 'edge-read');
      expect(reply['blob'], account == id ? 'sealed5' : null);
    }
    expect((await ask(h, 'sync-read', slot: 4))['blob'], 'sealed4');
    expect((await ask(h, 'sync-read', slot: 5))['blob'], 'sealed5');
  });

  test(
    'conditional writes survive restart before the directory snapshot',
    () async {
      final a = await ask(h, 'sync-write', base: '0', blob: 'one');
      expect(a['durable'], true);
      final rev = a['rev'] as String;
      expect((await ask(h, 'sync-write', base: '0', blob: 'one'))['rev'], rev);
      expect(
        (await ask(h, 'sync-write', base: '0', blob: 'lost'))['code'],
        'conflict',
      );
      expect((await ask(h, 'sync-read', known: rev))['unchanged'], true);
      final cold = Handles(dataDir: dir)..load();
      final reopened = await ask(cold, 'sync-read');
      expect(reopened['blob'], 'one');
      expect(reopened['epoch'], a['epoch']);
      expect((await ask(cold, 'sync-read', slot: 1))['blob'], isNull);
      expect(cold.keptBytes, 3);
      await cold.finishSync();
    },
  );

  test(
    'an unversioned read is protected from an intervening edit on another connection',
    () async {
      final replies = <Map<String, Object?>>[];
      void tell(Map<String, Object?> m) => replies.add(m);
      h.came(id, tell);
      await h.said(id, {'dir': 'curl-kept'}, tell);
      await ask(h, 'curl-keep', base: '0', blob: 'current');
      await h.said(id, {'dir': 'curl-keep', 'blob': 'stale'}, tell);
      expect(replies.last['code'], 'conflict');
      expect((await ask(h, 'curl-kept'))['blob'], 'current');
      h.went(id, tell);
    },
  );

  test(
    'a stale store generation and a damaged journal both fail closed',
    () async {
      late Map<String, Object?> response;
      await h.said(id, {
        'dir': 'sync-write',
        'slot': 0,
        'base': '0',
        'epoch': 'old',
        'blob': 'stale',
      }, (m) => response = m);
      expect(response['code'], 'store');
      await h.finishSync();
      final file = File('${dir.path}/sync.log')
        ..writeAsStringSync('broken\n', mode: FileMode.append);
      final before = file.readAsStringSync();
      final cold = Handles(dataDir: dir)..load();
      expect((await ask(cold, 'sync-read'))['code'], 'storage');
      expect(
        (await ask(cold, 'sync-write', base: '0', blob: 'one'))['code'],
        'storage',
      );
      await cold.finishSync();
      expect(file.readAsStringSync(), before);
    },
  );

  test(
    'unsupported or unbased writes cannot replace any sealed domain',
    () async {
      for (final op in ['sync-write', 'curl-keep', 'keep']) {
        expect((await ask(h, op, blob: 'one'))['code'], 'conflict');
        final r = await ask(h, op, blob: 'one', base: '0');
        expect(r['ok'], true);
        expect((await ask(h, op, blob: 'two', base: '0'))['code'], 'conflict');
      }
      expect(
        (await ask(h, 'sync-write', base: '0', blob: 'six', slot: 6))['dir'],
        'err',
      );
      expect(h.keptBytes, 9);
    },
  );

  test(
    'a failed commit is unavailable and fails readiness, liveness is independent',
    () async {
      Directory('${dir.path}/sync.log').createSync();
      final server = Relay(hub: Hub(handles: h));
      final port = await server.start(port: 0);
      final client = HttpClient();
      addTearDown(() async {
        client.close(force: true);
        await server.stop();
      });
      Future<int> health(String path) async {
        final response = await (await client.getUrl(
          Uri.parse('http://127.0.0.1:$port/$path'),
        )).close();
        final body =
            jsonDecode(await utf8.decoder.bind(response).join()) as Map;
        expect(body['storage'], 'memory');
        return response.statusCode;
      }

      expect(await health('readyz'), 200);
      expect(
        (await ask(h, 'sync-write', base: '0', blob: 'pending'))['code'],
        'storage',
      );
      expect((await ask(h, 'sync-read'))['code'], 'storage');
      expect(await health('readyz'), 503);
      expect(await health('livez'), 200);
    },
  );
}
