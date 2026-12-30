import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'eip712.dart';
import 'keccak.dart';
import 'rewards.dart';
import 'secp256k1.dart';
import 'stardust_v2.dart' show StardustSend;

/// Relay proofs on Monad (GMFB-160; the app's docs/payments/relay-proofs.md, and UplinkMessenger/contracts src/RelayProofs.sol).
///
/// Relay rewards (rewards.dart) were paid on one relay's word: the relay that keeps Stardust looked at each claimed
/// relay and paid what it counted. Now several relays look, each signs what it saw, and the day goes on the chain:
///
/// - **A watcher** ([ProofWatcher], `GHOST_PROOFS_WATCH=1`, on each official relay) has a secp256k1 key of its own,
///   made on first start in `<data>/proofs/watcher.key` and never sent anywhere. Every ten minutes it asks every
///   claimed relay (the list at the keeper's `GET /rewards`) for `/reward?c=<a fresh number>` and counts it up only
///   where the answer is signed by the key its name is made from ([RewardCard.check]); it counts too whether that relay
///   is linked to it, and the bytes their link carried. When the UTC day ends it makes a Merkle tree of the day, one
///   leaf per relay ([ProofWords.observationLeaf]), signs its root ([ProofWords.dayRootDigest]) and serves it all at
///   `GET /proofs/watch/<day>`.
/// - **The keeper** ([ProofKeeper], `GHOST_PROOFS=1`, on the relay that pays rewards) gathers every watcher's day,
///   checks each ([ProofCheck.watcherDay]) and that the chain names it a watcher that day, and tells [Rewards] how many
///   saw each relay up: a relay fewer than the chain's `quorum` saw earns nothing. Once the day is paid it posts the
///   watchers' roots and the root of the day's payouts (one leaf a claimed relay, paid or not) in one call from the
///   payer key, and serves the whole day at `GET /proofs/<day>`.
/// - **Anyone** checks a day with `dart run tool/proofs_check.dart <day>` ([ProofCheck.day]).
///
/// The words hashed and signed here are RelayProofs.sol's exactly: test/relay_proofs_test.dart and the contract's
/// test/RelayProofs.t.sol are held to one vector.
class ProofWords {
  // Only signature verification of archived evidence refers to the old chain.
  static const chain = 143, firstDay = 20817, firstImported = 20800;
  static const contract = '0x18528dedccb83e73a4019f89671904675cd14e78';
  static const history = '0x79e7105b8e2d56e6ef12dec7532abda60fba6e24074e6f3519998e98357b5722';
  static const source = '0xd6498684aca291db64af242a1a6f1a7da0588f70';

  static List<int>? verificationDomain(Map record, int n) {
    final imported = n < firstDay;
    final network = imported ? 10143 : chain;
    final target = imported ? source : contract;
    if (n < firstImported || record['n'] != n || record['day'] != dayName(n) ||
        record['chain'] != network || record['contract']?.toString().toLowerCase() != target) return null;
    return domain(chainId: network, contract: target);
  }

  static final dayRootType = Eip712.typeHash('DayRoot(uint32 day,address watcher,bytes32 root,uint32 leaves)');
  static final watcherType = Eip712.typeHash('WatcherRoot(uint32 day,address watcher,bytes32 root,uint32 leaves)');
  static final observationType = Eip712.typeHash('Observation(uint32 day,address watcher,bytes16 relay,uint16 looks,uint16 up,uint16 linked,uint64 carried)');
  static final payoutType = Eip712.typeHash('Payout(uint32 day,bytes16 relay,uint64 amount,uint16 seen,uint16 probes,uint16 up,uint16 people,uint64 counted)');

  /// RelayProofs.sol's `MIN_LOOKS` and `UP_BPS`: a watcher saw a relay up where it looked at least 72 times and 90%
  /// of them were answered.
  static const minLooks = 72, upBps = 9000;

  static List<int> _u(int v) => Eip712.uintWord(BigInt.from(v));
  static List<int> _relay(String relay) {
    final b = Eip712.unhex(relay);
    if (b.length != 16) throw ArgumentError('a relay name is 16 bytes');
    return [...b, ...List.filled(16, 0)];
  }

  static List<int> _leaf(List<int> encoded) => keccak256(keccak256(encoded));

  /// The day's number: UTC days since 1970, as the contract's `block.timestamp / 1 days`.
  static int dayNumber(String day) => DateTime.parse('${day}T00:00:00Z').millisecondsSinceEpoch ~/ Duration.millisecondsPerDay;
  static String dayName(int n) => DateTime.fromMillisecondsSinceEpoch(n * Duration.millisecondsPerDay, isUtc: true).toIso8601String().substring(0, 10);

  static List<int> domain({required int chainId, required String contract}) => Eip712.domainSeparator(name: 'Uplink Relay Proofs', version: '1', chainId: chainId, verifyingContract: contract);

  static List<int> dayRootDigest(List<int> domain, int day, String watcher, List<int> root, int leaves) =>
      Eip712.digest(domain, keccak256([...dayRootType, ..._u(day), ...Eip712.addressWord(watcher), ...Eip712.bytes32Word(root), ..._u(leaves)]));

  static List<int> watcherLeaf(int day, String watcher, List<int> root, int leaves) => _leaf([...watcherType, ..._u(day), ...Eip712.addressWord(watcher), ...Eip712.bytes32Word(root), ..._u(leaves)]);

  static List<int> observationLeaf(int day, String watcher, Observation o) =>
      _leaf([...observationType, ..._u(day), ...Eip712.addressWord(watcher), ..._relay(o.relay), ..._u(o.looks), ..._u(o.up), ..._u(o.linked), ..._u(o.carried)]);

  static List<int> payoutLeaf(int day, Payout p) =>
      _leaf([...payoutType, ..._u(day), ..._relay(p.relay), ..._u(p.amount), ..._u(p.seen), ..._u(p.probes), ..._u(p.up), ..._u(p.people), ..._u(p.counted)]);

