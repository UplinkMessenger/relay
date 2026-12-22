import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:ghost_relay/federation.dart';
import 'package:ghost_relay/files.dart';
import 'package:ghost_relay/held_store.dart';
import 'package:ghost_relay/hub.dart';
import 'package:ghost_relay/p256.dart';
import 'package:ghost_relay/peek.dart';
import 'package:ghost_relay/public_relays.dart';
import 'package:ghost_relay/pushes.dart';
import 'package:ghost_relay/relay.dart';
import 'package:ghost_relay/sha256.dart';
import 'package:test/test.dart';

import 'fed_support.dart';

/// Regression tests for Track 3 relay performance & reliability fixes:
/// - Single-pass `Hub._loadHeld()` via `HeldStore.load(onItem: ...)`
/// - `PublicStore.answerAsync` worker-isolate offload & capacity reservation
/// - `Pushes` & `Files` async background persistence via `KeptWhole.soon` + `flush()` consistency
/// - `Hub._packet` hot-path broadcast, zero-alloc `seq`/`idBytes`, & O(1) guest-per-link cap
/// - `Peek` hard overall deadline & `client.close(force: true)` on slow-drip servers

final class _CountingIO extends IOOverrides {
  _CountingIO(this._onRead);
  final void Function(String path) _onRead;

  @override
  File createFile(String path) => _CountingFile(super.createFile(path), _onRead);
}

class _CountingFile implements File {
  _CountingFile(this._inner, this._onRead);
  final File _inner;
  final void Function(String path) _onRead;

  @override
  Uint8List readAsBytesSync() {
    _onRead(_inner.path);
    return _inner.readAsBytesSync();
  }

  @override
  File get absolute => _CountingFile(_inner.absolute, _onRead);

  @override
  String get path => _inner.path;
  @override
  Uri get uri => _inner.uri;
  @override
  Directory get parent => _inner.parent;
  @override
  bool get isAbsolute => _inner.isAbsolute;
  @override
  bool existsSync() => _inner.existsSync();
  @override
  Future<bool> exists() => _inner.exists();
  @override
  int lengthSync() => _inner.lengthSync();
  @override
  Future<int> length() => _inner.length();
  @override
  String readAsStringSync({Encoding encoding = utf8}) => _inner.readAsStringSync(encoding: encoding);
  @override
  void deleteSync({bool recursive = false}) => _inner.deleteSync(recursive: recursive);
  @override
  Future<FileSystemEntity> delete({bool recursive = false}) => _inner.delete(recursive: recursive);
  @override
  RandomAccessFile openSync({FileMode mode = FileMode.read}) => _inner.openSync(mode: mode);
  @override
  Future<RandomAccessFile> open({FileMode mode = FileMode.read}) => _inner.open(mode: mode);
  @override
  void writeAsStringSync(String contents, {FileMode mode = FileMode.write, Encoding encoding = utf8, bool flush = false}) =>
      _inner.writeAsStringSync(contents, mode: mode, encoding: encoding, flush: flush);
  @override
  void writeAsBytesSync(List<int> bytes, {FileMode mode = FileMode.write, bool flush = false}) =>
      _inner.writeAsBytesSync(bytes, mode: mode, flush: flush);
  @override
  File renameSync(String newPath) => _inner.renameSync(newPath);
  @override
  void createSync({bool recursive = false, bool exclusive = false}) => _inner.createSync(recursive: recursive, exclusive: exclusive);
  @override
  FileStat statSync() => _inner.statSync();

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _SlowPeek extends Peek {
  _SlowPeek(this.site, {required super.timeout})
      : super(allowPrivate: true, lookup: (_) async => [InternetAddress.loopbackIPv4]);
  final Uri site;
  @override
  int portFor(Uri u) => site.port;
}

class _ClosingOnWriteSocket implements HubSocket {
  final _in = StreamController<Object?>(sync: true);
  final frames = <List<int>>[];
  final said = <Map>[];
  bool _open = true;
  bool closeOnFrame = false;

