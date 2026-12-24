// Dates of claimed usernames and phone numbers mean the same day wherever the relay runs, clock changes included.
// The workflows run it again with the clock set to Rome, which is where it would show.
import 'dart:io';

import 'package:ghost_relay/handles.dart';
import 'package:ghost_relay/stardust_locks.dart';
import 'package:ghost_relay/texts.dart';
import 'package:test/test.dart';

class _StubTexts implements TextCodes {
  @override
  Future<Texted> send(String number) async => Texted.sent;

  @override
  Future<bool?> check(String number, String code) async => code == '123456';
}

/// Audit #7: date-only registration / verification timestamps must be parsed uniformly in UTC regardless of host
/// timezone or DST transitions.
void main() {
  late Directory dir;
  setUp(() => dir = Directory.systemTemp.createTempSync('handles-utc-date-'));
  tearDown(() => dir.deleteSync(recursive: true));

  test('Handles.parseUtcDay interprets date-only and ISO timestamps consistently in UTC', () {
    final d = Handles.parseUtcDay('2026-12-08');
    expect(d, DateTime.utc(2026, 12, 8));
    expect(d!.isUtc, isTrue);

    expect(Handles.parseUtcDay(' 2026-03-29 '), DateTime.utc(2026, 3, 29));
    expect(Handles.parseUtcDay('2026-10-25T00:00:00Z'), DateTime.utc(2026, 10, 25));
    expect(Handles.parseUtcDay('2026-12-08T01:30:00+02:00'), DateTime.utc(2026, 12, 7, 23, 30));
    expect(Handles.parseUtcDay('2026-12-08T01:30:00'), DateTime.utc(2026, 12, 8, 1, 30));
    expect(Handles.parseUtcDay(null), isNull);
    expect(Handles.parseUtcDay(''), isNull);
    expect(Handles.parseUtcDay('not-a-date'), isNull);
  });

  test('sinceOf, nameHeldSince, claimedOn, phoneSinceOf and locked response agree in UTC across DST boundaries', () async {
    // Test across both spring-forward (2026-03-29 in Europe/Rome) and fall-back (2026-10-25 in Europe/Rome) windows.
    for (final claimedAt in [
      DateTime.utc(2026, 3, 15, 0, 30),
      DateTime.utc(2026, 3, 29, 0, 15),
      DateTime.utc(2026, 10, 10, 0, 30),
      DateTime.utc(2026, 10, 25, 0, 15),
      DateTime.utc(2026, 12, 8, 12, 0),
    ]) {
      var clock = claimedAt;
      final sub = Directory('${dir.path}/${claimedAt.millisecondsSinceEpoch}')..createSync();
      final handles = Handles(dataDir: sub, now: () => clock, texts: _StubTexts(), welcome: 1000)..load();
      final locks = StardustLocks(
        dataDir: sub,
        now: () => clock,
        creditFree: handles.creditFree,
        giveBound: handles.giveBound,
        grown: (_) => false,
        told: handles.tellSouls,
      )..load();
      handles.locks = locks;

      final id = 'a' * 32;
      final heard = <Map>[];
      handles.came(id, heard.add, key: List.filled(33, 7));
      await handles.said(id, {'dir': 'claim', 'name': 'alice'});

      final expectedDay = DateTime.utc(claimedAt.year, claimedAt.month, claimedAt.day);
      final expectedIso = expectedDay.toIso8601String().substring(0, 10);

      final since = handles.sinceOf(id);
      final held = handles.nameHeldSince(id);
      final claimed = handles.claimedOn(id);
      expect(since, expectedDay);
      expect(since!.isUtc, isTrue);
      expect(held, expectedDay);
      expect(claimed, expectedDay);

      final souls = heard.lastWhere((m) => m['dir'] == 'souls');
      expect((souls['locked'] as Map)['since'], expectedIso);

      // Verify phone link date and exact 30-day UTC age threshold across DST transitions.
      await handles.said(id, {'dir': 'text', 'p': 'phone', 'handle': '+14155550199'});
      await handles.said(id, {'dir': 'code', 'p': 'phone', 'handle': '+14155550199', 'code': '123456'});
      final phoneSince = handles.phoneSinceOf(id);
      expect(phoneSince, expectedDay);
      expect(phoneSince!.isUtc, isTrue);

      await handles.said(id, {'dir': 'souls?'});
      final lockedWithPhone = heard.lastWhere((m) => m['dir'] == 'souls')['locked'] as Map;
      expect(lockedWithPhone['since'], expectedIso);
      expect(lockedWithPhone['phoneSince'], expectedIso);

      clock = expectedDay.add(const Duration(days: 30) - const Duration(seconds: 1));
      expect(handles.establishedPerson(id, age: const Duration(days: 30)), isNull, reason: '1s shy of 30 UTC days');

      clock = expectedDay.add(const Duration(days: 30));
      expect(handles.establishedPerson(id, age: const Duration(days: 30)), isNotNull, reason: 'exact 30 UTC days across DST');
    }
  });
}