  /// OpenZeppelin's commutative hash: the smaller word first.
  static List<int> pair(List<int> a, List<int> b) {
    for (var i = 0; i < 32; i++) {
      if (a[i] != b[i]) return keccak256(a[i] < b[i] ? [...a, ...b] : [...b, ...a]);
    }
    return keccak256([...a, ...b]);
  }

  /// The root of [leaves] as RelayProofs.sol's `rootOf` builds it: level by level, pairs by [pair], an odd last one
  /// carried up as it is; no leaves, 32 zeros.
  static List<int> root(List<List<int>> leaves) {
    if (leaves.isEmpty) return List.filled(32, 0);
    var level = leaves;
    while (level.length > 1) {
      level = [for (var i = 0; i < level.length; i += 2) i + 1 < level.length ? pair(level[i], level[i + 1]) : level[i]];
    }
    return level.first;
  }

  /// The proof of the leaf at [index], as OpenZeppelin's MerkleProof takes it.
  static List<List<int>> proof(List<List<int>> leaves, int index) {
    final out = <List<int>>[];
    var level = leaves;
    var i = index;
    while (level.length > 1) {
      final sibling = i ^ 1;
      if (sibling < level.length) out.add(level[sibling]);
      level = [for (var j = 0; j < level.length; j += 2) j + 1 < level.length ? pair(level[j], level[j + 1]) : level[j]];
      i >>= 1;
    }
    return out;
  }

  static bool verify(List<int> leaf, List<List<int>> proof, List<int> root) {
    var h = leaf;
    for (final p in proof) {
      h = pair(h, p);
    }
    return Eip712.hex0x(h) == Eip712.hex0x(root);
  }

  /// `postDay(uint32,(address,bytes32,uint32,bytes)[],bytes32,uint32,uint64)`, ABI-encoded: the watchers in rising
  /// order of address.
  static List<int> postDayCall(int day, List<WatcherDay> roots, List<int> payoutRoot, int payouts, int total) {
    final selector = keccak256(utf8.encode('postDay(uint32,(address,bytes32,uint32,bytes)[],bytes32,uint32,uint64)')).sublist(0, 4);
    List<int> padded(List<int> b) => [...b, ...List.filled((32 - b.length % 32) % 32, 0)];
    final items = [
      for (final r in roots) [...Eip712.addressWord(r.watcher), ...Eip712.bytes32Word(r.root), ..._u(r.leaves.length), ..._u(128), ..._u(r.sig.length), ...padded(r.sig)],
    ];
    final offsets = <int>[];
    var at = 32 * items.length;
    for (final it in items) {
      offsets.add(at);
      at += it.length;
    }
    return [
      ...selector,
      ..._u(day),
      ..._u(32 * 5),
      ...Eip712.bytes32Word(payoutRoot),
      ..._u(payouts),
      ..._u(total),
      ..._u(items.length),
      for (final o in offsets) ..._u(o),
      for (final it in items) ...it,
    ];
  }

  static List<int> call(String signature, List<List<int>> words) => [...keccak256(utf8.encode(signature)).sublist(0, 4), for (final w in words) ...w];
  static List<int> activeOnCall(String watcher, int day) => call('activeOn(address,uint32)', [Eip712.addressWord(watcher), _u(day)]);
  static List<int> quorumCall() => call('quorum()', const []);
  static List<int> payoutRootCall(int day) => call('payoutRootOf(uint32)', [_u(day)]);
  static List<int> watchersRootCall(int day) => call('watchersRootOf(uint32)', [_u(day)]);

  static List<int> word(BigInt v) => Eip712.uintWord(v);
}

/// What one watcher saw of one relay in a day.
class Observation {
  Observation({required this.relay, this.looks = 0, this.up = 0, this.linked = 0, this.carried = 0});
  final String relay;
  int looks, up, linked, carried;

  /// Whether this counts as seeing [relay] up (RelayProofs.sol's `sawUp`).
  bool get sawUp => looks >= ProofWords.minLooks && up <= looks && up * 10000 >= looks * ProofWords.upBps;

  Map<String, Object?> toJson() => {'relay': relay, 'looks': looks, 'up': up, 'linked': linked, 'carried': carried};
  static Observation? from(Object? j) {
    if (j is! Map || j['relay'] is! String || !_name.hasMatch(j['relay'] as String)) return null;
    int n(String k, int most) {
      final v = j[k];
      if (v is! int || v < 0 || v > most) throw const FormatException('out of range');
      return v;
    }

    try {
      return Observation(relay: j['relay'] as String, looks: n('looks', 0xffff), up: n('up', 0xffff), linked: n('linked', 0xffff), carried: n('carried', 0x7fffffffffffffff));
    } catch (_) {
      return null;
    }
  }

  static final _name = RegExp(r'^[0-9a-f]{32}$');
}

/// What the keeper paid one claimed relay for a day, and from what.
class Payout {
  Payout({required this.relay, required this.amount, required this.seen, required this.probes, required this.up, required this.people, required this.counted});
  final String relay;
  final int amount, seen, probes, up, people, counted;

  Map<String, Object?> toJson() => {'relay': relay, 'amount': amount, 'seen': seen, 'probes': probes, 'up': up, 'people': people, 'counted': counted};
  static Payout? from(Object? j) {
    if (j is! Map || j['relay'] is! String || !Observation._name.hasMatch(j['relay'] as String)) return null;
    int n(String k, int most) {
      final v = j[k];
      if (v is! int || v < 0 || v > most) throw const FormatException('out of range');
      return v;
    }

    try {
      return Payout(relay: j['relay'] as String, amount: n('amount', 0x7fffffffffffffff), seen: n('seen', 0xffff), probes: n('probes', 0xffff), up: n('up', 0xffff), people: n('people', 0xffff), counted: n('counted', 0x7fffffffffffffff));
    } catch (_) {
      return null;
    }
  }
}

/// One watcher's signed day: what `GET /proofs/watch/<day>` says.
class WatcherDay {
  WatcherDay({required this.day, required this.watcher, required this.root, required this.sig, required this.leaves, this.host});
  final int day;
  final String watcher;
  final List<int> root, sig;
  final List<Observation> leaves;
  String? host;

  List<List<int>> get hashes => [for (final o in leaves) ProofWords.observationLeaf(day, watcher, o)];

