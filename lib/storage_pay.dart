import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'circle_grants.dart' show CircleGrant;
import 'files.dart' show Files;
import 'p256.dart';
import 'sha256.dart';

/// Stardust for the drive a circle relay gives its circles (GMFB-158; the app's docs/payments/circle-storage-pay.md). Matt,
/// 2026-12-12, of who pays: "A: Uplink's pool": the relay that keeps Stardust (the box, where every circle's Files
/// spaces are) pays out of a daily pool, as relay uptime is paid (rewards.dart).
///
/// - **Measured by the box's own index.** Every [countEvery] it walks the chunks its Files store placed on circle relays
///   ([PlacedChunk], files.dart's index) and counts, for each relay, the bytes it holds. Never what a relay says.
/// - **Only what others wrote.** A chunk counts where its file was written by an established person ([personOf]) who
///   is not the relay's keeper; [perWriterMost] of each writer's bytes on one relay; once for each keeper, whichever of
///   their relays hold it; and a relay's day pays only where [minPeople] writers count.
/// - **Checked.** Each count asks every linked relay for one of its chunks at random ([check]); a wrong or missing
///   answer loses the relay its day. A relay not linked at the count counts nothing for that hour.
/// - **GB-days.** A day is the mean of its counts: [rate] Stardust for each GB held all day, [mostADay] at most for one
///   keeper, a keeper's relays weighed 1, ½, ¼… ([keeperShare]), and the [pool] shared by weight.
/// - **Paid held** ([earn]: 30 days, under `storage:<relay>:<day>`), so a faked day is cancelled before it is minted.
/// - **Who is paid** is said by the relay's keeper card ([KeeperCard]), signed by the keeper's own hub key and shown by
///   the relay over its link.
class StoragePay {
  StoragePay({
    required this.dataDir,
    required this.chunks,
    required this.check,
    required this.linked,
    required this.earn,
    this.fetchedSince,
    this.personOf,
    this.pool = defaultPool,
    this.unpaid = const {},
    DateTime Function()? now,
    Random? random,
  }) : _now = now ?? DateTime.now,
       _random = random ?? Random.secure();

  final Directory dataDir;

  /// Walks every chunk placed on a circle relay (files.dart's [eachPlacedChunk]).
  final void Function(void Function(PlacedChunk c) each) chunks;

  /// Asks [relay] for the chunk [hash] of the circle [room] and checks it against the hash: true where it came back
  /// right, false where it didn't (wrong, gone, or no answer).
  final Future<bool> Function(String relay, String room, String hash) check;

  /// Whether the relay named is linked here now.
  final bool Function(String relay) linked;

  /// Gives Stardust held under a ref (handles.dart's earn, held 30 days). Never paid at once: storage pay runs only
  /// where the buckets are on (review of 2026-12-13, L2).
  final int Function(String to, int n, String why, String ref) earn;

  /// Whether this relay's Files store fetched the chunk [hash] of [room] from a circle relay since [since] (files.dart's
  /// fetchedSince): a check answered while it was being fetched for someone proves nothing, since the relay asked may
  /// have got it through this one from the other copy (review of 2026-12-13, M2). None where null.
  final bool Function(String room, String hash, DateTime since)? fetchedSince;

  /// Who [id] is where it is an established person, else null. Unset (a test), each id is a person of its own.
  final String? Function(String id)? personOf;

  /// The most Stardust all circle relays share in a day.
  final int pool;

  /// Relays never paid: the project's own.
  final Set<String> unpaid;

  final DateTime Function() _now;
  final Random _random;

  static const defaultPool = 2000;
  static const countEvery = Duration(hours: 1);
  static const countsADay = 24;

  /// How long a relay has to hand back the chunk it is asked for: a megabyte, over a link it keeps open.
  static const checkWithin = Duration(seconds: 15);

  /// Stardust for a GB held a whole day; the most one keeper is paid in a day.
  static const rate = 1, mostADay = 200;
  static const gb = 1 << 30;

