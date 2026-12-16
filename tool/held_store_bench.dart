import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:ghost_relay/hub.dart';

/// What keeping held packets on disk costs (hub.dart keepHeld, held_store.dart):
///
///     dart run tool/held_store_bench.dart
///
/// Time the entire admission and flush path, then restore a real hub.
/// The sample fits in both memory and disk budgets.
void main() {
  const size = 1024, people = 32, each = 512;
  final rnd = Random(1);
  String id() => [for (var i = 0; i < 16; i++) rnd.nextInt(256).toRadixString(16).padLeft(2, '0')].join();
  final to = [for (var i = 0; i < people; i++) id()], from = id();
  final packet = Uint8List.fromList(List.generate(size, (i) => rnd.nextInt(256)));
  final n = people * each;

  int hold(Hub hub) {
    final sw = Stopwatch()..start();
    var accepted = 0;
    for (var r = 0; r < each; r++) {
      for (final t in to) {
        if (hub.deliver(t, from, packet) == false) accepted++;
      }
    }
    hub.heldStore?.flushNow();
    sw.stop();
    stdout.writeln('accepted $accepted, refused ${n - accepted}, ${sw.elapsedMilliseconds} ms including flush');
    if (accepted != n || hub.heldCount != accepted) throw StateError('Sample exceeds budget');
    return accepted;
  }

  final dir = Directory.systemTemp.createTempSync('held-bench-');
  Hub open() => Hub(dataDir: dir, keepHeld: true)..start();
  try {
    final off = Hub()..start();
    stdout.write('memory ');
    hold(off);
    off.stop();
    final on = open();
    stdout.write('disk ');
    final accepted = hold(on);
    on.stop();
    final sw = Stopwatch()..start();
    final back = open();
    sw.stop();
    stdout.writeln('restored ${back.heldCount} in ${sw.elapsedMilliseconds} ms');
    back.stop();
    if (back.heldCount != accepted) throw StateError('Restart lost mail');
  } finally {
    dir.deleteSync(recursive: true);
  }
}