  Map<String, Object?> toJson() => {
    'day': ProofWords.dayName(day),
    'n': day,
    'watcher': watcher,
    'root': Eip712.hex0x(root),
    'sig': Eip712.hex0x(sig),
    'host': ?host,
    'leaves': [for (final o in leaves) o.toJson()],
  };
}

/// Checking what watchers and the keeper say: the keeper checks each watcher's day with it, and anyone checks a
/// whole posted day (tool/proofs_check.dart).
class ProofCheck {
  /// [j] as one watcher's day [day], where it holds: leaves in rising order of relay, one each; its root theirs; the
  /// signature its watcher's, over [domain]. Null where any of it doesn't.
  static WatcherDay? watcherDay(Object? j, int day, List<int> domain) {
    try {
      if (j is! Map || j['n'] != day || j['watcher'] is! String || !Eip712.isAddress(j['watcher'] as String)) return null;
      final watcher = (j['watcher'] as String).toLowerCase();
      final raw = j['leaves'];
      if (raw is! List || raw.length > ProofWatcher.mostTargets) return null;
      final leaves = <Observation>[];
      for (final r in raw) {
        final o = Observation.from(r);
        if (o == null) return null;
        if (leaves.isNotEmpty && o.relay.compareTo(leaves.last.relay) <= 0) return null;
        leaves.add(o);
      }
      final root = Eip712.unhex(j['root'] as String), sig = Eip712.unhex(j['sig'] as String);
      final w = WatcherDay(day: day, watcher: watcher, root: root, sig: sig, leaves: leaves, host: j['host'] is String ? j['host'] as String : null);
      if (Eip712.hex0x(ProofWords.root(w.hashes)) != Eip712.hex0x(root)) return null;
      if (Secp256k1.signerOfDigest(ProofWords.dayRootDigest(domain, day, watcher, root, leaves.length), sig) != watcher) return null;
      return w;
    } catch (_) {
      return null;
    }
  }

  /// How many of [watchers] saw each relay up.
  static Map<String, int> seen(List<WatcherDay> watchers) {
    final out = <String, int>{};
    for (final w in watchers) {
      for (final o in w.leaves) {
        if (o.sawUp) out[o.relay] = (out[o.relay] ?? 0) + 1;
      }
    }
    return out;
  }

  static List<int> watchersRoot(List<WatcherDay> watchers) => ProofWords.root([for (final w in watchers) ProofWords.watcherLeaf(w.day, w.watcher, w.root, w.leaves.length)]);

  /// What is wrong with [j], a whole day as the keeper's `GET /proofs/<day>` says it, against the roots the chain holds
  /// for it ([chainWatchersRoot], [chainPayoutRoot]) and its [quorum]; empty where nothing is. With [pool], the day's
  /// total may not be more.
  static List<String> day(Map j, {required List<int> domain, required List<int>? chainWatchersRoot, required List<int>? chainPayoutRoot, required int quorum, int? pool}) {
    final problems = <String>[];
    final n = j['n'];
    if (n is! int) return ['no day number'];
    final watchers = <WatcherDay>[];
    String last = '';
    for (final raw in (j['watchers'] as List? ?? const [])) {
      final w = watcherDay(raw, n, domain);
      if (w == null) {
        problems.add('a watcher\'s day does not hold: ${raw is Map ? raw['watcher'] : '?'}');
        continue;
      }
      if (w.watcher.compareTo(last) <= 0) problems.add('watchers out of order at ${w.watcher}');
      last = w.watcher;
      watchers.add(w);
    }
    final wr = watchersRoot(watchers);
    if (chainWatchersRoot == null) {
      problems.add('the chain holds no watchers\' root for this day');
    } else if (Eip712.hex0x(chainWatchersRoot) != Eip712.hex0x(wr)) {
      problems.add('the watchers\' root on the chain is not these watchers\' (${Eip712.hex0x(chainWatchersRoot)} ≠ ${Eip712.hex0x(wr)})');
    }
    final seen = ProofCheck.seen(watchers);
    final payouts = <Payout>[];
    final pj = j['payouts'];
    for (final raw in (pj is Map ? pj['rows'] as List? ?? const [] : const [])) {
      final p = Payout.from(raw);
      if (p == null) {
        problems.add('a payout row does not read');
        continue;
      }
      if (payouts.isNotEmpty && p.relay.compareTo(payouts.last.relay) <= 0) problems.add('payouts out of order at ${p.relay}');
      payouts.add(p);
    }
    final pr = ProofWords.root([for (final p in payouts) ProofWords.payoutLeaf(n, p)]);
    if (chainPayoutRoot == null) {
      problems.add('the chain holds no payouts\' root for this day');
    } else if (Eip712.hex0x(chainPayoutRoot) != Eip712.hex0x(pr)) {
      problems.add('the payouts\' root on the chain is not these payouts\' (${Eip712.hex0x(chainPayoutRoot)} ≠ ${Eip712.hex0x(pr)})');
    }
    var total = 0;
    for (final p in payouts) {
      total += p.amount;
      final s = seen[p.relay] ?? 0;
      if (p.seen != s) problems.add('${p.relay}: says seen by ${p.seen}, the watchers\' leaves say $s');
      if (p.amount > 0 && s < quorum) problems.add('${p.relay}: paid ${p.amount} but seen up by $s, fewer than $quorum');
      final most = Rewards.due(probes: p.probes, up: p.up, bytes: p.counted, people: p.people);
      if (p.amount > most) problems.add('${p.relay}: paid ${p.amount}, more than its own count earns ($most)');
    }
    // Watchers go on looking at a relay the keeper's list stops naming (ProofWatcher's _known), and the keeper never
    // lets a claimed relay go: one seen up by a quorum and missing from the rows was left out.
    final rowed = {for (final p in payouts) p.relay};
    for (final e in seen.entries) {
      if (e.value >= quorum && !rowed.contains(e.key)) problems.add('${e.key}: seen up by ${e.value} watchers but left out of the payouts');
    }
    if (pj is Map && pj['total'] != total) problems.add('the total says ${pj['total']}, the rows add up to $total');
    if (pool != null && total > pool) problems.add('paid $total in all, more than the pool of $pool');
    return problems;
  }
}

