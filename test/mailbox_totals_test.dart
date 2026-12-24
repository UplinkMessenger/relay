// The relay keeps running totals of what each mailbox holds. Here they are compared with counting it all again,
// over random bursts, refusals and expiry.
import 'dart:math';
import 'dart:typed_data';

import 'package:ghost_relay/hub.dart';
import 'package:test/test.dart';

void main() {
  test('mailbox admission matches a scan across bursts, refusal and expiry', () {
    final random = Random(17);
    var now = DateTime.utc(2026);
    final hub = Hub(now: () => now)..start();
    addTearDown(hub.stop);
    final to = 'cd' * 16;
    final senders = ['ab' * 16, '12' * 16, '34' * 16];
    final queued = <(String, int, DateTime)>[];
    var refused = 0;
    for (var round = 0; round < 7; round++) {
      now = now.add(const Duration(days: 11));
      hub.sweep();
      queued.removeWhere((m) => !m.$3.isAfter(now.subtract(Hub.holdFor)));
      expect(hub.heldFor(to), queued.length);
      for (var i = 0; i < 180; i++) {
        final sender = random.nextInt(10) == 0 ? senders[1 + random.nextInt(2)] : senders.first;
        final packet = Uint8List(12000 + random.nextInt(22000));
        final length = packet.length + 17;
        final size = queued.fold<int>(0, (n, m) => n + m.$2);
        final share = queued.where((m) => m.$1 == sender);
        final bytes = share.fold<int>(0, (n, m) => n + m.$2);
        final fits = size + length <= Hub.mailboxBytes &&
            bytes + length <= Hub.mailboxBytes * Hub.boxShareOf4 ~/ 4 &&
            queued.length < Hub.mailboxFrames &&
            share.length < Hub.mailboxFrames * Hub.boxShareOf4 ~/ 4;
        expect(hub.deliver(to, sender, packet), fits ? false : null);
        if (fits) {
          queued.add((sender, length, now));
        } else {
          refused++;
        }
      }
      expect(hub.heldFor(to), queued.length);
    }
    expect(refused, greaterThan(0));
    now = now.add(Hub.holdFor);
    hub.sweep();
    expect(hub.heldFor(to), 0);
    expect(hub.deliver(to, senders.first, [1]), isFalse);
  });
}