  /// The most of one writer's bytes counted on one relay, and the fewest writers a relay's day needs.
  static const perWriterMost = 25 * gb, minPeople = 3;

  /// Days in a row a relay may miss a check before files are no longer placed on it ([avoid]).
  static const missesBeforeAvoided = 3;

  static const keeperShare = [1.0, 0.5, 0.25, 0.125, 0.0625];

  final Map<String, _Kept> _relays = {};

  /// Signed asks seen lately, so none is answered twice.
  final Map<String, int> _replays = {};
  String _dayNow = '';
  Timer? _timer;
  Future<void>? _counting;

  File get _file => File('${dataDir.path}/storage_pay.json');
  String _day(DateTime at) => at.toUtc().toIso8601String().substring(0, 10);

  Future<void> start() async {
    _load();
    roll();
    _timer = Timer.periodic(countEvery, (_) => unawaited(tick()));
  }

  void stop() {
    _timer?.cancel();
    _save();
  }

  void _load() {
    try {
      final j = jsonDecode(_file.readAsStringSync()) as Map;
      _dayNow = j['day'] as String? ?? '';
      for (final r in (j['relays'] as List? ?? const [])) {
        final k = _Kept.fromJson(r as Map);
        _relays[k.relay] = k;
      }
    } catch (_) {}
  }

  void _save() {
    try {
      dataDir.createSync(recursive: true);
      final tmp = File('${_file.path}.tmp')..writeAsStringSync(jsonEncode({'day': _dayNow, 'relays': [for (final r in _relays.values) r.toJson()]}));
      tmp.renameSync(_file.path);
    } catch (_) {}
  }

  /// A circle relay's keeper card, as its link showed it (federation.dart's onKeeper): kept where it checks out
  /// ([KeeperCard.keeperOf]) for that relay; one that doesn't is passed over, and an earlier good one stays.
  void keeper(String relay, Object? card) {
    final to = KeeperCard.keeperOf(card, relay, _now());
    if (to == null) return;
    final r = _relays[relay] ??= _Kept(relay);
    if (r.to == to) return;
    // A new keeper starts the day from nothing (review of 2026-12-13, M1): what was counted was counted against the
    // keeper before, whose own files were left out, not this one's.
    if (r.to != null) {
      r.held.clear();
      r.counts = 0;
    }
    r.to = to;
    _save();
  }

  /// The relays files should no longer be placed on: those that missed a check [missesBeforeAvoided] days in a row.
  Set<String> get avoid => {for (final r in _relays.values) if (r.missedDays >= missesBeforeAvoided) r.relay};

  /// Who [id] is as a person, or null.
  String? _person(String id) => personOf == null ? id : personOf!(id);

  /// A short, kept stand-in for a person (no ids in the file).
  static String _tag(String person) => hexOf(sha256(utf8.encode('ghost-storage-person v1|$person'))).substring(0, 16);

  /// Counts once: closes the day before where the day moved on, then adds this hour's bytes and checks a chunk of each
  /// linked relay. One count at a time.
  Future<void> tick() => _counting ??= _tick().whenComplete(() => _counting = null);

  /// Pays the day before where the day moved on since the last count, counting nothing: at start, and before a count.
  void roll() {
    final today = _day(_now());
    if (_dayNow == today) return;
    if (_dayNow.isNotEmpty) return _close();
    _dayNow = today;
    _save();
  }