/// A watcher: see [ProofWords]'s words. One on each official relay.
class ProofWatcher {
  ProofWatcher({
    required this.dataDir,
    required this.chainId,
    required this.contract,
    required this.targets,
    this.linked,
    this.localForTests = false,
    Future<Map<String, dynamic>?> Function(Uri url)? fetch,
    DateTime Function()? now,
    Random? random,
    this.look = lookFor,
    this.elapsedForTests,
  }) : _fetchWith = fetch,
       _now = now ?? DateTime.now,
       _random = random ?? Random.secure();

  /// How long one look may take in all ([lookFor]; shorter in tests).
  final Duration look;

  /// Override elapsed time for the backoff decision alone. The actual request timeout
  /// and the deadline for the whole round always run against real time.
  final Duration Function(String relay)? elapsedForTests;

  final Directory dataDir;
  final int chainId;
  final String contract;

  /// The relays to look at: every claimed relay, by name and host (the keeper's `GET /rewards`).
  final Future<List<({String relay, String host})>?> Function() targets;

  /// Whether a relay of this name is linked to this one now (federation.dart's linkedTo).
  final bool Function(String relay)? linked;
  final bool localForTests;
  final Future<Map<String, dynamic>?> Function(Uri url)? _fetchWith;
  final DateTime Function() _now;
  final Random _random;

  static const every = Rewards.probeEvery;

  /// The most relays looked at, and how many at once; days kept.
  static const mostTargets = 4096, atOnce = 16, keepDays = 40;

  late List<int> _key;
  late final String address = Secp256k1.addressOfScalar(_key);
  late final List<int> _domain = ProofWords.domain(chainId: chainId, contract: contract);
  int _day = -1;
  final Map<String, Observation> _today = {};

  /// Every relay [targets] has listed, by name: its host and the day it was last listed. A relay is looked at for
  /// [rememberDays] after it was last listed, so one the list leaves out goes on being looked at, and a day it was seen
  /// up but has no payout row shows ([ProofCheck.day]).
  final Map<String, ({String host, int listed})> _known = {};
  static const rememberDays = 40;
  Timer? _timer;
  bool _ticking = false;

  Directory get _dir => Directory('${dataDir.path}/proofs');
  File get _keyFile => File('${_dir.path}/watcher.key');
  File get _todayFile => File('${_dir.path}/watch-today.json');
  File dayFile(int day) => File('${_dir.path}/watch-${ProofWords.dayName(day)}.json');
  int _dayOf(DateTime at) => at.millisecondsSinceEpoch ~/ Duration.millisecondsPerDay;

  /// Reads (or makes, the first time) this watcher's key, and today's counts; looks every [every] from then on.
  void start({bool timer = true}) {
    _dir.createSync(recursive: true);
    if (chainId == ProofWords.chain && (!_keyFile.existsSync() || contract.toLowerCase() != ProofWords.contract)) {
      throw StateError('Restore this watcher’s existing key and mainnet deployment before starting');
    }
    if (_keyFile.existsSync()) {
      _key = Eip712.unhex(_keyFile.readAsStringSync().trim());
    } else {
      // Any 32 bytes below the curve's order; a key that isn't one (odds 2^-128) is made again.
      while (true) {
        final k = [for (var i = 0; i < 32; i++) _random.nextInt(256)];
        try {
          Secp256k1.addressOfScalar(k);
          if (k.any((b) => b != 0) && k.first < 0xff) {
            _key = k;
            break;
          }
        } catch (_) {}
      }
      // Made empty and closed to all but this user before the key goes in; where that can't be done, no watcher.
      final tmp = File('${_keyFile.path}.tmp')..writeAsStringSync('');
      if (!Platform.isWindows) {
        final chmod = Process.runSync('chmod', ['600', tmp.path]);
        if (chmod.exitCode != 0 || tmp.statSync().mode & 0x3f != 0) {
          tmp.deleteSync();
          throw StateError('proofs: watcher.key could not be made readable by this user alone');
        }
      }
      tmp.writeAsStringSync(Eip712.hex0x(_key).substring(2), flush: true);
      tmp.renameSync(_keyFile.path);
    }
    if (_key.length != 32) throw StateError('proofs: watcher.key is not a key');
    try {
      final j = jsonDecode(_todayFile.readAsStringSync()) as Map;
      _day = j['n'] as int;
      for (final r in j['leaves'] as List) {
        final o = Observation.from(r);
        if (o != null) _today[o.relay] = o;
      }
      for (final e in ((j['known'] as Map?) ?? const {}).entries) {
        final v = e.value;
        if (e.key is String && v is Map && v['host'] is String && v['listed'] is int) _known[e.key as String] = (host: v['host'] as String, listed: v['listed'] as int);
      }
    } catch (_) {}
    if (timer) _timer = Timer.periodic(every, (_) => unawaited(tick()));
  }

  void stop() {
    _timer?.cancel();
    _save();
  }

  /// Bytes passed to or taken from the relay named [relay] over its link to this one (federation.dart).
  void carried(String relay, int bytes) {
    _roll();
    final o = _today[relay];
    if (o != null) o.carried += bytes;
  }

  void _roll() {
    final d = _dayOf(_now());
    if (d == _day) return;
    if (_day >= 0 && _today.isNotEmpty && (chainId != ProofWords.chain || _day >= ProofWords.firstDay)) seal(_day);
    _day = d;
    _today.clear();
    _save();
  }

