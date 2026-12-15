import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:ghost_relay/home_record.dart';
import 'package:ghost_relay/hub.dart';
import 'package:ghost_relay/kept_log.dart';
import 'package:ghost_relay/p256.dart';
import 'package:ghost_relay/relay.dart';
import 'package:test/test.dart';

import 'fed_support.dart';

/// The relay's growing files kept as logs (lib/kept_log.dart; found in the second review, 2026-11-23): `hub-v2.json`
/// was rewritten whole on the event loop within two seconds of any change (7 MB at 200,000 keys: 47 ms), and
/// `homes.json` could reach 22 MB. Now a change is a line appended, and the whole is written again only in an isolate.
void main() {
  late Directory dir;
  setUp(() => dir = Directory.systemTemp.createTempSync('ghost-kept-log-'));
  tearDown(() => dir.deleteSync(recursive: true));

  test('a change is a line appended: what was written is never written again for it', () async {
    final file = File('${dir.path}/kept.json');
    final log = KeptLog(file);
    log.load();
    for (var i = 0; i < 50000; i++) {
      log.set('k$i', i);
    }
    await log.flush(standing: 50000);
    final before = file.readAsBytesSync();
    log.set('k7', 'again');
    log.remove('k8');
    await log.flush(standing: 49999);
    final after = file.readAsBytesSync();
    expect(after.sublist(0, before.length), before, reason: 'the 50,000 lines as they were');
    expect(utf8.decode(after.sublist(before.length)), '${jsonEncode({'s': 'k7', 'x': 'again'})}\n${jsonEncode({'d': 'k8'})}\n');
    final back = KeptLog(file).load();
    expect([back.length, back.keys.last, back['k7'], back.containsKey('k8')], [49999, 'k7', 'again', false], reason: 'the last line for a key stands, in the order last set');
  });

  test('past so many lines more than stand, it is written again whole in an isolate, and what changes meanwhile is kept', () async {
    final file = File('${dir.path}/kept.json');
    final log = KeptLog(file, compactPast: 100);
    log.load();
    for (var round = 0; round < 3; round++) {
      for (var i = 0; i < 60; i++) {
        log.set('k$i', round);
      }
      final going = log.flush(standing: 60);
      // Said while the file may be being written again: written after it.
      log.set('late$round', round);
      await going;
    }
    await log.flush(standing: 63);
    final lines = file.readAsLinesSync();
    expect(lines.length, lessThan(100), reason: '183 changes, written again as what stands');
    final back = KeptLog(file).load();
    expect([back.length, back['k0'], back['late0'], back['late2']], [63, 2, 0, 2]);
  });

  test('a file of the kind written before is read, and written as a log from the next change', () async {
    final file = File('${dir.path}/hub-v2.json')..writeAsStringSync(jsonEncode({'v': 1, 'ids': ['a' * 32, 'b' * 32]}));
    final log = KeptLog(file);
    final read = log.load(whole: (all) => [for (final id in all['ids'] as List) MapEntry(id as String, 1)]);
    expect(read.keys, ['a' * 32, 'b' * 32]);
    expect(log.dirty, isTrue);
    await log.flush(standing: 2, all: () => read);
    expect(file.readAsLinesSync(), [jsonEncode({'s': 'a' * 32, 'x': 1}), jsonEncode({'s': 'b' * 32, 'x': 1})]);
  });

  test('the hub\'s kept keys and the relay\'s own records go through it, and come back after a restart', () async {
    final upgraded = someBytes(32);
    final hub = Hub(names: ['gogho.st'], dataDir: dir)..start();
    final (mine, theirs) = MemSocket.pair();
    final heard = <String>[];
    mine.incoming.listen((d) => heard.add(d as String));
    hub.attach(theirs);
    await pumpEventQueue();
    final nonce = unhex((jsonDecode(heard.first) as Map)['hello'] as String);
    final key = P256.publicOf(upgraded);
    mine.add(jsonEncode({'id': Hub.nameOf(key), 'key': base64Encode(key), 'sig': base64Encode(P256.sign(upgraded, Hub.signedV2('gogho.st', nonce), someBytes(32))), 'v': 2, 'host': 'gogho.st'}));
    await pumpEventQueue();
    hub.stop();
    final again = Hub(names: ['gogho.st'], dataDir: dir)..start();
    expect(again.signsV2(Hub.nameOf(key)), isTrue);
    again.stop();
    // The records.
    final net = FakeNet();
    final alice = Install();
    final file = File('${dir.path}/homes.json');
    final book = HomeBook(file: file, now: net.now)..load();
    book.keep(HomeRecord.read(alice.record(['wss://a.test/hub']), now: net.now()).rec!, byOwner: true);
    await book.save();
    final back = HomeBook(file: file, now: net.now)..load();
    expect([back.own, back.isOwn(alice.id), back.ownSince(alice.id)], [1, true, net.now()]);
  });

  group('failure-aware, order-safe and retryable persistence (audit #4)', () {
    test('failed write keeps dirty and degraded state and recovers without losing prior update', () async {
      final blocked = File('${dir.path}/blocked')..createSync();
      final out = File('${blocked.path}/data.json');
      final log = KeptLog(out);
      log.set('a', 1);
      expect(await log.flush(standing: 1), isFalse);
      expect(log.dirty, isTrue);
      expect(log.degraded, isTrue);
      expect(log.consecutiveFailures, 1);
      expect(log.lastError, isNotNull);

      blocked.deleteSync();
      log.set('b', 2);
      expect(await log.flush(standing: 2), isTrue);
      expect(log.dirty, isFalse);
      expect(log.degraded, isFalse);
      expect(log.consecutiveFailures, 0);
      expect(log.lastError, isNull);

      final reloaded = KeptLog(out).load();
      expect(reloaded, {'a': 1, 'b': 2});
      expect(reloaded.keys.toList(), ['a', 'b']);
    });

    test('newer update for same key during a failed in-flight write prevails after recovery and restart', () async {
      final out = File('${dir.path}/inflight.json');
      final gate = Completer<void>();
      var failFirst = true;
      final log = KeptLog(
        out,
        appendWriter: (file, text) async {
          if (failFirst) {
            failFirst = false;
            await gate.future;
            throw FileSystemException('simulated disk failure', file.path);
          }
          await file.writeAsString(text, mode: FileMode.append, flush: true);
        },
      );

      log.set('k', 'v1');
      log.set('keep', 'old');
      final firstFlush = log.flush(standing: 2);
      // Newer mutations arrive while the first write is still in flight.
      log.set('k', 'v2');
      log.set('later', 'v3');
      gate.complete();

      expect(await firstFlush, isFalse);
      expect(log.dirty, isTrue);
      expect(log.degraded, isTrue);

      // Recovery writes all pending keys with newer 'k'='v2' winning and preserving order.
      expect(await log.flush(standing: 3), isTrue);
      expect(log.dirty, isFalse);
      expect(log.degraded, isFalse);

      final reloaded = KeptLog(out).load();
      expect(reloaded, {'keep': 'old', 'k': 'v2', 'later': 'v3'});
      expect(reloaded.keys.toList(), ['keep', 'k', 'later']);
    });

    test('partial write without snapshot reconciles truncated tail before retrying', () async {
      final out = File('${dir.path}/partial-reconcile.json');
      var injectPartial = true;
      final log = KeptLog(
        out,
        appendWriter: (file, text) async {
          if (injectPartial) {
            injectPartial = false;
            // Write first line plus a truncated second line without trailing newline, then fail.
            await file.writeAsString(text.substring(0, text.length ~/ 2 + 5), mode: FileMode.append, flush: true);
            throw FileSystemException('ENOSPC', file.path);
          }
          await file.writeAsString(text, mode: FileMode.append, flush: true);
        },
      );

      log.set('a', 1);
      log.set('b', 2);
      expect(await log.flush(standing: 2), isFalse);
      expect(log.dirty, isTrue);
      expect(log.degraded, isTrue);
      // Confirm disk really has a partial line without newline.
      expect(out.readAsStringSync().endsWith('\n'), isFalse);

      log.set('b', 22);
      log.set('c', 3);
      expect(await log.flush(standing: 3), isTrue);
      expect(log.dirty, isFalse);
      expect(log.degraded, isFalse);

      final lines = out.readAsLinesSync();
      for (final line in lines) {
        expect(() => jsonDecode(line), returnsNormally, reason: 'no glued/corrupt line: $line');
      }
      final reloaded = KeptLog(out).load();
      expect(reloaded, {'a': 1, 'b': 22, 'c': 3});
    });

    test('partial write with snapshot callback rewrites canonical snapshot on recovery', () async {
      final out = File('${dir.path}/partial-snap.json');
      final state = <String, Object?>{'a': 1};
      var failOnce = true;
      final log = KeptLog(
        out,
        appendWriter: (file, text) async {
          if (failOnce) {
            failOnce = false;
            await file.writeAsString('{"s":"a","x":', mode: FileMode.append, flush: true);
            throw FileSystemException('ENOSPC', file.path);
          }
          await file.writeAsString(text, mode: FileMode.append, flush: true);
        },
      );

      log.set('a', 1);
      expect(await log.flush(standing: state.length, all: () => Map.of(state)), isFalse);
      expect(log.degraded, isTrue);

      state['a'] = 2;
      state['b'] = 3;
      log.set('a', 2);
      log.set('b', 3);
      expect(await log.flush(standing: state.length, all: () => Map.of(state)), isTrue);
      expect(log.degraded, isFalse);
      expect(out.readAsLinesSync(), [
        jsonEncode({'s': 'a', 'x': 2}),
        jsonEncode({'s': 'b', 'x': 3}),
      ]);
      expect(KeptLog(out).load(), {'a': 2, 'b': 3});
    });

    test('crash leaving a partial tail on disk is reconciled before next append after reload', () async {
      final out = File('${dir.path}/crash-tail.json')..writeAsStringSync('${jsonEncode({'s': 'a', 'x': 1})}\n{"s":"broken",');
      final log = KeptLog(out);
      expect(log.load(), {'a': 1});
      log.set('b', 2);
      expect(await log.flush(standing: 2), isTrue);
      expect(KeptLog(out).load(), {'a': 1, 'b': 2});
    });

    test('bounds pending memory and retry frequency with exponential backoff', () async {
      var clock = DateTime.utc(2026, 12, 14, 12, 0, 0);
      final blocked = File('${dir.path}/blocked-cap')..createSync();
      final out = File('${blocked.path}/capped.json');
      final state = <String, Object?>{};
      final log = KeptLog(
        out,
        maxPending: 5,
        retryBase: const Duration(seconds: 1),
        retryMax: const Duration(seconds: 8),
        now: () => clock,
      );

      for (var i = 0; i < 12; i++) {
        state['k$i'] = i;
        log.set('k$i', i);
      }
      expect(log.pendingCount, lessThanOrEqualTo(5), reason: 'pending buffer is bounded');

      // Failure 1 -> backoff 1s
      expect(await log.flush(standing: state.length, all: () => Map.of(state), respectBackoff: true), isFalse);
      expect(log.consecutiveFailures, 1);
      expect(log.nextRetryAt, clock.add(const Duration(seconds: 1)));

      // Before backoff elapses, respectBackoff defers without incrementing failure count.
      clock = clock.add(const Duration(milliseconds: 500));
      expect(await log.flush(standing: state.length, all: () => Map.of(state), respectBackoff: true), isFalse);
      expect(log.consecutiveFailures, 1);

      // After 1s -> Failure 2 -> backoff 2s
      clock = clock.add(const Duration(milliseconds: 500));
      expect(await log.flush(standing: state.length, all: () => Map.of(state), respectBackoff: true), isFalse);
      expect(log.consecutiveFailures, 2);
      expect(log.nextRetryAt, clock.add(const Duration(seconds: 2)));

      // Unblock and recover after backoff elapses -> canonical snapshot preserves all 12 keys.
      blocked.deleteSync();
      clock = clock.add(const Duration(seconds: 2));
      expect(await log.flush(standing: state.length, all: () => Map.of(state), respectBackoff: true), isTrue);
      expect(log.degraded, isFalse);
      expect(KeptLog(out).load(), state);
    });

    test('close waits for in-flight writes and flushes queued mutations ignoring backoff', () async {
      final out = File('${dir.path}/shutdown.json');
      final gate = Completer<void>();
      var delayed = true;
      final log = KeptLog(
        out,
        appendWriter: (file, text) async {
          if (delayed) {
            delayed = false;
            await gate.future;
          }
          await file.writeAsString(text, mode: FileMode.append, flush: true);
        },
      );

      log.set('first', 1);
      final inFlight = log.flush(standing: 1);
      log.set('second', 2);
      final closing = log.close(standing: 2);
      gate.complete();

      expect(await inFlight, isTrue);
      expect(await closing, isTrue);
      expect(KeptLog(out).load(), {'first': 1, 'second': 2});
    });

    test('HomeBook keeps dirty and degraded on write failure and recovers with newer record winning', () async {
      final net = FakeNet();
      final alice = Install();
      final bob = Install();
      final blocked = File('${dir.path}/homes-blocked')..createSync();
      final homesFile = File('${blocked.path}/homes.json');
      final book = HomeBook(file: homesFile, now: net.now)..load();

      final aliceV1 = HomeRecord.read(alice.record(['wss://a.test/hub'], n: 1), now: net.now()).rec!;
      book.keep(aliceV1, byOwner: true);
      expect(await book.save(), isFalse);
      expect(book.dirty, isTrue);
      expect(book.degraded, isTrue);

      blocked.deleteSync();
      final aliceV2 = HomeRecord.read(alice.record(['wss://a2.test/hub'], n: 2), now: net.now()).rec!;
      final bobV1 = HomeRecord.read(bob.record(['wss://b.test/hub'], n: 1), now: net.now()).rec!;
      book.keep(aliceV2, byOwner: true);
      book.keep(bobV1, byOwner: true);

      expect(await book.save(), isTrue);
      expect(book.dirty, isFalse);
      expect(book.degraded, isFalse);

      final reloaded = HomeBook(file: homesFile, now: net.now)..load();
      expect(reloaded.own, 2);
      expect(reloaded.of(alice.id)?.n, 2);
      expect(reloaded.of(alice.id)?.h, ['wss://a2.test/hub']);
      expect(reloaded.of(bob.id)?.n, 1);
    });

    test('Hub v2 persistence detects failure via persistenceDegraded and recovers via stopAsync', () async {
      final blocked = File('${dir.path}/hub-blocked')..createSync();
      final hub = Hub(names: ['gogho.st'], dataDir: Directory(blocked.path))..start();
      final upgraded = someBytes(32);
      final (mine, theirs) = MemSocket.pair();
      final heard = <String>[];
      mine.incoming.listen((d) => heard.add(d as String));
      hub.attach(theirs);
      await pumpEventQueue();
      final nonce = unhex((jsonDecode(heard.first) as Map)['hello'] as String);
      final key = P256.publicOf(upgraded);
      mine.add(jsonEncode({
        'id': Hub.nameOf(key),
        'key': base64Encode(key),
        'sig': base64Encode(P256.sign(upgraded, Hub.signedV2('gogho.st', nonce), someBytes(32))),
        'v': 2,
        'host': 'gogho.st',
      }));
      await pumpEventQueue();

      expect(await hub.flushPersistence(), isFalse);
      expect(hub.persistenceDegraded, isTrue);
      expect(hub.v2Degraded, isTrue);

      blocked.deleteSync();
      await hub.stopAsync();
      expect(hub.persistenceDegraded, isFalse);

      final again = Hub(names: ['gogho.st'], dataDir: Directory(blocked.path))..start();
      expect(again.signsV2(Hub.nameOf(key)), isTrue);
      await again.stopAsync();
    });

    test('legacy rewrite without snapshot callback stops without looping, preserves file, and recovers once all is provided', () async {
      final legacyText = jsonEncode({'v': 1, 'ids': ['a' * 32, 'b' * 32]});
      final out = File('${dir.path}/legacy-no-all.json')..writeAsStringSync(legacyText);
      var clock = DateTime.utc(2026, 12, 14, 12, 0, 0);
      final log = KeptLog(out, now: () => clock);
      final read = log.load(whole: (all) => [for (final id in all['ids'] as List) MapEntry(id as String, 1)]);
      expect(log.dirty, isTrue);
      expect(log.needsSnapshot, isTrue);
      expect(log.pendingCount, 0);

      // Flush / close / flushNow without `all` must stop promptly, return false, and keep the legacy file intact.
      expect(await log.flush(standing: read.length).timeout(const Duration(seconds: 2)), isFalse);
      expect(log.dirty, isTrue);
      expect(log.needsSnapshot, isTrue);
      expect(log.degraded, isTrue);
      expect(log.lastError, isNotNull);
      expect(out.readAsStringSync(), legacyText);

      expect(await log.close(standing: read.length).timeout(const Duration(seconds: 2)), isFalse);
      expect(log.flushNow(standing: read.length), isFalse);
      expect(out.readAsStringSync(), legacyText);

      // Even with a new queued mutation, do not append onto the legacy whole-object file or report success.
      final added = 'c' * 32;
      log.set(added, 1);
      read[added] = 1;
      expect(await log.flush(standing: read.length).timeout(const Duration(seconds: 2)), isFalse);
      expect(log.flushNow(standing: read.length), isFalse);
      expect(out.readAsStringSync(), legacyText);
      expect(log.pendingCount, 1);

      // Providing `all` recovers immediately even with respectBackoff: true.
      expect(await log.flush(standing: read.length, all: () => Map.of(read), respectBackoff: true), isTrue);
      expect(log.dirty, isFalse);
      expect(log.needsSnapshot, isFalse);
      expect(log.degraded, isFalse);
      expect(KeptLog(out).load(), read);
    });

    test('pending overflow without snapshot callback keeps queue bounded, never reports success, and recovers on close with all', () async {
      final out = File('${dir.path}/overflow-no-all.json');
      final state = <String, Object?>{};
      final log = KeptLog(out, maxPending: 4);

      for (var i = 0; i < 10; i++) {
        state['k$i'] = i;
        log.set('k$i', i);
      }
      expect(log.pendingCount, 4);
      expect(log.needsSnapshot, isTrue);

      expect(await log.flush(standing: state.length).timeout(const Duration(seconds: 2)), isFalse);
      expect(log.dirty, isTrue);
      expect(log.needsSnapshot, isTrue);
      expect(log.degraded, isTrue);
      expect(log.pendingCount, 4);
      expect(out.existsSync(), isFalse);

      expect(log.flushNow(standing: state.length), isFalse);
      expect(await log.close(standing: state.length).timeout(const Duration(seconds: 2)), isFalse);
      expect(out.existsSync(), isFalse);

      // Additional mutations stay bounded while still awaiting a snapshot.
      for (var i = 10; i < 14; i++) {
        state['k$i'] = i;
        log.set('k$i', i);
      }
      expect(log.pendingCount, 4);

      expect(await log.close(standing: state.length, all: () => Map.of(state)), isTrue);
      expect(log.dirty, isFalse);
      expect(log.needsSnapshot, isFalse);
      expect(log.degraded, isFalse);
      expect(KeptLog(out).load(), state);
    });

    test('overflow arriving during an in-flight whole rewrite keeps rewrite armed so no mutations are lost on restart', () async {
      final out = File('${dir.path}/whole-overflow.json');
      final started = Completer<void>();
      final gate = Completer<void>();
      var wholeWrites = 0;
      final state = <String, Object?>{};
      final log = KeptLog(
        out,
        maxPending: 3,
        wholeWriter: (path, tmpPath, payload) async {
          wholeWrites++;
          File(path).parent.createSync(recursive: true);
          ownerOnly(File(tmpPath)).writeAsStringSync(payload, flush: true);
          if (wholeWrites == 1) {
            started.complete();
            await gate.future;
          }
        },
      );

      // First overflow triggers `_writeWholeStep`.
      for (var i = 0; i < 5; i++) {
        state['k$i'] = i;
        log.set('k$i', i);
      }
      final flushing = log.flush(standing: state.length, all: () => Map.of(state));
      await started.future;

      // While the first rewrite is in flight, more than `maxPending` new mutations arrive.
      for (var i = 0; i < 6; i++) {
        state['m$i'] = i + 100;
        log.set('m$i', i + 100);
      }
      expect(log.pendingCount, lessThanOrEqualTo(3 + 3)); // 3 pending + 3 in-flight from initial batch

      gate.complete();
      expect(await flushing, isTrue);
      expect(wholeWrites, 2, reason: 'overflow during first rewrite must trigger a follow-up canonical rewrite');
      expect(log.dirty, isFalse);
      expect(log.needsSnapshot, isFalse);
      expect(KeptLog(out).load(), state);
    });

    test('flushNow during an in-flight async append guarantees latest values after stale append lands late (no all)', () async {
      final out = File('${dir.path}/flushnow-race-append.json');
      final started = Completer<void>();
      final gate = Completer<void>();
      var delayFirst = true;
      final log = KeptLog(
        out,
        appendWriter: (file, text) async {
          if (delayFirst) {
            delayFirst = false;
            started.complete();
            await gate.future;
          }
          await file.writeAsString(text, mode: FileMode.append, flush: true);
        },
      );

      log.set('k', 'v1');
      log.set('del', 'alive');
      final pendingFlush = log.flush(standing: 2);
      await started.future;

      // Newer update and deletion flushed synchronously while old append is still in flight.
      log.set('k', 'v2');
      log.remove('del');
      log.set('extra', 'v3');
      expect(log.flushNow(standing: 2), isTrue);

      // close() waits for the stale in-flight append and its post-append repair.
      final closing = log.close(standing: 2);
      gate.complete();

      expect(await pendingFlush, isTrue);
      expect(await closing, isTrue);
      expect(log.dirty, isFalse);
      expect(log.degraded, isFalse);

      final reloaded = KeptLog(out).load();
      expect(reloaded, {'k': 'v2', 'extra': 'v3'});
      expect(reloaded.containsKey('del'), isFalse);
    });

    test('flushNow with snapshot during an in-flight async append survives late stale append and late partial failure', () async {
      // Subcase 1: stale append completes normally after flushNow wrote canonical snapshot.
      final out1 = File('${dir.path}/flushnow-race-snap.json');
      final started1 = Completer<void>();
      final gate1 = Completer<void>();
      var delay1 = true;
      final state1 = <String, Object?>{'k': 'v1', 'gone': 'yes'};
      final log1 = KeptLog(
        out1,
        appendWriter: (file, text) async {
          if (delay1) {
            delay1 = false;
            started1.complete();
            await gate1.future;
          }
          await file.writeAsString(text, mode: FileMode.append, flush: true);
        },
      );

      log1.set('k', 'v1');
      log1.set('gone', 'yes');
      final flush1 = log1.flush(standing: state1.length);
      await started1.future;

      state1['k'] = 'v2';
      state1.remove('gone');
      state1['added'] = 'v3';
      log1.set('k', 'v2');
      log1.remove('gone');
      log1.set('added', 'v3');
      expect(log1.flushNow(standing: state1.length, all: () => Map.of(state1)), isTrue);

      gate1.complete();
      expect(await flush1, isTrue);
      expect(KeptLog(out1).load(), {'k': 'v2', 'added': 'v3'});

      // Subcase 2: stale append writes a truncated partial line and throws after flushNow succeeded.
      final out2 = File('${dir.path}/flushnow-race-partial.json');
      final started2 = Completer<void>();
      final gate2 = Completer<void>();
      final state2 = <String, Object?>{'k': 'v1'};
      final log2 = KeptLog(
        out2,
        appendWriter: (file, text) async {
          started2.complete();
          await gate2.future;
          await file.writeAsString('{"s":"k","x":', mode: FileMode.append, flush: true);
          throw FileSystemException('late partial failure', file.path);
        },
      );

      log2.set('k', 'v1');
      final flush2 = log2.flush(standing: state2.length);
      await started2.future;

      state2['k'] = 'v2';
      log2.set('k', 'v2');
      expect(log2.flushNow(standing: state2.length, all: () => Map.of(state2)), isTrue);

      gate2.complete();
      expect(await flush2, isTrue);
      for (final line in out2.readAsLinesSync()) {
        expect(() => jsonDecode(line), returnsNormally, reason: 'repaired log has no partial line: $line');
      }
      expect(KeptLog(out2).load(), {'k': 'v2'});
    });

    test('Relay.stop awaits hub.stopAsync so degraded v2 persistence recovers cleanly on shutdown', () async {
      final blocked = File('${dir.path}/relay-stop-blocked')..createSync();
      final hub = Hub(names: ['gogho.st'], dataDir: Directory(blocked.path));
      final relay = Relay(hub: hub);
      await relay.start(host: InternetAddress.loopbackIPv4.address, port: 0);

      final upgraded = someBytes(32);
      final (mine, theirs) = MemSocket.pair();
      final heard = <String>[];
      mine.incoming.listen((d) => heard.add(d as String));
      hub.attach(theirs);
      await pumpEventQueue();
      final nonce = unhex((jsonDecode(heard.first) as Map)['hello'] as String);
      final key = P256.publicOf(upgraded);
      mine.add(jsonEncode({
        'id': Hub.nameOf(key),
        'key': base64Encode(key),
        'sig': base64Encode(P256.sign(upgraded, Hub.signedV2('gogho.st', nonce), someBytes(32))),
        'v': 2,
        'host': 'gogho.st',
      }));
      await pumpEventQueue();

      expect(await hub.flushPersistence(), isFalse);
      expect(hub.persistenceDegraded, isTrue);

      blocked.deleteSync();
      await relay.stop();
      expect(hub.persistenceDegraded, isFalse);

      final again = Hub(names: ['gogho.st'], dataDir: Directory(blocked.path))..start();
      expect(again.signsV2(Hub.nameOf(key)), isTrue);
      await again.stopAsync();
    });
  });
}