  Future<void> _tick() async {
    roll();
    // Each relay's keeper, as a person, for this count.
    final keeperOf = <String, String?>{};
    String? keeperPerson(String relay) => keeperOf.putIfAbsent(relay, () {
      final to = _relays[relay]?.to;
      return to == null ? null : _person(to);
    });
    final writers = <String, String?>{};
    final hour = <String, Map<String, int>>{};
    final sample = <String, (String, String)>{};
    final seen = <String, int>{};
    // A circle relay keeps a chunk once by its room and hash (circle_relays.dart's CircleStore), however many files
    // hold it: so it is counted once for each keeper, whichever file, writer or relay of theirs it comes from (review
    // of 2026-12-13, H1: a file of zeros, or one file put up many times, counted in full on a megabyte of disk).
    final counted = <String>{};
    chunks((c) {
      final writer = writers.putIfAbsent(c.by, () => _person(c.by));
      for (final relay in c.relays) {
        if (relay.isEmpty) continue;
        // One of each relay's chunks at random, whatever it counts for: what the check asks it for.
        final n = seen[relay] = (seen[relay] ?? 0) + 1;
        if (_random.nextInt(n) == 0) sample[relay] = (c.room, c.hash);
        final keeper = keeperPerson(relay);
        if (keeper == null || writer == null || writer == keeper || !counted.add('$keeper ${c.room} ${c.hash}')) continue;
        final mine = hour[relay] ??= {};
        final tag = _tag(writer);
        mine[tag] = (mine[tag] ?? 0) + c.bytes;
      }
    });
    for (final relay in {...sample.keys, ...hour.keys}) {
      if (!linked(relay)) continue;
      final r = _relays[relay] ??= _Kept(relay);
      final s = sample[relay];
      if (s != null) {
        r.checks++;
        final since = _now().subtract(const Duration(seconds: 1));
        var ok = false;
        try {
          ok = await check(relay, s.$1, s.$2).timeout(checkWithin, onTimeout: () => false);
        } catch (_) {}
        if (!ok) {
          r.missed++;
        } else if (fetchedSince?.call(s.$1, s.$2, since) == true) {
          // Fetched through here from another copy while it was asked: the hour isn't counted, nor held against it.
          r.unproved++;
          continue;
        }
      }
      for (final e in (hour[relay] ?? const <String, int>{}).entries) {
        r.held[e.key] = (r.held[e.key] ?? 0) + min(perWriterMost, e.value);
      }
      r.counts++;
    }
    _save();
  }

  /// What [r]'s day weighs, before the keeper's halves and the pool: [rate] a GB-day of what counted, where it passed
  /// every check, had [minPeople] writers, and has a keeper who is a person.
  int _due(_Kept r) {
    final keeper = r.to == null ? null : _person(r.to!);
    if (r.missed > 0 || unpaid.contains(r.relay) || keeper == null) return 0;
    // The keeper's own files never count, whoever they were when counted (M1).
    final mine = _tag(keeper);
    final counted = [for (final e in r.held.entries) if (e.key != mine && e.value > 0) e.value];
    if (counted.length < minPeople) return 0;
    final gbDays = counted.fold<int>(0, (a, b) => a + b) / countsADay / gb;
    return min(mostADay, (gbDays * rate).floor());
  }

  /// Each relay's weight for the day closing: [_due], a keeper's relays best first by [keeperShare], at most
  /// [mostADay] for a keeper in all.
  Map<String, double> weights() {
    final byKeeper = <String, List<_Kept>>{};
    final base = <String, int>{};
    for (final r in _relays.values) {
      base[r.relay] = _due(r);
      final person = r.to == null ? null : _person(r.to!);
      (byKeeper[person ?? 'none:${r.relay}'] ??= []).add(r);
    }
    final out = <String, double>{};
    for (final mine in byKeeper.values) {
      mine.sort((a, b) => base[b.relay]!.compareTo(base[a.relay]!));
      var sum = 0.0;
      for (var i = 0; i < mine.length; i++) {
        final w = base[mine[i].relay]! * (i < keeperShare.length ? keeperShare[i] : 0.0);
        out[mine[i].relay] = w;
        sum += w;
      }
      if (sum > mostADay) {
        for (final r in mine) {
          out[r.relay] = out[r.relay]! * mostADay / sum;
        }
      }
    }
    return out;
  }