  /// Signs and keeps [day]'s counts: its leaves in rising order of relay, their root, and the signature.
  WatcherDay seal(int day) {
    if (chainId == ProofWords.chain && day < ProofWords.firstDay) throw StateError('Cannot reseal an imported day');
    final leaves = (_today.values.toList()..sort((a, b) => a.relay.compareTo(b.relay)));
    final w = WatcherDay(day: day, watcher: address, root: const [], sig: const [], leaves: leaves);
    final root = ProofWords.root(w.hashes);
    final sig = Secp256k1.signDigest(_key, ProofWords.dayRootDigest(_domain, day, address, root, leaves.length));
    final sealed = WatcherDay(day: day, watcher: address, root: root, sig: sig, leaves: leaves);
    try {
      final f = dayFile(day);
      File('${f.path}.tmp')
        ..writeAsStringSync(jsonEncode(sealed.toJson()))
        ..renameSync(f.path);
      final cut = ProofWords.dayName(day - keepDays);
      for (final e in _dir.listSync()) {
        final name = e.uri.pathSegments.last;
        if (name.startsWith('watch-2') && name.compareTo('watch-$cut') < 0 &&
            (chainId != ProofWords.chain || name.compareTo('watch-${ProofWords.dayName(ProofWords.firstDay)}') >= 0)) e.deleteSync();
      }
    } catch (_) {}
    return sealed;
  }

  void _save() {
    try {
      final tmp = File('${_todayFile.path}.tmp')..writeAsStringSync(jsonEncode({
          'n': _day,
          'leaves': [for (final o in _today.values) o.toJson()],
          'known': {for (final e in _known.entries) e.key: {'host': e.value.host, 'listed': e.value.listed}},
        }));
      tmp.renameSync(_todayFile.path);
    } catch (_) {}
  }

  /// How long one look may take in all, and one round of looks: a round that runs out of time leaves the rest for the
  /// next (in another order), so a relay that answers slowly, or a byte at a time, holds up one look and no more.
  static const lookFor = Duration(seconds: 30), roundFor = Duration(minutes: 8);

  /// A relay whose look took more than a sixth of [look] (5 s; a /reward is answered in well under one) is slow: it is
  /// left out of the next 1, 2, 4 … rounds, at most [mostSkipped] (six hours), until a look at it is quick again. So
  /// relays made to answer slowly, however many, take a few looks a round between them and can't crowd the rest out
  /// (second security review of 2026-12-13). Skipped rounds are not looks: they count neither for it nor against it.
  static const mostSkipped = 36;
  final Map<String, ({int slow, int until})> _slow = {};
  int _round = 0;
  Duration get _slowAfter => look ~/ 6;

  /// Looks at every claimed relay once, as far as [roundFor] allows.
  Future<void> tick() async {
    if (_ticking) return;
    _ticking = true;
    final clock = Stopwatch()..start();
    try {
      _roll();
      List<({String relay, String host})>? list;
      try {
        list = await targets().then<List<({String relay, String host})>?>((l) => l).timeout(look, onTimeout: () => null);
      } catch (_) {}
      final today = _dayOf(_now());
      if (list != null) {
        for (final t in list.take(mostTargets)) {
          if (Observation._name.hasMatch(t.relay)) _known[t.relay] = (host: t.host, listed: today);
        }
      }
      _known.removeWhere((_, k) => k.listed + rememberDays < today);
      _round++;
      _slow.removeWhere((r, _) => !_known.containsKey(r));
      final round = [
        for (final e in _known.entries)
          if ((_slow[e.key]?.until ?? 0) <= _round) (relay: e.key, host: e.value.host),
      ]..shuffle(_random);
      if (round.length > mostTargets) round.removeRange(mostTargets, round.length);
      var next = 0;
      Future<void> worker() async {
        while (next < round.length && clock.elapsed < roundFor) {
          final t = round[next++];
          if (!Observation._name.hasMatch(t.relay)) continue;
          final took = Stopwatch()..start();
          final ok = await _ask(t.host, t.relay);
          if ((elapsedForTests?.call(t.relay) ?? took.elapsed) > _slowAfter) {
            final n = (_slow[t.relay]?.slow ?? 0) + 1;
            _slow[t.relay] = (slow: n, until: _round + 1 + min(1 << min(n - 1, 10), mostSkipped));
          } else {
            _slow.remove(t.relay);
          }
          _roll();
          final o = _today[t.relay] ??= Observation(relay: t.relay);
          if (o.looks >= 0xffff) continue;
          o.looks++;
          if (ok) o.up++;
          if (linked?.call(t.relay) ?? false) o.linked++;
        }
      }

      // Each look ends within [look]; this is only a backstop.
      await Future.wait([for (var i = 0; i < atOnce; i++) worker()]).timeout(roundFor + look * 2, onTimeout: () => const []);
      _save();
    } finally {
      _ticking = false;
    }
  }

  /// The day as served: `GET /proofs/watch/<day>`, where it is sealed.
  Map<String, Object?>? served(String day) {
    try {
      return (jsonDecode(dayFile(ProofWords.dayNumber(day)).readAsStringSync()) as Map).cast<String, Object?>();
    } catch (_) {
      return null;
    }
  }

  Future<bool> _ask(String host, String relay) async {
    final name = host.split(':').first;
    final local = localForTests && (name == '127.0.0.1' || name == 'localhost');
    final c = [for (var i = 0; i < 16; i++) _random.nextInt(256)].map((b) => b.toRadixString(16).padLeft(2, '0')).join();
    final j = await (_fetchWith ?? (Uri u) => ProofFetch.get(u, localForTests: localForTests, within: look))(
      Uri.parse('${local ? 'http' : 'https'}://$host/reward?c=$c'),
    ).then<Map<String, dynamic>?>((j) => j).timeout(look, onTimeout: () => null).catchError((Object _) => null);
    return j != null && j['relay'] == relay && RewardCard.check(j, c);
  }
}