  @override
  Stream<Object?> get incoming => _in.stream;
  @override
  bool get isOpen => _open;

  void say(Object data) => _in.add(data);

  @override
  void add(Object data) {
    if (!_open) return;
    if (data is List<int>) {
      frames.add(Uint8List.fromList(data));
      if (closeOnFrame) {
        _open = false;
        _in.close();
      }
    } else if (data is String) {
      said.add(jsonDecode(data) as Map);
    }
  }

  @override
  Future<void> close([int? code, String? reason]) async {
    _open = false;
    if (!_in.isClosed) await _in.close();
  }
}

class _FilesSigner {
  _FilesSigner(int seed) : scalar = [for (var i = 0; i < 32; i++) (seed * 37 + i * 13 + 7) & 0xff] {
    key = P256.publicOf(scalar);
    id = Hub.nameOf(key);
    keyHex = hexOf(key);
  }

  final List<int> scalar;
  late final List<int> key;
  late final String id;
  late final String keyHex;
  final _rnd = Random(19);

  Future<({int status, Map body})> send(
    int port,
    String method,
    String path,
    String token, {
    List<int> body = const [],
    bool preHash = false,
  }) async {
    final c = HttpClient();
    try {
      final uri = Uri.parse('http://127.0.0.1:$port$path');
      final req = await c.openUrl(method, uri);
      final bodySha = hexOf(sha256(body));
      final now = DateTime.now().millisecondsSinceEpoch;
      final words = Files.signedWords(method, uri.path + (uri.hasQuery ? '?${uri.query}' : ''), now, bodySha);
      final nonce = [for (var i = 0; i < 32; i++) _rnd.nextInt(256)];
      final sig = P256.sign(scalar, utf8.encode(words), nonce);
      req.headers.set(HttpHeaders.authorizationHeader, 'Ghost $token');
      req.headers.set('x-ghost-key', base64Encode(key));
      req.headers.set('x-ghost-time', '$now');
      req.headers.set('x-ghost-sig', base64Encode(sig));
      if (preHash) {
        req.headers.set(Files.bodyShaHeader, bodySha);
        req.headers.set(Files.bodyLengthHeader, '${body.length}');
      }
      if (body.isNotEmpty) {
        req.contentLength = body.length;
        req.add(body);
      }
      final res = await req.close();
      final text = await utf8.decodeStream(res);
      return (status: res.statusCode, body: text.isEmpty ? const {} : jsonDecode(text) as Map);
    } finally {
      c.close(force: true);
    }
  }
}

void main() {
  group('single-pass Hub._loadHeld()', () {
    test('reads each non-empty segment file once and restores exact mailbox and room state', () async {
      final tmp = Directory.systemTemp.createTempSync('perf-held-single-');
      addTearDown(() => tmp.deleteSync(recursive: true));
      final heldDir = Directory('${tmp.path}/held');
      final clock = DateTime.utc(2026, 12, 22, 12);
      final alice = Install(), bob = Install(), carol = Install();
      final room = 'aa' * 16, token = 'bb' * 32, tokenHash = hexOf(sha256(utf8.encode(token)));

      // Build multiple segments with adds, cross-segment drops, same-segment add+drop,
      // and a compacted duplicate across segments.
      final seedStore = HeldStore(heldDir, segmentBytes: 512, slack: 1 << 20)..load();
      final s1 = seedStore.addMail(bob.id, clock, null, Uint8List.fromList([Hub.toPeer, ...unhex(alice.id), 10, 11]));
      final s2 = seedStore.addMail(bob.id, clock.add(const Duration(seconds: 1)), null, Uint8List.fromList([Hub.toPeer, ...unhex(alice.id), 20, 21]));
      final s3 = seedStore.addMail(carol.id, clock.add(const Duration(seconds: 2)), null, Uint8List.fromList([Hub.toPeer, ...unhex(alice.id), 30, 31]));
      // Same-segment drop: s3 added and dropped right away.
      seedStore.drop(s3);
      // Force several segments by adding enough records.
      final expectedBob = <List<int>>[
        [10, 11],
      ];
      for (var i = 0; i < 20; i++) {
        final payload = List<int>.filled(64, i + 1);
        seedStore.addMail(bob.id, clock.add(Duration(seconds: 10 + i)), null, Uint8List.fromList([Hub.toPeer, ...unhex(alice.id), ...payload]));
        expectedBob.add(payload);
      }
      // Cross-segment drop of s2 (which lived in an earlier segment).
      seedStore.drop(s2);
      // Room kept frames across segments.
      seedStore.addKept(room, tokenHash, clock.add(const Duration(seconds: 40)), Uint8List.fromList([Hub.toRoom, ...unhex(room), ...unhex(alice.id), 77, 88]));
      seedStore.addKept(room, tokenHash, clock.add(const Duration(seconds: 41)), Uint8List.fromList([Hub.toRoomReaction, ...unhex(room), ...unhex(alice.id), 99]));
      seedStore.close(since: clock.millisecondsSinceEpoch);

      final segFiles = heldDir.listSync().whereType<File>().where((f) => f.path.endsWith('.log')).toList()
        ..sort((a, b) => a.path.compareTo(b.path));
      expect(segFiles.length, greaterThanOrEqualTo(3), reason: 'need multiple segments to verify single-pass');

      // Append a duplicate copy of the first record from seg 1 into the last segment to simulate
      // a crash between compaction copy and old-segment deletion.
      final firstBytes = segFiles.first.readAsBytesSync();
      final firstRecLen = ByteData.sublistView(firstBytes, 8, 12).getUint32(0);
      final firstRecord = firstBytes.sublist(8, 8 + 8 + firstRecLen);
      segFiles.last.writeAsBytesSync(firstRecord, mode: FileMode.append, flush: true);

      final segReads = <String, int>{};
      late Hub restored;
      IOOverrides.runWithIOOverrides(
        () {
          restored = Hub(now: () => clock.add(const Duration(minutes: 1)), dataDir: tmp, keepHeld: true)..start();
        },
        _CountingIO((p) {
          final name = p.split(Platform.pathSeparator).last;
          if (RegExp(r'^seg-\d{8}\.log$').hasMatch(name)) {
            segReads[name] = (segReads[name] ?? 0) + 1;
          }
        }),
      );
      addTearDown(restored.stop);

      // Every segment file on disk must have been read exactly once, never twice!
      expect(segReads.length, segFiles.length);
      for (final e in segReads.entries) {
        expect(e.value, 1, reason: '${e.key} should be read once during Hub._loadHeld(), not twice');
      }

      // Exact counts and no duplicates from compaction copy or dropped entries.
      expect(restored.heldFor(bob.id), expectedBob.length);
      expect(restored.heldFor(carol.id), 0);
      expect(restored.keptIn(room), 2);
      expect(restored.heldStore!.contains(s1), isTrue);
      expect(restored.heldStore!.contains(s2), isFalse);
      expect(restored.heldStore!.contains(s3), isFalse);

      // Delivery order matches exactly.
      expect(await bob.signInTo(restored), {'ok': true, 'held': expectedBob.length});
      await pumpEventQueue();
      expect(bob.frames, [for (final p in expectedBob) handed(alice.id, p)]);

      bob.say({'join': room, 'token': token});
      await pumpEventQueue();
      expect(bob.frames.skip(expectedBob.length).toList(), [
        [Hub.toRoom, ...unhex(room), ...unhex(alice.id), 77, 88],
        [Hub.toRoomReaction, ...unhex(room), ...unhex(alice.id), 99],
      ]);
    });

    test('HeldStore.load(onItem:) recovers from a torn segment and marks degraded', () {
      final tmp = Directory.systemTemp.createTempSync('perf-held-torn-');
      addTearDown(() => tmp.deleteSync(recursive: true));
      final now = DateTime.utc(2026, 12, 22, 12);
      final store = HeldStore(tmp)..load();
      final s1 = store.addMail('ab' * 16, now, null, Uint8List.fromList([1, 2, 3]));
      final s2 = store.addMail('ab' * 16, now, null, Uint8List.fromList([4, 5, 6]));
      store.close(since: now.millisecondsSinceEpoch);

      final seg = tmp.listSync().whereType<File>().firstWhere((f) => f.path.endsWith('.log'));
      seg.writeAsBytesSync([0x00, 0x00, 0x00, 0x20, 0xde, 0xad], mode: FileMode.append, flush: true);

      final visited = <int>[];
      final reloaded = HeldStore(tmp);
      reloaded.load(frames: false, items: false, onItem: (item) => visited.add(item.seq));
      addTearDown(reloaded.close);
      expect(visited..sort(), [s1, s2]);
      expect(reloaded.degraded, isTrue);
      expect(reloaded.cleanSince, isNull);
    });
  });

  group('PublicStore.answerAsync', () {
    final room = 'ab' * 32;
    List<int> makeChunk(int size, int seed) => [for (var i = 0; i < size; i++) (i * 131 + seed) & 0xff];

    test('supports 1 MiB put/get, duplicate check, bad hash, full, and delete on disk', () async {
      final tmp = Directory.systemTemp.createTempSync('perf-pub-store-');
      addTearDown(() => tmp.deleteSync(recursive: true));
      final store = PublicStore(capacity: (1 << 20) + 1024, dir: tmp);

      final oneMb = makeChunk(1 << 20, 3);
      final hash = hexOf(sha256(oneMb));
      final putRes = await store.answerAsync({...PublicFrames.put(room, hash, oneMb), 'id': 1});
      expect(putRes, {'t': 'chunk-ans', 'id': 1, 'a': Answer.ok, 'left': 1024});
      expect(store.used, 1 << 20);
      expect(store.counts.chunks, 1);

      // Duplicate put returns ok without double-charging capacity.
      final dupRes = await store.answerAsync({...PublicFrames.put(room, hash, oneMb), 'id': 2});
      expect(dupRes, {'t': 'chunk-ans', 'id': 2, 'a': Answer.ok, 'left': 1024});
      expect(store.used, 1 << 20);

      // Duplicate put with corrupted payload claiming existing hash is rejected as gone.
      final badDup = List<int>.from(oneMb)..[0] ^= 1;
      final badDupRes = await store.answerAsync({...PublicFrames.put(room, hash, badDup), 'id': 3});
      expect(badDupRes, {'t': 'chunk-ans', 'id': 3, 'a': Answer.gone});

      // Get returns exact bytes.
      final getRes = await store.answerAsync({...PublicFrames.get(room, hash), 'id': 4});
      expect(getRes!['a'], Answer.ok);
      expect(base64Decode(getRes['bytes'] as String), oneMb);

      // Exceeding capacity returns full.
      final overflow = makeChunk(2048, 9);
      final fullRes = await store.answerAsync({...PublicFrames.put(room, hexOf(sha256(overflow)), overflow), 'id': 5});
      expect(fullRes, {'t': 'chunk-ans', 'id': 5, 'a': Answer.full, 'left': 1024});

      // Bad hash within capacity returns gone and leaves no .part file or used bytes.
      final small = makeChunk(512, 11);
      final badHashRes = await store.answerAsync({...PublicFrames.put(room, 'cd' * 32, small), 'id': 6});
      expect(badHashRes, {'t': 'chunk-ans', 'id': 6, 'a': Answer.gone});
      expect(store.used, 1 << 20);
      expect(tmp.listSync(recursive: true).whereType<File>().where((f) => f.path.endsWith('.part')), isEmpty);

      // Delete frees capacity and subsequent get returns gone.
      final delRes = await store.answerAsync({...PublicFrames.del(room, hash), 'id': 7});
      expect(delRes, {'t': 'chunk-ans', 'id': 7, 'a': Answer.ok, 'left': (1 << 20) + 1024});
      expect(await store.answerAsync({...PublicFrames.get(room, hash), 'id': 8}), {'t': 'chunk-ans', 'id': 8, 'a': Answer.gone});
    });

    test('reserves capacity across concurrent puts and rolls back when live becomes false', () async {
      final tmp = Directory.systemTemp.createTempSync('perf-pub-conc-');
      addTearDown(() => tmp.deleteSync(recursive: true));
      final store = PublicStore(capacity: 1000, dir: tmp);

      final a = makeChunk(600, 1), b = makeChunk(600, 2);
      final putA = store.answerAsync({...PublicFrames.put(room, hexOf(sha256(a)), a), 'id': 10});
      // Reservation takes effect synchronously before the worker isolate finishes.
      expect(store.left, 400);
      final putB = store.answerAsync({...PublicFrames.put(room, hexOf(sha256(b)), b), 'id': 11});
      final results = await Future.wait([putA, putB]);
      expect(results[0], {'t': 'chunk-ans', 'id': 10, 'a': Answer.ok, 'left': 400});
      expect(results[1], {'t': 'chunk-ans', 'id': 11, 'a': Answer.full, 'left': 400});
      expect(store.used, 600);
      expect(store.left, 400);

      // If link goes non-live while a put is staged, reservation and .part file are cleaned up.
      var isLive = true;
      final c = makeChunk(300, 3);
      final putC = store.answerAsync({...PublicFrames.put(room, hexOf(sha256(c)), c), 'id': 12}, live: () => isLive);
      expect(store.left, 100);
      isLive = false;
      expect((await putC)!['a'], Answer.full);
      expect(store.used, 600);
      expect(store.left, 400);
      expect(tmp.listSync(recursive: true).whereType<File>().where((f) => f.path.endsWith('.part')), isEmpty);
      await store.drain();
    });
  });

  test('PublicStore.answerAsync: reads past the busy limit, or of one chunk at once, wait and are never answered gone', () async {
    final tmp = Directory.systemTemp.createTempSync('public-store-busy');
    addTearDown(() => tmp.deleteSync(recursive: true));
    final room = 'ab' * 32;
    for (final store in [PublicStore(capacity: 10 << 20, dir: tmp), PublicStore(capacity: 10 << 20)]) {
      final chunks = [for (var i = 0; i < 9; i++) Uint8List(100000 + i)..fillRange(0, 100, i)];
      final names = [for (final c in chunks) hexOf(sha256(c))];
      for (final (i, c) in chunks.indexed) {
        expect((await store.answerAsync({...PublicFrames.put(room, names[i], c), 'id': i}))!['a'], Answer.ok);
      }
      final asked = [for (var i = 0; i < 9; i++) i, 0, 0, 0];
      final got = await Future.wait([for (final i in asked) store.answerAsync({...PublicFrames.get(room, names[i]), 'id': i})]);
      for (final (n, i) in asked.indexed) {
        expect(got[n]!['a'], Answer.ok);
        expect(base64Decode(got[n]!['bytes'] as String), chunks[i]);
      }
      // One whose link went while it waited is let go, not read.
      final busy = [for (var i = 0; i < 4; i++) store.answerAsync({...PublicFrames.get(room, names[i]), 'id': i})];
      final left = store.answerAsync({...PublicFrames.get(room, names[5]), 'id': 5}, live: () => false);
      expect((await left)!['a'], Answer.gone);
      expect([for (final a in await Future.wait(busy)) a!['a']], everyElement(Answer.ok));
      await store.drain();
    }
  });

  group('Pushes & Files async background save + flush() consistency', () {
    test('Pushes coalesces debounced writes via KeptWhole.soon and flush() supersedes in-flight writes', () async {
      final tmp = Directory.systemTemp.createTempSync('perf-pushes-');
      addTearDown(() => tmp.deleteSync(recursive: true));
      final p = Pushes(dataDir: tmp, saveDelay: const Duration(milliseconds: 50));

      p.said('u1', {'apns': 'aa' * 32, 'sandbox': false}, device: 'd1');
      await p.settled();
      expect(Pushes(dataDir: tmp).registered, 1);

      // Rapid updates within saveDelay coalesce into a single debounced background write.
      p.said('u2', {'apns': 'bb' * 32, 'sandbox': true}, device: 'd2');
      p.said('u3', {'apns': 'cc' * 32, 'sandbox': false}, device: 'd3');
      p.said('u4', {'apns': 'dd' * 32, 'sandbox': true}, device: 'd4');
      await Future<void>.delayed(const Duration(milliseconds: 90));
      await p.settled();
      expect(Pushes(dataDir: tmp).registered, 4);

      // Start an async save (after saveDelay), immediately mutate again and call synchronous flush().
      // The older in-flight async save must never overwrite the newer flush().
      await Future<void>.delayed(const Duration(milliseconds: 60));
      p.said('u5', {'apns': 'ee' * 32, 'sandbox': false}, device: 'd5');
      p.said('u6', {'apns': 'ff' * 32, 'sandbox': true}, device: 'd6');
      p.flush(closing: true);
      await p.settled();

      final reloaded = Pushes(dataDir: tmp);
      expect(reloaded.registered, 6);
      expect(p.degraded, isFalse);
    });

    test('Files offloads debounced _saveSoon metadata writes and preserves stop() consistency', () async {
      final tmp = Directory.systemTemp.createTempSync('perf-files-');
      addTearDown(() => tmp.deleteSync(recursive: true));
      final files = Files(dir: tmp, saveDelay: const Duration(milliseconds: 50));
      final relay = Relay(files: files);
      final port = await relay.start(port: 0);
      addTearDown(() async {
        await relay.stop();
        await files.settled();
      });

      final owner = _FilesSigner(1);
      final space = '12' * 16, token = '34' * 32;
      final made = await owner.send(port, 'PUT', '/files/$space', token, body: utf8.encode(jsonEncode({'owner': owner.keyHex})));
      expect(made.status, HttpStatus.created);

      // Append log entries (triggers debounced _saveSoon -> KeptWhole.soon).
      for (var i = 0; i < 3; i++) {
        final r = await owner.send(port, 'POST', '/files/$space/log', token, body: utf8.encode('op-$i'));
        expect(r.status, HttpStatus.ok);
      }
      // Create blob and upload a piece (also triggers _saveSoon).
      final blobRes = await owner.send(port, 'POST', '/files/$space/blobs', token, body: utf8.encode(jsonEncode({'size': 32, 'pre': true})));
      expect(blobRes.status, HttpStatus.created);
      final bid = blobRes.body['id'] as String;
      final part1 = List<int>.filled(16, 0x41);
      final put1 = await owner.send(port, 'PUT', '/files/$space/blobs/$bid?offset=0', token, body: part1, preHash: true);
      expect(put1.status, HttpStatus.ok);

      // Wait for debounced saveDelay + KeptWhole.soon completion.
      await Future<void>.delayed(const Duration(milliseconds: 90));
      await files.settled();
      final metaAfterAsync = jsonDecode(File('${tmp.path}/$space/meta.json').readAsStringSync()) as Map;
      expect(metaAfterAsync['seq'], 3);
      expect(((metaAfterAsync['blobs'] as List).single as Map)['h'], 16);

      // Upload final piece (triggers _saveSoon), then finish immediately (_saveNow) and stop().
      final part2 = List<int>.filled(16, 0x42);
      final put2 = await owner.send(port, 'PUT', '/files/$space/blobs/$bid?offset=16', token, body: part2, preHash: true);
      expect(put2.status, HttpStatus.ok);
      final done = await owner.send(port, 'POST', '/files/$space/blobs/$bid/done', token);
      expect(done.status, HttpStatus.ok);
      await relay.stop();
      await files.settled();

      // Reload from disk and verify newer state survived without being overwritten by any older async write.
      final fresh = Files(dir: tmp);
      await fresh.start();
      addTearDown(fresh.stop);
      expect(fresh.blobReady(space, bid), isTrue);
      expect(fresh.degraded, isFalse);
    });
  });

  group('Hub._packet broadcast & guest-per-link limit', () {
    test('routes peer seq and room broadcasts with cached idBytes and mutation safety on synchronous close', () async {
      final hub = Hub()..start();
      addTearDown(hub.stop);
      final alice = Install(), bob = Install(), carol = Install();
      await alice.signInTo(hub);
      await bob.signInTo(hub);

      // Sign in Carol with a socket that synchronously closes when it receives a frame.
      final carolSock = _ClosingOnWriteSocket();
      hub.attach(carolSock);
      await pumpEventQueue();
      final helloNonce = unhex(carolSock.said.first['hello'] as String);
      final sig = P256.sign(carol.scalar, [...utf8.encode(Hub.greeting), ...helloNonce], someBytes(32));
      carolSock.say(jsonEncode({'id': carol.id, 'key': base64Encode(carol.key), 'sig': base64Encode(sig)}));
      await pumpEventQueue();

      // Peer packet with non-trivial uint32 seq (> 2^24) delivered as Uint8List AND as plain List<int>.
      const seqA = 0x12345678;
      alice.socket.add(Uint8List.fromList([Hub.toPeer, 0x12, 0x34, 0x56, 0x78, ...unhex(bob.id), 7, 8, 9]));
      alice.socket.add(<int>[Hub.toPeer, 0x01, 0x02, 0x03, 0x04, ...unhex(bob.id), 4, 5]);
      await pumpEventQueue();
      expect(alice.answerTo(seqA), {'ack': seqA, 'here': true});
      expect(alice.answerTo(0x01020304), {'ack': 0x01020304, 'here': true});
      expect(bob.frames, [handed(alice.id, [7, 8, 9]), handed(alice.id, [4, 5])]);
      bob.frames.clear();

      // Room broadcast: Carol closes synchronously on first frame; Bob must still receive the broadcast!
      final room = 'fe' * 16, token = 'dc' * 32;
      alice.say({'join': room, 'token': token});
      carolSock.say(jsonEncode({'join': room, 'token': token}));
      bob.say({'join': room, 'token': token});
      await pumpEventQueue();

      carolSock.closeOnFrame = true;
      alice.socket.add(Uint8List.fromList([Hub.toRoom, ...unhex(room), 42, 43]));
      await pumpEventQueue();
      expect(carolSock.frames.single, [Hub.toRoom, ...unhex(room), ...unhex(alice.id), 42, 43]);
      expect(bob.frames.single, [Hub.toRoom, ...unhex(room), ...unhex(alice.id), 42, 43]);
      expect(carolSock.isOpen, isFalse);

      // Reaction broadcast after Carol left: Bob still receives it and cached device list updated cleanly.
      bob.frames.clear();
      alice.socket.add(Uint8List.fromList([Hub.toRoomReaction, ...unhex(room), 55]));
      await pumpEventQueue();
      expect(bob.frames.single, [Hub.toRoomReaction, ...unhex(room), ...unhex(alice.id), 55]);
    });

    test('enforces guestsALink per link in O(1) and cleans up on link close', () {
      final net = FakeNet();
      final fed = Federation(
        config: FedConfig.fromEnvironment(const {}),
        now: net.now,
        random: Random(5),
      );
      final hub = Hub(federation: fed, now: net.now, random: Random(6))..start();
      addTearDown(hub.stop);

      final id1 = '11' * 16;
      final id2 = '22' * 16;
      final sw = Stopwatch()..start();
      for (var u = 1; u <= Hub.guestsALink + 5; u++) {
        fed.onGuest(1, u, id1, '', '{}');
      }
      sw.stop();

      expect(hub.guestsOf(id1), Hub.guestsALink);
      // Separate link has its own independent guest quota.
      fed.onGuest(2, 1, id2, '', '{}');
      expect(hub.guestsOf(id2), 1);

      // Closing link 1 frees all guests on link 1 while preserving link 2.
      fed.onGuestsGone(1);
      expect(hub.guestsOf(id1), 0);
      expect(hub.guestsOf(id2), 1);

      // Link 1 accepts guests again after cleanup.
      fed.onGuest(1, 1, id1, '', '{}');
      expect(hub.guestsOf(id1), 1);
      expect(sw.elapsedMilliseconds, lessThan(2000), reason: 'O(1) guest-per-link accounting should easily insert 20k guests well under 2s');
    });
  });

  group('Peek slow-drip deadline', () {
    test('aborts slow-drip response cleanly within deadline and force-closes upstream connection', () async {
      final serverDisconnected = Completer<void>();
      final site = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => site.close(force: true));

      final dripTimers = <Timer>[];
      addTearDown(() {
        for (final t in dripTimers) {
          t.cancel();
        }
      });

      site.listen((r) async {
        switch (r.uri.path) {
          case '/drip':
            r.response.headers.contentType = ContentType.html;
            r.response.bufferOutput = false;
            r.response.write('<html>');
            await r.response.flush();
            // Drip 1 byte every 40ms forever — never hits an 8s idle timeout, only the overall deadline.
            late Timer t;
            t = Timer.periodic(const Duration(milliseconds: 40), (_) {
              try {
                r.response.add(const [0x20]);
              } catch (_) {
                t.cancel();
              }
            });
            dripTimers.add(t);
            r.response.done.whenComplete(() {
              t.cancel();
              if (!serverDisconnected.isCompleted) serverDisconnected.complete();
            }).ignore();
          case '/slow-redirect':
            r.response.statusCode = 302;
            r.response.headers.set('location', '/ok');
            r.response.bufferOutput = false;
            r.response.write('redirecting...');
            await r.response.flush();
            // Intentionally never close the redirect body to verify Peek doesn't hang draining it.
          case '/slow-binary':
            r.response.statusCode = 200;
            r.response.headers.contentType = ContentType.binary;
            r.response.bufferOutput = false;
            r.response.add(const [1, 2, 3, 4]);
            await r.response.flush();
            // Intentionally never close the unsupported media body.
          case '/ok':
            r.response.headers.contentType = ContentType.html;
            r.response.write('<html><title>OK</title></html>');
            await r.response.close();
        }
      });

      final base = Uri.parse('http://127.0.0.1:${site.port}');
      final peek = _SlowPeek(base, timeout: const Duration(milliseconds: 250));
      final relay = Relay(peek: peek);
      final port = await relay.start(port: 0);
      addTearDown(relay.stop);

      Future<({int status, String body})> ask(String path) async {
        final c = HttpClient();
        try {
          final req = await c.getUrl(Uri.parse('http://127.0.0.1:$port/peek').replace(queryParameters: {'u': 'http://site.example$path'}));
          final res = await req.close();
          return (status: res.statusCode, body: await utf8.decodeStream(res));
        } finally {
          c.close(force: true);
        }
      }

      final sw = Stopwatch()..start();
      final drip = await ask('/drip');
      sw.stop();
      expect(drip.status, HttpStatus.gatewayTimeout);
      expect(sw.elapsedMilliseconds, lessThan(1500));
      // Upstream socket must be torn down promptly by client.close(force: true).
      await serverDisconnected.future.timeout(const Duration(seconds: 2));

      // Redirect with stalled body does not hang draining and follows through to /ok.
      final redirected = await ask('/slow-redirect');
      expect(redirected.status, HttpStatus.ok);
      expect(redirected.body, contains('<title>OK</title>'));

      // Unsupported media type with stalled body returns 415 immediately without hanging.
      final unsupported = await ask('/slow-binary');
      expect(unsupported.status, HttpStatus.unsupportedMediaType);
    });
  });
}