  /// Pays the day that ended: the [pool] shared by weight, nobody getting more than their weight; and a new day begun.
  void _close() {
    final w = weights();
    final total = w.values.fold<double>(0, (a, b) => a + b);
    final scale = total <= pool || total == 0 ? 1.0 : pool / total;
    final pays = <(String, int, String)>[];
    for (final r in _relays.values) {
      final n = ((w[r.relay] ?? 0) * scale).floor();
      r.lastPaid = n;
      if (n > 0) {
        pays.add((r.to!, n, 'storage:${r.relay}:$_dayNow'));
        r.paid += n;
      }
      r.lastGbDays = r.held.values.fold<int>(0, (a, b) => a + b) / countsADay / gb.toDouble();
      r.missedDays = r.missed > 0 ? r.missedDays + 1 : 0;
      r
        ..held.clear()
        ..counts = 0
        ..checks = 0
        ..missed = 0
        ..unproved = 0;
    }
    // A relay with nothing kept, no keeper and nothing paid is forgotten.
    _relays.removeWhere((_, r) => r.to == null && r.paid == 0 && r.missedDays == 0);
    // Written down as closed before anything is paid (review of 2026-12-13, L2): a stop in between loses a day's pay
    // rather than paying it twice. Each pay is held under its own ref besides.
    _dayNow = _day(_now());
    _save();
    for (final (to, n, ref) in pays) {
      earn(to, n, 'Storage kept for circles on ${ref.split(':').last}', ref);
    }
  }

  /// The rules, and the day so far of the relay named [relay] (where it is known here). `GET /rewards/storage` gives the
  /// day only to a request signed by that relay's keeper (review of 2026-12-13, L1); anyone else gets the rules alone.
  Map<String, Object?> about(String? relay) {
    final r = relay == null ? null : _relays[relay];
    final held = r?.held.values.fold<int>(0, (a, b) => a + b) ?? 0;
    return {
      'rules': {'rate': rate, 'gb': gb, 'most': mostADay, 'pool': pool, 'perWriter': perWriterMost, 'people': minPeople, 'every': countEvery.inMinutes, 'held': 30},
      if (r != null)
        'relay': {
          'relay': r.relay,
          'keeper': r.to != null,
          'gbDays': held / countsADay / gb,
          'people': r.held.values.where((b) => b > 0).length,
          'counts': r.counts,
          'checks': r.checks,
          'missed': r.missed,
          'unproved': r.unproved,
          'missedDays': r.missedDays,
          'paid': r.paid,
          'last': r.lastPaid,
          'lastGbDays': r.lastGbDays,
        },
    };
  }

  Future<void> handle(HttpRequest r) async {
    try {
      if (r.method != 'GET') {
        r.response.statusCode = HttpStatus.methodNotAllowed;
        return await r.response.close();
      }
      final relay = r.uri.queryParameters['relay'];
      final asked = relay != null && RegExp(r'^[0-9a-f]{32}$').hasMatch(relay) ? relay : null;
      final keeper = asked == null ? null : _relays[asked]?.to;
      final body = about(keeper != null && _signer(r) == keeper ? asked : null);
      r.response
        ..statusCode = HttpStatus.ok
        ..headers.contentType = ContentType.json
        ..headers.set('cache-control', 'no-store')
        ..headers.set('access-control-allow-origin', '*')
        ..write(jsonEncode(body));
      await r.response.close();
    } catch (_) {
      try {
        r.response.statusCode = HttpStatus.internalServerError;
        await r.response.close();
      } catch (_) {}
    }
  }
}

extension on StoragePay {
  /// The hub id of whoever signed [r] (no body) as the app signs a Files request (files.dart's signedWords), within the
  /// skew, never the same signature twice; null where unsigned or not good.
  String? _signer(HttpRequest r) {
    try {
      final key = base64Decode(r.headers.value('x-ghost-key') ?? '');
      final sig = base64Decode(r.headers.value('x-ghost-sig') ?? '');
      final time = int.parse(r.headers.value('x-ghost-time') ?? '');
      final now = _now().millisecondsSinceEpoch;
      if ((now - time).abs() > Files.skew.inMilliseconds) return null;
      final words = Files.signedWords(r.method, r.uri.toString(), time, hexOf(sha256(const [])));
      final said = hexOf(sha256([...key, ...utf8.encode(words)]));
      _replays.removeWhere((_, at) => (now - at).abs() > Files.skew.inMilliseconds);
      if (_replays.containsKey(said) || !P256.verify(key, utf8.encode(words), sig)) return null;
      _replays[said] = time;
      return hexOf(sha256(key).sublist(0, 16));
    } catch (_) {
      return null;
    }
  }
}