/// A GET of a small JSON answer, only ever over https to a public address (rewards.dart's own rule, audit of
/// 2026-12-11, L17), never following a redirect.
class ProofFetch {
  /// The whole of a GET, from the name's lookup to the last byte, ends within [within] ([ProofWatcher.lookFor]).
  static Future<Map<String, dynamic>?> get(Uri url, {bool localForTests = false, int most = 4096, Duration within = ProofWatcher.lookFor}) async {
    if (url.scheme != 'https' && !localForTests) return null;
    final http = HttpClient()
      ..connectionTimeout = const Duration(seconds: 10)
      ..findProxy = ((_) => 'DIRECT')
      ..connectionFactory = (uri, proxyHost, proxyPort) async {
        final literal = InternetAddress.tryParse(uri.host);
        final all = literal != null ? [literal] : await InternetAddress.lookup(uri.host).timeout(const Duration(seconds: 10));
        if (all.isEmpty || !all.every((a) => Rewards.publicAddress(a) || (localForTests && a.isLoopback))) throw const SocketException('not a public address');
        final task = await Socket.startConnect(all.first, uri.port);
        if (uri.scheme != 'https') return task;
        return ConnectionTask.fromSocket(task.socket.then((plain) => SecureSocket.secure(plain, host: uri.host)), task.cancel);
      };
    Future<Map<String, dynamic>?> whole() async {
      final req = await http.getUrl(url);
      req.followRedirects = false;
      final res = await req.close();
      if (res.statusCode != 200) return null;
      final read = <int>[];
      await for (final piece in res) {
        read.addAll(piece);
        if (read.length > most) return null;
      }
      return (jsonDecode(utf8.decode(read)) as Map).cast<String, dynamic>();
    }

    try {
      return await whole().timeout(within, onTimeout: () => null);
    } catch (_) {
      return null;
    } finally {
      http.close(force: true);
    }
  }
}

/// The keeper: see [ProofWords]'s words. Only on the relay that pays relay rewards.
class ProofKeeper {
  ProofKeeper({
    required this.dataDir,
    required this.chainId,
    required this.contract,
    required this.watcherHosts,
    required this.read,
    required this.receipt,
    required this.payer,
    this.own,
    this.localForTests = false,
    this.say,
    Future<Map<String, dynamic>?> Function(Uri url)? fetch,
    DateTime Function()? now,
  }) : _fetchWith = fetch,
       _now = now ?? DateTime.now;

  final Directory dataDir;
  final int chainId;
  final String contract;

  /// Where each watcher answers (`host` or `host:port`), this relay's own among them or not: its own is [own].
  final List<String> watcherHosts;

  /// One word of an `eth_call` to the contract, and a transaction's receipt (1 went through, 0 reverted).
  final Future<BigInt?> Function(String to, List<int> data) read;
  final Future<int?> Function(String tx) receipt;

  /// The payer key, which the contract names its keeper.
  final StardustSend payer;
  final ProofWatcher? own;
  final bool localForTests;
  final void Function(String words)? say;
  final Future<Map<String, dynamic>?> Function(Uri url)? _fetchWith;
  final DateTime Function() _now;

  /// How long after a day ends watchers are first asked, and how long a watcher that doesn't answer is waited for.
  static const grace = Duration(minutes: 20), waitFor = Duration(hours: 3);

  /// RelayProofs.sol's `LATE_DAYS`: a day not posted by then never is.
  static const lateDays = 7;

  /// The gas a day's post is given: about 60,000 and 25,000 a watcher (forge's gas report, with room; Monad bills the
  /// limit).
  static int gasFor(int watchers) => 120000 + 30000 * watchers;

  late final List<int> domain = ProofWords.domain(chainId: chainId, contract: contract);
  final Map<String, ({Map<String, int> seen, int quorum, List<WatcherDay> watchers})> _gathered = {};
  Timer? _timer;
  bool _ticking = false;

  Directory get _dir => Directory('${dataDir.path}/proofs');
  File _dayFile(String day) => File('${_dir.path}/day-$day.json');

  void start({bool timer = true}) {
    _dir.createSync(recursive: true);
    if (timer) _timer = Timer.periodic(const Duration(minutes: 5), (_) => unawaited(tick()));
  }

  void stop() => _timer?.cancel();

  /// Check the cutover floor, completed local accounting and the on-chain
  /// posting floor before any rewards are credited. Missing RPCs defer payment.
  Future<bool?> settled(String day) async {
    final n = ProofWords.dayNumber(day);
    if (chainId != ProofWords.chain || contract.toLowerCase() != ProofWords.contract) return null;
    if (n < ProofWords.firstDay) return true;
    if (_dayFile(day).existsSync()) {
      final j = dayOf(day);
      return j != null && ProofWords.verificationDomain(j, n) != null ? true : null;
    }
    final last = await read(contract, ProofWords.call('lastDay()', const []));
    if (last == null || last < BigInt.from(ProofWords.firstDay - 1)) return null;
    return last >= BigInt.from(n);
  }

  /// How many of the day's watchers saw each relay up, and the chain's quorum: null until every watcher answered (or
  /// [waitFor] passed) and the chain could be read. Rewards waits for it before it pays the day.
  Future<({Map<String, int> seen, int quorum})?> seenOf(String day) async {
    if (chainId == ProofWords.chain && ProofWords.dayNumber(day) < ProofWords.firstDay) return null;
    final had = _gathered[day];
    if (had != null) return (seen: had.seen, quorum: had.quorum);
    final n = ProofWords.dayNumber(day);
    final end = DateTime.fromMillisecondsSinceEpoch((n + 1) * Duration.millisecondsPerDay, isUtc: true);
    final now = _now();
    if (now.isBefore(end.add(grace))) return null;
    final q = await read(contract, ProofWords.quorumCall());
    if (q == null || q < BigInt.two) return null;
    final got = <String, WatcherDay>{};
    var missing = 0;
    Future<void> take(Object? j, String? host) async {
      final w = ProofCheck.watcherDay(j, n, domain);
      if (w == null) {
        missing++;
        return;
      }
      final active = await read(contract, ProofWords.activeOnCall(w.watcher, n));
      if (active == null) {
        missing++;
        return;
      }
      if (active != BigInt.one) return say?.call('proofs: ${host ?? 'this relay'} signs as ${w.watcher}, which the contract does not name a watcher on $day');
      w.host = host;
      got[w.watcher] = w;
    }

    if (own != null) await take(own!.served(day), null);
    for (final host in watcherHosts) {
      final name = host.split(':').first;
      final local = localForTests && (name == '127.0.0.1' || name == 'localhost');
      await take(await (_fetchWith ?? (Uri u) => ProofFetch.get(u, localForTests: localForTests, most: 4 << 20, within: const Duration(seconds: 60)))(Uri.parse('${local ? 'http' : 'https'}://$host/proofs/watch/$day')), host);
    }
    if (missing > 0 && now.isBefore(end.add(waitFor))) return null;
    if (chainId == ProofWords.chain && BigInt.from(got.length) < q) return null;
    final watchers = got.values.toList()..sort((a, b) => a.watcher.compareTo(b.watcher));
    final g = (seen: ProofCheck.seen(watchers), quorum: q.toInt(), watchers: watchers.take(64).toList());
    _gathered[day] = g;
    return (seen: g.seen, quorum: g.quorum);
  }

  /// The day [day] was paid ([Rewards]): the payouts are made into leaves, the day kept and served, and posted.
  void closed(String day, List<Payout> rows) {
    if (chainId == ProofWords.chain && (ProofWords.dayNumber(day) < ProofWords.firstDay || _dayFile(day).existsSync())) {
      throw StateError('Proof day already accounted for');
    }
    final g = _gathered[day];
    final n = ProofWords.dayNumber(day);
    final sorted = rows.toList()..sort((a, b) => a.relay.compareTo(b.relay));
    final root = ProofWords.root([for (final p in sorted) ProofWords.payoutLeaf(n, p)]);
    final total = sorted.fold<int>(0, (a, p) => a + p.amount);
    final watchers = g?.watchers ?? const <WatcherDay>[];
    final j = {
      'day': day,
      'n': n,
      'chain': chainId,
      'contract': contract,
      'quorum': g?.quorum,
      'watchersRoot': Eip712.hex0x(ProofCheck.watchersRoot(watchers)),
      'watchers': [for (final w in watchers) w.toJson()],
      'payouts': {'root': Eip712.hex0x(root), 'total': total, 'rows': [for (final p in sorted) p.toJson()]},
      'txs': <Object>[],
      'posted': false,
    };
    _write(day, j);
    _gathered.remove(day);
    unawaited(tick());
  }

  void _write(String day, Map j) {
    try {
      _dir.createSync(recursive: true);
      File('${_dayFile(day).path}.tmp')
        ..writeAsStringSync(jsonEncode(j))
        ..renameSync(_dayFile(day).path);
    } catch (_) {}
  }

  Map<String, Object?>? dayOf(String day) {
    try {
      return (jsonDecode(_dayFile(day).readAsStringSync()) as Map).cast<String, Object?>();
    } catch (_) {
      return null;
    }
  }

  /// The days kept, newest first.
  List<String> days() {
    try {
      return [
        for (final e in _dir.listSync())
          if (RegExp(r'^day-(\d{4}-\d\d-\d\d)\.json$').firstMatch(e.uri.pathSegments.last) case final m?) m.group(1)!,
      ]..sort((a, b) => b.compareTo(a));
    } catch (_) {
      return const [];
    }
  }

  /// Posts the oldest day not yet on the chain (days go on in order), or reads how the last post went.
  Future<void> tick() async {
    if (_ticking) return;
    _ticking = true;
    try {
      final today = _now().millisecondsSinceEpoch ~/ Duration.millisecondsPerDay;
      for (final day in days().reversed) {
        final j = dayOf(day);
        if (j == null || j['posted'] == true || j['gaveUp'] == true) continue;
        if (chainId == ProofWords.chain) {
          final number = ProofWords.dayNumber(day);
          if (number < ProofWords.firstDay) continue;
          if (ProofWords.verificationDomain(j, number) == null) {
            say?.call('proofs: mismatched day or deployment for $day, posting stopped');
            return;
          }
        }
        final n = j['n'] as int;
        if (n + lateDays < today) {
          j['gaveUp'] = true;
          _write(day, j);
          say?.call('proofs: $day was never posted and is now too old to be');
          continue;
        }
        final ours = Eip712.unhex((j['payouts'] as Map)['root'] as String);
        final onChain = await read(contract, ProofWords.payoutRootCall(n));
        if (onChain == null) return;
        if (onChain != BigInt.zero) {
          if (Eip712.hex0x(ProofWords.word(onChain)) == Eip712.hex0x(ours)) {
            j['posted'] = true;
          } else {
            j['gaveUp'] = true;
            say?.call('proofs: $day on the chain holds another payouts\' root than this relay kept');
          }
          _write(day, j);
          continue;
        }
        if (chainId == ProofWords.chain) {
          // A day with no rows has a zero payout root. Don't pay gas again
          // if the previous send landed but its receipt was lost on restart.
          final last = await read(contract, ProofWords.call('lastDay()', const []));
          if (last == null || last < BigInt.from(ProofWords.firstDay - 1)) return;
          if (last >= BigInt.from(n)) {
            final root = await read(contract, ProofWords.watchersRootCall(n));
            if (root == null) return;
            if (root != BigInt.zero && Eip712.hex0x(ProofWords.word(root)) == j['watchersRoot'] && ours.every((b) => b == 0)) {
              j['posted'] = true;
              _write(day, j);
              continue;
            }
            say?.call('proofs: posting stopped at $day, check the on-chain record');
            return;
          }
        }
        // Sent before: posted where any of its sends went through (a receipt is the chain's word; a read of the root
        // may come from an RPC behind the others, and a day that paid nothing has no root to read). Only a send that
        // reverted counts against the day.
        final txs = [for (final t in (j['txs'] as List? ?? const [])) if (t is Map) t.cast<String, Object?>()];
        var waiting = false;
        for (final t in txs) {
          if (t['r'] != null) continue;
          final r = await receipt(t['tx'] as String);
          if (r == 1) {
            j['posted'] = true;
            break;
          }
          if (r == 0) {
            t['r'] = 0;
          } else if (_now().millisecondsSinceEpoch - (t['at'] as int? ?? 0) < const Duration(minutes: 10).inMilliseconds) {
            waiting = true;
          }
        }
        j['txs'] = txs;
        if (j['posted'] == true) {
          _write(day, j);
          continue;
        }
        if (waiting) {
          _write(day, j);
          return;
        }
        final reverted = txs.where((t) => t['r'] == 0).length;
        if (reverted >= 5) {
          j['gaveUp'] = true;
          _write(day, j);
          say?.call('proofs: posting $day reverted five times');
          continue;
        }
        // Gathered again against the watchers and quorum as the chain has them now: one removed since (a key found
        // taken) is left out, and named in the day as dropped. Where too few are left for a day that paid, the day
        // waits (the quorum may come down); it is never sent to revert.
        final p = j['payouts'] as Map;
        final total = p['total'] as int;
        final had = [for (final w in j['watchers'] as List) ?ProofCheck.watcherDay(w, n, domain)];
        final watchers = <WatcherDay>[];
        final dropped = <String>[];
        for (final w in had) {
          final active = await read(contract, ProofWords.activeOnCall(w.watcher, n));
          if (active == null) return;
          active == BigInt.one ? watchers.add(w) : dropped.add(w.watcher);
        }
        final q = await read(contract, ProofWords.quorumCall());
        if (q == null) return;
        if (dropped.isNotEmpty) {
          j['watchers'] = [for (final w in watchers) w.toJson()];
          j['watchersRoot'] = Eip712.hex0x(ProofCheck.watchersRoot(watchers));
          j['dropped'] = [...(j['dropped'] as List? ?? const []), ...dropped];
          say?.call('proofs: $day leaves out ${dropped.join(', ')}, no longer watchers');
        }
        if (total > 0 && BigInt.from(watchers.length) < q) {
          final why = '${watchers.length} watchers left for $day, fewer than the quorum of $q';
          if (j['blocked'] != why) say?.call('proofs: $why; it waits');
          j['blocked'] = why;
          _write(day, j);
          return;
        }
        j.remove('blocked');
        final data = ProofWords.postDayCall(n, watchers, ours, (p['rows'] as List).length, total);
        final sent = await payer.send(contract, data, gasFor(watchers.length));
        if (sent != null) txs.add({'tx': sent, 'at': _now().millisecondsSinceEpoch, 'r': null});
        j['txs'] = txs;
        _write(day, j);
        return; // one day at a time, in order
      }
    } finally {
      _ticking = false;
    }
  }
}