/// A chunk of a file placed on circle relays, as the Files store's index has it.
class PlacedChunk {
  const PlacedChunk({required this.room, required this.hash, required this.bytes, required this.by, required this.relays});

  /// The circle's room hash, its SHA-256 and length, the Uplink id of the device that wrote its file, and the relays
  /// holding it (`''` for the box itself).
  final String room, hash, by;
  final int bytes;
  final List<String> relays;
}

/// Who a circle relay's keeper is, in their own words (docs/payments/circle-storage-pay.md, "Who is paid"):
///
///     {"t":"relay-keeper","v":1,"relay":"<relay name>","at":…,"by":"<keeper hub id>","key":"<their key, hex>","sig":…}
///
/// signed as a grant is ([CircleGrant.signed]: P-256 over the canonical JSON of all but `sig`, by `key`, whose id is
/// `by`). The keeper's app writes it into the relay's `grants.json` as `keeper`, and the relay shows it on its links.
class KeeperCard {
  /// How old a card may be (renewed by the keeper's app whenever it writes the relay's grants).
  static const life = Duration(days: 90);

  /// The keeper's hub id in [card], where it is a good card for [relay] at [now]; null where it isn't.
  static String? keeperOf(Object? card, String relay, DateTime now) {
    if (card is! Map) return null;
    final m = card.cast<String, Object?>();
    final at = m['at'];
    if (m['t'] != 'relay-keeper' || m['v'] != 1 || m['relay'] != relay || at is! int) return null;
    final ms = now.millisecondsSinceEpoch;
    if (at > ms + const Duration(minutes: 10).inMilliseconds || at < ms - life.inMilliseconds) return null;
    if (jsonEncode(m).length > 1024 || !CircleGrant.signed(m)) return null;
    return m['by'] as String;
  }

  /// A card's shape, before its signature is checked: true where it could be one.
  static bool shaped(Object? card) => card is Map && card['t'] == 'relay-keeper' && card['v'] == 1 && jsonEncode(card).length <= 1024;
}

class _Kept {
  _Kept(this.relay);
  final String relay;

  /// The keeper's hub id, from their card.
  String? to;

  /// Today: bytes counted at each count, summed, by a stand-in for each writer; counts made, checks asked, missed.
  final Map<String, int> held = {};
  int counts = 0, checks = 0, missed = 0;

  /// Checks answered while that chunk was being fetched through the box from another copy: not counted (M2).
  int unproved = 0;

  /// Days in a row a check was missed; paid in all; the last day's pay and GB-days.
  int missedDays = 0, paid = 0, lastPaid = 0;
  double lastGbDays = 0;

  Map<String, Object?> toJson() => {
        'relay': relay,
        'to': ?to,
        'held': held,
        'counts': counts,
        'checks': checks,
        'missed': missed,
        'unproved': unproved,
        'missedDays': missedDays,
        'paid': paid,
        'last': lastPaid,
        'lastGb': lastGbDays,
      };

  static _Kept fromJson(Map j) => _Kept(j['relay'] as String)
    ..to = j['to'] as String?
    ..held.addAll({for (final e in ((j['held'] as Map?) ?? const {}).entries) e.key as String: (e.value as num).toInt()})
    ..counts = (j['counts'] as num?)?.toInt() ?? 0
    ..checks = (j['checks'] as num?)?.toInt() ?? 0
    ..missed = (j['missed'] as num?)?.toInt() ?? 0
    ..unproved = (j['unproved'] as num?)?.toInt() ?? 0
    ..missedDays = (j['missedDays'] as num?)?.toInt() ?? 0
    ..paid = (j['paid'] as num?)?.toInt() ?? 0
    ..lastPaid = (j['last'] as num?)?.toInt() ?? 0
    ..lastGbDays = (j['lastGb'] as num?)?.toDouble() ?? 0;
}