/// `/proofs` on a relay: a watcher's own days, and on the keeper the posted days.
class Proofs {
  Proofs({this.watcher, this.keeper});
  final ProofWatcher? watcher;
  final ProofKeeper? keeper;

  static final _day = RegExp(r'^\d{4}-\d\d-\d\d$');

  Future<void> handle(HttpRequest r, List<String> segments) async {
    Future<void> answer(int status, Object? body) async {
      r.response
        ..statusCode = status
        ..headers.contentType = ContentType.json
        ..headers.set('cache-control', 'no-store')
        ..headers.set('access-control-allow-origin', '*')
        ..write(jsonEncode(body));
      await r.response.close();
    }

    if (r.method != 'GET') return answer(HttpStatus.methodNotAllowed, {'err': 'No.'});
    final w = watcher, k = keeper;
    if (segments.length == 1) {
      return answer(HttpStatus.ok, {
        if (w != null) 'watcher': w.address,
        if (k != null) ...{'contract': k.contract, 'chain': k.chainId, 'days': k.days()},
        if (k == null && w != null) ...{'contract': w.contract, 'chain': w.chainId},
      });
    }
    if (segments.length == 3 && segments[1] == 'watch' && w != null && _day.hasMatch(segments[2])) {
      final j = w.served(segments[2]);
      return j == null ? answer(HttpStatus.notFound, {'err': 'Not sealed.'}) : answer(HttpStatus.ok, j);
    }
    if (segments.length == 2 && k != null && _day.hasMatch(segments[1])) {
      final j = k.dayOf(segments[1]);
      return j == null ? answer(HttpStatus.notFound, {'err': 'No such day.'}) : answer(HttpStatus.ok, j);
    }
    return answer(HttpStatus.notFound, {'err': 'No.'});
  }
}

/// The settings (deploy/relay.env.example): `GHOST_PROOFS_CONTRACT` (RelayProofs' address), `GHOST_PROOFS_CHAIN`
/// (143, Monad mainnet); `GHOST_PROOFS_WATCH=1` makes this relay a watcher, looking at the relays
/// claimed at `GHOST_PROOFS_LIST` (https://deepspaceshipping.co/rewards unless set); `GHOST_PROOFS=1` on the relay that
/// pays rewards makes it the keeper, asking the watchers at `GHOST_PROOFS_WATCHERS` (hosts, by commas).
class ProofsConfig {
  ProofsConfig({required this.contract, required this.chainId, required this.watch, required this.keep, required this.list, required this.watchers});
  final String contract;
  final int chainId;
  final bool watch, keep;
  final Uri list;
  final List<String> watchers;

  static ProofsConfig? from(Map<String, String> env) {
    final contract = (env['GHOST_PROOFS_CONTRACT'] ?? '').trim().toLowerCase();
    final watch = env['GHOST_PROOFS_WATCH'] == '1', keep = env['GHOST_PROOFS'] == '1';
    final chainId = int.tryParse((env['GHOST_PROOFS_CHAIN'] ?? '143').trim());
    if (chainId != ProofWords.chain || contract != ProofWords.contract || (!watch && !keep)) return null;
    final list = Uri.tryParse((env['GHOST_PROOFS_LIST'] ?? '').trim().isEmpty ? 'https://deepspaceshipping.co/rewards' : env['GHOST_PROOFS_LIST']!.trim());
    if (list == null || list.scheme != 'https') return null;
    return ProofsConfig(
      contract: contract,
      chainId: ProofWords.chain,
      watch: watch,
      keep: keep,
      list: list,
      watchers: [
        for (final h in (env['GHOST_PROOFS_WATCHERS'] ?? '').split(','))
          if (RegExp(r'^[a-z0-9.-]+(:[0-9]{1,5})?$').hasMatch(h.trim().toLowerCase())) h.trim().toLowerCase(),
      ],
    );
  }

  /// The claimed relays as the keeper's `GET /rewards` lists them.
  static List<({String relay, String host})>? targetsFrom(Map<String, dynamic>? j) {
    final rs = j?['relays'];
    if (rs is! List) return null;
    return [
      for (final r in rs)
        if (r is Map && r['relay'] is String && r['host'] is String) (relay: r['relay'] as String, host: r['host'] as String),
    ];
  }
}
