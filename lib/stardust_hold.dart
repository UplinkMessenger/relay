/// Tips on messages and paid first messages (GMFB-161; the app's docs/payments/tips-and-pay-to-dm.md), on Stardust v2.
///
/// Matt's choices, 2026-12-12: the relay holds a stranger's Stardust until it is answered ("Relay now"), back to them
/// after 7 days unanswered ("Refund after 7 days"), and Uplink takes 5% like CirclePass ("5% fee like CirclePass").
///
/// Both are a send to this relay's **hold wallet**: the person's wallet signs a `Transfer` to it, as for any send
/// (stardust_v2.dart submits it, the payer paying the gas), and once that is final the hold wallet pays it on with an
/// ordinary ERC-20 `transfer`, its own key paying the gas:
///
/// - **a tip** at once: 95% to the message's author, 5% to the treasury. Its receipt is kept a year, by a hash of the
///   message (never its words), so a reader's app can count only tips that were paid (`GET /stardust/tips?id=`).
/// - **a paid first message** is held. Its receiver answering it (a reply, or accepting the request) gives it back to
///   the wallet that paid, whole; blocking it or marking it spam gives it to the receiver, less the 5%; nothing said in
///   [StardustHoldConfig.refundAfter], back to the payer.
///
/// A receiver with no wallet linked yet is paid once they link one. Every payment out is signed, and its hash written
/// down, before it is sent; until it lands the same signed transaction is sent again, never a new one, so its one
/// nonce pays it at most once, and nothing else is signed meanwhile. One with no receipt an hour on is left for a
/// person to look at ([stuck]); one the chain reverted is signed afresh at most [maxTries] times, further apart each
/// time. The watcher in stardust_v2.dart checks each transfer out of the hold wallet against what was written down here
/// ([paid]); any other stops Stardust as a spend this relay never made does. While Stardust is stopped ([paused])
/// nothing is paid out. (Security review of 2026-12-13: H1, M1, M2, L1–L3.)
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'eip712.dart';
import 'keccak.dart';
import 'secp256k1.dart';
import 'stardust_hold_store.dart';
import 'stardust_v2.dart';

class StardustHoldConfig {
  StardustHoldConfig({
    required this.holdKey,
    required String treasury,
    this.recoveryDir,
    this.feeBps = 500,
    this.refundAfter = const Duration(days: 7),
    this.tipMin = 1,
    this.tipMax = 1000,
    this.dmMin = 5,
    this.dmMax = 1000,
    this.tipsADay = 100,
    this.tipSoulsADay = 5000,
    this.dmsADay = 20,
    this.transferGas = 100000,
    this.stuckAfter = const Duration(hours: 1),
  }) : treasury = treasury.toLowerCase();

  /// The hold wallet's key (never logged or said), and where the fee goes.
  final List<int> holdKey;
  final String treasury;

  /// Optional separate directory (e.g. on another volume) for private emergency recovery records when the primary
  /// data directory cannot be written (`GHOST_STARDUST_HOLD_RECOVERY_DIR`).
  final String? recoveryDir;

  /// Uplink's share of a tip and of a kept first message, in hundredths of a percent (CirclePass's 5%).
  final int feeBps;

  /// How long a paid first message waits for its answer before it goes back.
  final Duration refundAfter;

  /// A tip's least and most, a first message's price's least and most, whole Stardust.
  final int tipMin, tipMax, dmMin, dmMax;

  /// What one person may tip in a day (how many, how much), and how many first messages they may pay for.
  final int tipsADay, tipSoulsADay, dmsADay;

  /// The gas given an ERC-20 transfer, and how long one is waited for before it is left to a person.
  final int transferGas;
  final Duration stuckAfter;

  late final String address = Secp256k1.addressOfScalar(holdKey);

  /// From the environment: `GHOST_STARDUST_HOLD_KEY_FILE` and `GHOST_STARDUST_TREASURY`, with v2 on. Null (tips and
  /// paid first messages off) where either is missing or bad, or the key is the payer's, the signer's, the treasury's
  /// or that of any other `*_KEY_FILE` the relay is given (the names registrar's, the guardian's, a proofs watcher's):
  /// one key, one job.
  static StardustHoldConfig? from(Map<String, String> env, StardustV2Config? v2) {
    if (v2 == null) return null;
    final keyFile = (env['GHOST_STARDUST_HOLD_KEY_FILE'] ?? '').trim();
    final treasury = (env['GHOST_STARDUST_TREASURY'] ?? '').trim();
    if (keyFile.isEmpty || !Eip712.isAddress(treasury)) return null;
    List<int> key;
    try {
      key = Eip712.unhex(File(keyFile).readAsStringSync().trim());
      if (key.length != 32) return null;
    } catch (_) {
      return null;
    }
    final address = Secp256k1.addressOfScalar(key);
    if (address == v2.payer || address == Secp256k1.addressOfScalar(v2.signerKey) || address == treasury.toLowerCase()) return null;
    for (final e in env.entries) {
      if (e.key == 'GHOST_STARDUST_HOLD_KEY_FILE' || !e.key.endsWith('_KEY_FILE') || e.value.trim().isEmpty) continue;
      try {
        final other = Eip712.unhex(File(e.value.trim()).readAsStringSync().trim());
        if (other.length == 32 && Secp256k1.addressOfScalar(other) == address) return null;
      } catch (_) {
        // Not a key of this kind (a push certificate, say): nothing to compare.
      }
    }
    final recoveryDir = (env['GHOST_STARDUST_HOLD_RECOVERY_DIR'] ?? '').trim();
    return StardustHoldConfig(holdKey: key, treasury: treasury, recoveryDir: recoveryDir.isEmpty ? null : recoveryDir);
  }
}

class StardustHold implements StardustKinds, HoldWatch {
  StardustHold({
    required this.config,
    required this.chain,
    required this.sender,
    required String token,
    required this.walletOf,
    required this.holdsAName,
    this.usernameOf,
    this.dataDir,
    Directory? recoveryDir,
    StardustHoldStore? store,
    this.say,
    this.tell,
    this.paused,
    void Function(String line)? log,
    DateTime Function()? now,
    Random? random,
  }) : _now = now ?? DateTime.now,
       _random = random ?? Random.secure(),
       _logSink = log,
       _store = store ?? StardustHoldStore(dataDir: dataDir, recoveryDir: recoveryDir ?? (config.recoveryDir == null ? null : Directory(config.recoveryDir!))),
       token = token.toLowerCase();

  final StardustHoldConfig config;
  final StardustV2Chain chain;

  /// What signs and sends from the hold wallet (a PayerKey with [StardustHoldConfig.holdKey]).
  final HoldSend sender;

  /// Whether Stardust v2 is stopped (stardust_v2.dart's `stopped`): nothing is paid out while it is.
  final bool Function()? paused;
  final String token;
  final String? Function(String id) walletOf;
  final bool Function(String id) holdsAName;
  final String? Function(String id)? usernameOf;
  final Directory? dataDir;

  /// Says [what] to every device of [id] here, and [id]'s Stardust again (handles.dart).
  final void Function(String id, Map<String, Object?> what)? say;
  final void Function(String id)? tell;

  final DateTime Function() _now;
  final Random _random;
  final void Function(String line)? _logSink;
  final StardustHoldStore _store;

  static final BigInt unit = StardustV2.unit;
  static final _hex64 = RegExp(r'^[0-9a-f]{64}$');

  /// How long a tip's receipt is kept, and a first message's after it ended.
  static const tipKept = Duration(days: 365), dmKept = Duration(days: 30);

  /// The ERC-20 call that pays out.
  static final List<int> transferSelector = keccak256(utf8.encode('transfer(address,uint256)')).sublist(0, 4);

  // Kept split on disk: active DMs, payouts, and pending tip receipt outbox in stardust_hold.json; historical tip
  // receipts in stardust_hold_tips.jsonl; DM prices in stardust_hold_prices.json.
  final Map<String, Map<String, Object?>> _tipsById = {};
  final Map<String, Map<String, Object?>> _pendingTips = {};
  final Map<String, List<Map<String, Object?>>> _recentTipsBySender = {};
  final Map<String, Map<String, Object?>> _dms = {};
  final Map<String, Map<String, Object?>> _payouts = {};
  final Map<String, Set<String>> _payoutKeysByTx = {};
  final Map<String, int> _prices = {};
  bool _loaded = false, _broken = false;

  /// The last active-state save failed (the disk full, say): nothing is signed or sent until one succeeds, so no
  /// payment goes out whose hash isn't on disk.
  bool _unsaved = false;

  /// Pending persistence flags for expired cleanup, prices, tips, and legacy single-file migration.
  bool _stateDirty = false;
  bool _pricesUnsaved = false;
  bool _tipsDirty = false;
  bool _tipsSaveLogged = false;
  bool _legacyTipsInState = false;
  bool _legacyPricesInState = false;

  /// Payments that came in while the hold couldn't book them ([done] while [_broken]): written to the private
  /// emergency recovery journal (`stardust_hold_unbooked.jsonl`) for a person, and counted in [info].
  int _unbooked = 0;

  /// Emergency recovery channel failure state (when no private recovery target could be written durably).
  bool _recoveryFailed = false;
  int _recoveryFailures = 0;
  String? _lastSavedUnsavedSignature;
  final List<String> _pendingRecoveryLines = [];
  static const maxPendingRecovery = 1000;

  /// How many times a payout the chain reverted is signed afresh, and how long before each next try.
  static const maxTries = 3;
  static const retryAfter = [Duration(minutes: 1), Duration(minutes: 10)];

  /// Storage counters and recovery state, for diagnostics and tests.
  StardustHoldStore get store => _store;

  @override
  String get address => config.address;

  bool get on => !_broken;

  void _log(String line) => (_logSink ?? stderr.writeln)(line);

  void _indexTip(Map<String, Object?> tip, {required int now}) {
    final id = tip['id'] as String;
    _tipsById[id] = tip;
    final from = tip['from'];
    final at = tip['at'];
    if (from is String && at is int && now - at <= Duration.millisecondsPerDay) {
      (_recentTipsBySender[from] ??= []).add(tip);
    }
  }

  void _indexPayout(String key, Map<String, Object?> p) {
    final tx = p['tx'];
    if (tx is String) (_payoutKeysByTx[tx.toLowerCase()] ??= {}).add(key);
    final was = p['was'];
    if (was is List) {
      for (final old in was) {
        if (old is String) (_payoutKeysByTx[old.toLowerCase()] ??= {}).add(key);
      }
    }
  }

  void _deindexPayoutTx(String key, String? tx) {
    if (tx == null) return;
    final lower = tx.toLowerCase();
    final set = _payoutKeysByTx[lower];
    if (set == null) return;
    set.remove(key);
    if (set.isEmpty) _payoutKeysByTx.remove(lower);
  }

  void _deindexPayout(String key, Map<String, Object?> p) {
    _deindexPayoutTx(key, p['tx'] as String?);
    final was = p['was'];
    if (was is List) {
      for (final old in was) {
        if (old is String) _deindexPayoutTx(key, old);
      }
    }
  }

  void load() {
    if (_loaded) return;
    _loaded = true;
    if (dataDir == null) return;
    try {
      final loaded = _store.load();
      final now = _ms;
      _legacyTipsInState = loaded.legacyTipsInState;
      _legacyPricesInState = loaded.legacyPricesInState;

      var droppedExpiredTips = false;
      for (final t in loaded.tips) {
        final id = t['id'];
        final at = t['at'];
        if (id is! String || at is! int) continue;
        if (now - at > tipKept.inMilliseconds) {
          droppedExpiredTips = true;
          continue;
        }
        _indexTip(t, now: now);
      }

      var droppedExpiredState = false;
      for (final t in loaded.pendingTips) {
        final id = t['id'] as String;
        final at = t['at'] as int;
        if (now - at > tipKept.inMilliseconds) {
          droppedExpiredState = true;
          continue;
        }
        if (!_tipsById.containsKey(id)) {
          _indexTip(t, now: now);
        }
        if (!loaded.logTipIds.contains(id)) {
          _pendingTips[id] = t;
        }
      }
      if (droppedExpiredTips || loaded.duplicateTipsInLog || loaded.truncatedTipsTail) {
        _tipsDirty = true;
      }

      loaded.dms.forEach((k, d) {
        final ended = d['ended'];
        if (d['state'] != 'held' && ended is int && now - ended > dmKept.inMilliseconds) {
          droppedExpiredState = true;
          return;
        }
        _dms[k] = d;
      });

      // Left sending by a stop before its transaction was written down (signed, not sent): nothing can have gone,
      // but nothing says so for certain either, so it is left for a person. One written down goes on by itself.
      loaded.payouts.forEach((k, p) {
        final doneAt = p['doneAt'];
        if (p['state'] == 'done' && doneAt is int && now - doneAt > dmKept.inMilliseconds) {
          droppedExpiredState = true;
          return;
        }
        if (p['state'] == 'sending' && p['raw'] == null) {
          p['state'] = 'stuck';
          droppedExpiredState = true;
          _log('stardust hold: payout ${p['key']} was left half sent: look at it by hand (docs/payments/tips-and-pay-to-dm.md, "A payout left for a person")');
        }
        _payouts[k] = p;
        _indexPayout(k, p);
      });

      _prices.addAll(loaded.prices);
      if (droppedExpiredState) _stateDirty = true;

      // Resume any tip receipts interrupted between state snapshot and tips log append, and repair any truncated tail.
      if (_pendingTips.isNotEmpty || loaded.truncatedTipsTail) {
        _flushPendingTips();
      }
    } catch (e) {
      // Paid twice or not at all are both worse than waiting: off until a person puts it right.
      _tipsById.clear();
      _pendingTips.clear();
      _recentTipsBySender.clear();
      _dms.clear();
      _payouts.clear();
      _payoutKeysByTx.clear();
      _prices.clear();
      _broken = true;
      _log('stardust hold: storage could not be read (${safeHoldError(e)}): tips and paid first messages are off');
    }
  }

  /// Writes active monetary state (`dms`, `payouts`, and any unpublished `pendingTips` outbox) to `stardust_hold.json`:
  /// whether it succeeded (never throws; [_unsaved] while it can't be). Legacy `tips` and `prices` are only dropped
  /// from `stardust_hold.json` once safely persisted in their dedicated files.
  bool _saveState() {
    if (_store.stateFile == null || _broken) return true;
    List<Map<String, Object?>>? keepLegacyTips;
    if (_legacyTipsInState) {
      if (_pendingTips.isNotEmpty) {
        // Keep legacy tips in state until state (with new payouts + pendingTips) is committed first.
        keepLegacyTips = [for (final t in _tipsById.values) if (!_pendingTips.containsKey(t['id'])) t];
      } else if (_tipsById.isNotEmpty || _tipsDirty) {
        if (_saveTips()) {
          _legacyTipsInState = false;
        } else {
          keepLegacyTips = _tipsById.values.toList();
        }
      }
    }
    Map<String, int>? keepLegacyPrices;
    if (_legacyPricesInState) {
      if (_prices.isNotEmpty) {
        if (_savePrices()) {
          _legacyPricesInState = false;
        } else {
          keepLegacyPrices = _prices;
        }
      }
    }
    try {
      _store.saveState(
        dms: _dms,
        payouts: _payouts,
        pendingTips: _pendingTips.isEmpty ? null : _pendingTips.values.toList(),
        includeLegacyTips: keepLegacyTips,
        includeLegacyPrices: keepLegacyPrices,
      );
      if (keepLegacyTips == null) _legacyTipsInState = false;
      if (keepLegacyPrices == null) _legacyPricesInState = false;
      _unsaved = false;
      _stateDirty = false;
      _lastSavedUnsavedSignature = null;
      _flushPendingRecovery();
      return true;
    } catch (e) {
      if (!_unsaved) _log('stardust hold: stardust_hold.json could not be written (${safeHoldError(e)}): nothing is paid out until it can be');
      _unsaved = true;
      // What a stop now would lose, written down apart at once (security review): every payout not landed, every
      // first message held, and any unsaved pending tip receipts, to the private emergency recovery file (never logs).
      final openPayouts = [for (final p in _payouts.values) if (p['state'] != 'done') p];
      final heldDms = [for (final d in _dms.values) if (d['state'] == 'held') d];
      final pendingTips = _pendingTips.values.toList();
      final signature = jsonEncode({
        'payouts': openPayouts,
        'dms': heldDms,
        if (pendingTips.isNotEmpty) 'pendingTips': pendingTips,
      });
      if (signature != _lastSavedUnsavedSignature || _recoveryFailed) {
        final ok = _unbookedPayment(
          {
            'unsaved': true,
            'at': _ms,
            'payouts': openPayouts,
            'dms': heldDms,
            if (pendingTips.isNotEmpty) 'pendingTips': pendingTips,
          },
          count: false,
          summary: 'unsaved state (payouts=${openPayouts.length}, dms=${heldDms.length}${pendingTips.isEmpty ? '' : ', pendingTips=${pendingTips.length}'})',
        );
        if (ok) _lastSavedUnsavedSignature = signature;
      }
      return false;
    }
  }

  /// Writes DM prices to `stardust_hold_prices.json` without rewriting tips, DMs, or payouts.
  bool _savePrices() {
    if (_store.pricesFile == null || _broken) return true;
    try {
      _store.savePrices(_prices);
      _pricesUnsaved = false;
      return true;
    } catch (e) {
      if (!_pricesUnsaved) _log('stardust hold: stardust_hold_prices.json could not be written (${safeHoldError(e)})');
      _pricesUnsaved = true;
      return false;
    }
  }

  /// Atomically rewrites `stardust_hold_tips.jsonl` with only current non-expired tips.
  bool _saveTips() {
    if (_store.tipsFile == null || _broken) return true;
    try {
      _store.rewriteTips(_tipsById.values);
      _tipsDirty = false;
      _tipsSaveLogged = false;
      return true;
    } catch (e) {
      if (!_tipsSaveLogged) _log('stardust hold: stardust_hold_tips.jsonl could not be written (${safeHoldError(e)})');
      _tipsSaveLogged = true;
      _tipsDirty = true;
      return false;
    }
  }

  /// Publishes pending tip receipts from the outbox to `stardust_hold_tips.jsonl` (O(1) append in the common case,
  /// atomic rewrite when dirty or migrating legacy tips). Never writes while [_unsaved] is true so a receipt never
  /// lands in the tips log ahead of its payout obligation in `stardust_hold.json`. Published entries are dropped from
  /// `stardust_hold.json` lazily on the next snapshot.
  bool _flushPendingTips() {
    if (_store.tipsFile == null || _broken) {
      _pendingTips.clear();
      return true;
    }
    if (_unsaved) return false;
    if (_tipsDirty || _legacyTipsInState) {
      final ok = _saveTips();
      if (ok) {
        _pendingTips.clear();
        if (_legacyTipsInState) {
          _legacyTipsInState = false;
          _stateDirty = true;
        }
      }
      return ok;
    }
    for (final id in _pendingTips.keys.toList()) {
      final tip = _pendingTips[id]!;
      try {
        _store.appendTip(tip);
        _pendingTips.remove(id);
        _tipsSaveLogged = false;
      } catch (e) {
        if (!_tipsSaveLogged) _log('stardust hold: stardust_hold_tips.jsonl could not be written (${safeHoldError(e)})');
        _tipsSaveLogged = true;
        // Force atomic rewrite on retry in case the failed append left a partial line.
        _tipsDirty = true;
        return false;
      }
    }
    return true;
  }

  /// Flushes any previously failed emergency recovery lines once storage recovers.
  bool _flushPendingRecovery() {
    if (_pendingRecoveryLines.isEmpty) return true;
    if (!_store.hasRecoveryStorage) return false;
    while (_pendingRecoveryLines.isNotEmpty) {
      final res = _store.writeRecoveryLine(_pendingRecoveryLines.first);
      if (!res.saved) {
        _recoveryFailed = true;
        return false;
      }
      _pendingRecoveryLines.removeAt(0);
    }
    _recoveryFailed = false;
    return true;
  }

  /// A payment into the hold wallet (or unsaved state) that couldn't be booked: written to the private emergency
  /// recovery channel, never dumped to stdout/stderr. Signals failure explicitly if the emergency channel fails.
  bool _unbookedPayment(Map<String, Object?> what, {bool count = true, String? summary}) {
    if (count) _unbooked++;
    final desc = summary ?? 'kind=${what['kind'] ?? 'unknown'}';
    if (!_store.hasRecoveryStorage) {
      _log('stardust hold: unbooked payment could not be persisted because no storage directory is configured ($desc)');
      return false;
    }
    _flushPendingRecovery();
    final line = jsonEncode(what);
    final res = _store.writeRecoveryLine(line);
    if (res.saved) {
      if (_pendingRecoveryLines.isEmpty) _recoveryFailed = false;
      _log('stardust hold: emergency recovery record written ($desc) to ${res.targets.join(', ')}; reconcile offline (docs/payments/tips-and-pay-to-dm.md)');
      // Only in the system's temporary folder: under the shipped unit (PrivateTmp=true) that is wiped when the relay
      // stops, so it is not kept and the operator is told to copy it out first (PR #2003's review).
      final tmp = _store.tempFallbackDir;
      if (tmp != null && res.targets.every((t) => t.startsWith(tmp.path))) {
        _log('stardust hold: CRITICAL: the record is only in the temporary folder ${tmp.path}, which is not durable (wiped at a stop under PrivateTmp); copy it out before restarting and set GHOST_STARDUST_HOLD_RECOVERY_DIR');
        _recoveryFailed = true;
      }
      return true;
    }
    _recoveryFailed = true;
    _recoveryFailures++;
    if (_pendingRecoveryLines.length >= maxPendingRecovery) {
      _pendingRecoveryLines.removeAt(0);
    }
    _pendingRecoveryLines.add(line);
    final err = res.error == null ? 'write failed' : safeHoldError(res.error!);
    _log('stardust hold: CRITICAL: emergency recovery write failed ($err); $desc, pending=${_pendingRecoveryLines.length} — check disk space, permissions, or GHOST_STARDUST_HOLD_RECOVERY_DIR');
    return false;
  }

  String _newKey() => Eip712.hex0x([for (var i = 0; i < 32; i++) _random.nextInt(256)]);
  int get _ms => _now().millisecondsSinceEpoch;

  BigInt _feeOf(BigInt amount) => amount * BigInt.from(config.feeBps) ~/ BigInt.from(10000);

  // --- prices -------------------------------------------------------------------------------------------------------

  /// What [id] asks of a stranger for a first message: 0 where nothing (the setting off).
  int priceOf(String id) => _prices[id] ?? 0;

  /// Sets [id]'s price: null, or the refusal's code.
  String? setPrice(String id, Object? n) {
    if (_broken) return 'off';
    if (n is! int || (n != 0 && (n < config.dmMin || n > config.dmMax))) return 'amount';
    if (!holdsAName(id)) return 'no_account';
    final current = _prices[id] ?? 0;
    if (current == n) return null;
    if (n == 0) {
      _prices.remove(id);
    } else {
      _prices[id] = n;
    }
    _savePrices();
    return null;
  }

  // --- the kinds ------------------------------------------------------------------------------------------------------

  static bool _goodId(Object? id) => StardustV2.goodId(id);

  int _since(int ms) => _ms - ms;

  @override
  SpendQuote quote(String from, Map<String, dynamic> j) {
    if (_broken) return const SpendQuote.refused('off');
    final to = j['to'], n = j['n'], id = j['id'];
    if (to is! String || !_goodId(to) || !_goodId(id)) return const SpendQuote.refused('bad_request');
    if (from == to) return const SpendQuote.refused('yourself');
    if (!holdsAName(from)) return const SpendQuote.refused('no_account');
    if (!holdsAName(to)) return const SpendQuote.refused('no_receiver');
    if (_tipsById.containsKey(id) || _dms.containsKey(id)) return const SpendQuote.refused('id_used');
    final name = usernameOf?.call(to);
    if (j['kind'] == 'tip') {
      final m = j['m'];
      if (m is! String || !_hex64.hasMatch(m)) return const SpendQuote.refused('bad_request');
      if (n is! int || n < config.tipMin || n > config.tipMax) return const SpendQuote.refused('amount');
      var count = 0, souls = 0;
      final recent = _recentTipsBySender[from];
      if (recent != null) {
        recent.removeWhere((t) => _since(t['at'] as int) > Duration.millisecondsPerDay);
        if (recent.isEmpty) {
          _recentTipsBySender.remove(from);
        } else {
          for (final t in recent) {
            count++;
            souls += t['n'] as int;
          }
        }
      }
      if (count >= config.tipsADay || souls + n > config.tipSoulsADay) return const SpendQuote.refused('daily_limit');
      return SpendQuote(kind: 'tip', n: n, what: 'tip:$id', says: name == null ? 'A tip' : 'A tip for $name', same: 'tip:$id', toId: to, toWallet: address, keep: {'to': to, 'id': id, 'n': n, 'm': m});
    }
    final price = priceOf(to);
    if (price == 0) return const SpendQuote.refused('no_price');
    if (n is! int || n < price || n > config.dmMax) return const SpendQuote.refused('amount');
    if (_dms.values.any((d) => d['from'] == from && d['to'] == to && d['state'] == 'held')) return const SpendQuote.refused('dm_open');
    final today = _dms.values.where((d) => d['from'] == from && _since(d['at'] as int) < Duration.millisecondsPerDay).length;
    if (today >= config.dmsADay) return const SpendQuote.refused('daily_limit');
    return SpendQuote(kind: 'dm', n: n, what: 'dm:$id', says: name == null ? 'To reach someone new' : 'To reach $name', same: 'dm:$id', toId: to, toWallet: address, keep: {'to': to, 'id': id, 'n': n});
  }

  /// A tip's or a paid first message's transfer to the hold wallet is final.
  @override
  void done(String from, String kind, int n, Map<String, Object?> keep, {String? toWallet}) {
    if (toWallet?.toLowerCase() != address) return;
    try {
      _done(from, kind, n, keep);
    } catch (e) {
      // Never thrown into v2's watch: the payment is final on the chain, so it is written down apart instead.
      _unbookedPayment({'from': from, 'kind': kind, 'n': n, ...keep, 'error': safeHoldError(e), 'at': _ms}, summary: 'kind=$kind');
    }
  }

  void _done(String from, String kind, int n, Map<String, Object?> keep) {
    final id = keep['id'] as String, to = keep['to'] as String;
    final paidFrom = (keep['fromWallet'] as String?)?.toLowerCase();
    if (_broken) {
      _unbookedPayment({'from': from, 'kind': kind, 'n': n, ...keep, 'at': _ms}, summary: 'kind=$kind');
      return;
    }
    final amount = BigInt.from(n) * unit;
    if (kind == 'tip') {
      // A tip id paid twice (two askings let through before either was final): paid on all the same, counted once.
      if (_tipsById.containsKey(id)) {
        _payTo(to, amount, 'tip', id, fee: true);
        if (_saveState() && _pendingTips.isNotEmpty) {
          _flushPendingTips();
        }
        unawaited(tick());
        return;
      }
      final now = _ms;
      final tip = <String, Object?>{'id': id, 'from': from, 'to': to, 'n': n, 'm': keep['m'], 'at': now};
      _indexTip(tip, now: now);
      _pendingTips[id] = tip;
      _payTo(to, amount, 'tip', id, fee: true);
      if (_saveState()) {
        _flushPendingTips();
      }
      final name = usernameOf?.call(from);
      say?.call(to, {'dir': 'stardust-tip', 'id': id, 'from': from, 'n': n, 'm': keep['m'], 'by': ?name});
      unawaited(tick());
      return;
    }
    // A first message's id paid twice: the second payment goes straight back to the wallet it came from, whole.
    if (_dms.containsKey(id)) {
      _payTo(from, amount, 'refund', id, wallet: paidFrom);
      _saveState();
      unawaited(tick());
      return;
    }
    _dms[id] = {'id': id, 'from': from, 'to': to, 'n': n, 'wallet': paidFrom, 'at': _ms, 'state': 'held'};
    _saveState();
    say?.call(to, {'dir': 'stardust-dm', 'id': id, 'from': from, 'n': n, 'state': 'held'});
  }

  /// Writes down what is paid out for [why] ([ref] its tip or first message): to [toId]'s wallet (or [wallet]), less
  /// the fee to the treasury where [fee].
  void _payTo(String? toId, BigInt amount, String why, String ref, {bool fee = false, String? wallet}) {
    final cut = fee ? _feeOf(amount) : BigInt.zero;
    void add(String? id, String? to, BigInt n, String kind) {
      if (n <= BigInt.zero) return;
      final key = _newKey();
      _payouts[key] = {'key': key, 'toId': id, 'to': to, 'amount': n.toString(), 'why': kind, 'ref': ref, 'state': 'waiting', 'at': _ms};
    }

    add(toId, wallet, amount - cut, why);
    add(null, config.treasury, cut, 'fee');
  }

  // --- first messages: what the receiver says -----------------------------------------------------------------------

  /// A paid first message as [asker] (its payer or its receiver) may see it; null where it isn't theirs.
  Map<String, Object?>? dmOf(String asker, String id) {
    final d = _dms[id];
    if (d == null || (d['from'] != asker && d['to'] != asker)) return null;
    final ended = d['ended'];
    if (d['state'] != 'held' && ended is int && _ms - ended > dmKept.inMilliseconds) return null;
    return {'id': id, 'from': d['from'], 'to': d['to'], 'n': d['n'], 'state': d['state'], 'at': d['at'], 'until': (d['at'] as int) + config.refundAfter.inMilliseconds};
  }

  /// [asker] answered it (gives it back) or kept it (block, spam): null, or the refusal's code.
  String? settle(String asker, String id, {required bool keep}) {
    if (_broken) return 'off';
    final d = _dms[id];
    if (d == null || d['to'] != asker) return 'bad_request';
    if (d['state'] != 'held') return d['state'] == (keep ? 'kept' : 'refunded') ? null : 'settled';
    _end(d, keep ? 'kept' : 'refunded');
    return null;
  }

  void _end(Map<String, Object?> d, String state) {
    d['state'] = state;
    d['ended'] = _ms;
    final amount = BigInt.from(d['n'] as int) * unit;
    if (state == 'kept') {
      _payTo(d['to'] as String, amount, 'kept', d['id'] as String, fee: true);
    } else {
      // Back to the wallet that paid, whole: where that is unknown, to the payer's wallet now.
      _payTo(d['from'] as String, amount, 'refund', d['id'] as String, wallet: d['wallet'] as String?);
    }
    _saveState();
    for (final who in [d['from'] as String, d['to'] as String]) {
      say?.call(who, {'dir': 'stardust-dm', 'id': d['id'], 'from': d['from'], 'n': d['n'], 'state': state});
    }
    unawaited(tick());
  }

  // --- tips: what readers ask -----------------------------------------------------------------------------------------

  /// The paid tips asked by their ids (at most 50): who, to whom, how much, and their message's hash. A tip a chat
  /// says was made and this relay doesn't know was never paid.
  Map<String, Object?> tipsById(List<String> ids) {
    final out = <String, Object?>{};
    final now = _ms;
    for (final raw in ids.take(50)) {
      final i = raw.toLowerCase();
      if (!_goodId(i) || out.containsKey(i)) continue;
      final t = _tipsById[i];
      if (t == null) continue;
      if (now - (t['at'] as int) > tipKept.inMilliseconds) continue;
      out[i] = {'from': t['from'], 'to': t['to'], 'n': t['n'], 'm': t['m'], 'at': t['at']};
    }
    return out;
  }

  // --- paying out -----------------------------------------------------------------------------------------------------

  Future<void>? _ticking;

  /// Gives back first messages whose time ran out, and sends and follows what is due.
  Future<void> tick() => _ticking ??= _tick().whenComplete(() => _ticking = null);

  Future<void> _tick() async {
    if (_broken) {
      _flushPendingRecovery();
      return;
    }
    final now = _ms;
    for (final d in _dms.values.where((d) => d['state'] == 'held' && now - (d['at'] as int) >= config.refundAfter.inMilliseconds).toList()) {
      _end(d, 'refunded');
    }

    // Expire old tip receipts and persist the compaction durably.
    final beforeTips = _tipsById.length;
    final beforePending = _pendingTips.length;
    _tipsById.removeWhere((_, t) => now - (t['at'] as int) > tipKept.inMilliseconds);
    _pendingTips.removeWhere((_, t) => now - (t['at'] as int) > tipKept.inMilliseconds);
    if (_tipsById.length != beforeTips) {
      _tipsDirty = true;
    }
    if (_pendingTips.length != beforePending) {
      _stateDirty = true;
    }
    _recentTipsBySender.removeWhere((_, list) {
      list.removeWhere((t) => now - (t['at'] as int) > Duration.millisecondsPerDay);
      return list.isEmpty;
    });
    // Persist unsaved state first so pending tip receipts are never published ahead of their payout obligation.
    if (_unsaved) _saveState();
    if (!_unsaved && (_pendingTips.isNotEmpty || _tipsDirty)) {
      _flushPendingTips();
    }

    // Expire ended first messages and landed payouts past dmKept, and mark active state dirty so cleanup is durable.
    final beforeDms = _dms.length;
    _dms.removeWhere((_, d) => d['state'] != 'held' && now - ((d['ended'] as int?) ?? now) > dmKept.inMilliseconds);
    if (_dms.length != beforeDms) _stateDirty = true;

    // Kept 30 days after it landed (never after it was written down: one that waited a month for a wallet would be gone
    // before the watcher, a few blocks behind, met its transfer; security review N1), far past any block v2 reads.
    final expiredPayouts = [
      for (final e in _payouts.entries)
        if (e.value['state'] == 'done' && now - ((e.value['doneAt'] as int?) ?? now) > dmKept.inMilliseconds) e.key,
    ];
    for (final k in expiredPayouts) {
      final removed = _payouts.remove(k);
      if (removed != null) _deindexPayout(k, removed);
    }
    if (expiredPayouts.isNotEmpty) _stateDirty = true;

    if (_pricesUnsaved) _savePrices();
    _flushPendingRecovery();
    await _takeWord();

    if (_stateDirty && !_unsaved) {
      _saveState();
    }

    // Nothing is signed or sent while Stardust is stopped, or while what is written down isn't on disk.
    if (paused?.call() ?? false) return;
    if (_unsaved && !_saveState()) return;
    // A payout signed and not yet taken by an RPC: its same transaction sent again, and nothing new signed until it is
    // taken, lands, or is left for a person (the nonce it holds would otherwise be given to another).
    final open = _payouts.values.where((p) => p['state'] == 'sending').firstOrNull;
    if (open != null) {
      await _follow(open);
      if (open['state'] == 'sending') return;
    }
    for (final p in _payouts.values.where((p) => p['state'] == 'waiting' && ((p['retryAt'] as int?) ?? 0) <= now).toList()) {
      final to = (p['to'] as String?) ?? (p['toId'] == null ? null : walletOf(p['toId'] as String));
      // No wallet yet: paid once one is linked.
      if (to == null) continue;
      final signed = await sender.sign(token, [...transferSelector, ...Eip712.addressWord(to), ...Eip712.uintWord(BigInt.parse(p['amount'] as String))], config.transferGas);
      if (signed == null) break;
      // Written down, hash and all, before it can land: the watcher knows it from the first block it could be in.
      final txHash = signed.hash.toLowerCase();
      p
        ..['to'] = to.toLowerCase()
        ..['state'] = 'sending'
        ..['tx'] = txHash
        ..['nonce'] = signed.nonce
        ..['raw'] = signed.raw
        ..['signedAt'] = _ms;
      (_payoutKeysByTx[txHash] ??= {}).add(p['key'] as String);
      if (!_saveState()) return;
      await _follow(p);
      // Not taken: sent again by the next tick, and nothing more signed until it is.
      if (p['state'] == 'sending') return;
    }
    for (final p in _payouts.values.where((p) => p['state'] == 'sent').toList()) {
      final r = await chain.receipt(p['tx'] as String);
      var changed = false;
      if (r == 1) {
        _landed(p);
        changed = true;
      } else if (r == 0) {
        _reverted(p);
        changed = true;
      } else if (_ms - (p['sentAt'] as int) > config.stuckAfter.inMilliseconds) {
        // Never sent again by itself: it might still land, and then it would be paid twice.
        _stuck(p, 'has no receipt after ${config.stuckAfter.inMinutes} minutes');
        changed = true;
      }
      if (changed) _saveState();
    }
  }

  /// A payout signed and not known to be taken: landed already (an RPC took it without saying so), reverted, or sent
  /// (again: the same transaction, so it can land once at most). Left for a person once [StardustHoldConfig.stuckAfter]
  /// passes with none of these.
  Future<void> _follow(Map<String, Object?> p) async {
    final r = await chain.receipt(p['tx'] as String);
    var changed = false;
    if (r == 1) {
      _landed(p);
      changed = true;
    } else if (r == 0) {
      _reverted(p);
      changed = true;
    } else if (await sender.broadcast(p['raw'] as String, p['nonce'] as int)) {
      p
        ..['state'] = 'sent'
        ..['sentAt'] = _ms;
      changed = true;
    } else if (_ms - ((p['signedAt'] as int?) ?? _ms) > config.stuckAfter.inMilliseconds) {
      _stuck(p, 'was never taken by an RPC in ${config.stuckAfter.inMinutes} minutes');
      changed = true;
    }
    if (changed) _saveState();
  }

  void _landed(Map<String, Object?> p) {
    p
      ..['state'] = 'done'
      ..['doneAt'] = _ms
      ..remove('raw');
    if (p['toId'] != null) tell?.call(p['toId'] as String);
  }

  /// Reverted (the hold wallet short, or out of gas): nothing moved, so it is signed afresh, later each time, and left
  /// for a person after [maxTries].
  void _reverted(Map<String, Object?> p) {
    final tries = ((p['tries'] as int?) ?? 0) + 1;
    p['tries'] = tries;
    if (tries >= maxTries) {
      _stuck(p, 'was reverted $tries times');
      return;
    }
    final oldTx = p['tx'] as String?;
    final key = p['key'] as String;
    final was = p['was'] as List?;
    if (oldTx != null && (was == null || !was.contains(oldTx))) {
      _deindexPayoutTx(key, oldTx);
    }
    p
      ..['state'] = 'waiting'
      ..['retryAt'] = _ms + retryAfter[min(tries - 1, retryAfter.length - 1)].inMilliseconds
      ..remove('tx')
      ..remove('raw')
      ..remove('nonce');
  }

  void _stuck(Map<String, Object?> p, String why) {
    p['state'] = 'stuck';
    _log('stardust hold: payout ${p['key']} (tx ${p['tx']}, nonce ${p['nonce']}) $why: look at it by hand (docs/payments/tips-and-pay-to-dm.md, "A payout left for a person")');
  }

  /// A person's word on payouts left for them, as files in the data folder, each a payout's key a line, taken once:
  ///
  /// - `stardust-hold-landed`: it landed after all. Taken only where the chain's receipt says so.
  /// - `stardust-hold-retry`: it never landed and can't (the hold wallet's nonce count is past its nonce, checked by the
  ///   person). Signed and sent afresh by the relay itself, so the watcher knows it; its old hash is kept too, so that
  ///   one landing after all is a payment twice, never an alarm.
  ///
  /// Never transfer from the hold wallet by hand: anything the relay didn't write down stops Stardust.
  Future<void> _takeWord() async {
    final dir = dataDir;
    if (dir == null) return;
    for (final (name, retry) in [('stardust-hold-landed', false), ('stardust-hold-retry', true)]) {
      final f = File('${dir.path}/$name');
      if (!f.existsSync()) continue;
      List<String> keys;
      try {
        keys = f.readAsLinesSync().map((l) => l.trim().toLowerCase()).where((l) => l.isNotEmpty).toList();
        f.deleteSync();
      } catch (_) {
        continue;
      }
      var changed = false;
      for (final k in keys) {
        final p = _payouts[k];
        if (p == null || p['state'] != 'stuck') {
          _log('stardust hold: $name names $k, which is no payout left for a person: nothing done');
          continue;
        }
        final tx = p['tx'] as String?;
        final r = tx == null ? null : await chain.receipt(tx);
        if (!retry) {
          if (r == 1) {
            _landed(p);
            changed = true;
            _log('stardust hold: payout $k landed (tx $tx), by $name');
          } else {
            _log('stardust hold: $name names $k, but the chain has no receipt for tx $tx: nothing done');
          }
          continue;
        }
        if (r == 1) {
          _landed(p);
          changed = true;
          _log('stardust hold: payout $k had landed after all (tx $tx): not sent again');
          continue;
        }
        p
          ..['state'] = 'waiting'
          ..['tries'] = 0
          ..['was'] = [...(p['was'] as List? ?? const []), ?tx]
          ..remove('tx')
          ..remove('raw')
          ..remove('nonce')
          ..remove('retryAt');
        if (tx != null) (_payoutKeysByTx[tx.toLowerCase()] ??= {}).add(k);
        changed = true;
        _log('stardust hold: payout $k to be sent afresh, by $name');
      }
      if (changed) _saveState();
    }
  }

  /// Payments written down and not yet final, and those left for a person.
  int get owed => _payouts.values.where((p) => p['state'] != 'done' && p['state'] != 'stuck').length;
  int get stuck => _payouts.values.where((p) => p['state'] == 'stuck').length;

  @override
  bool paid(String tx, String to, BigInt? amount) {
    final t = tx.toLowerCase(), w = to.toLowerCase(), n = amount?.toString();
    // By its own hash, written down before it was sent ([_tick]), so known from the first block it could be in. Not by
    // wallet and amount alone: a transfer someone else made out of the hold wallet would pass as one on its way.
    final keys = _payoutKeysByTx[t];
    if (keys == null) return false;
    for (final key in keys) {
      final p = _payouts[key];
      if (p == null) continue;
      if ((p['tx'] == t || (p['was'] as List? ?? const []).contains(t)) && p['to'] == w && p['amount'] == n) {
        return true;
      }
    }
    return false;
  }

  @override
  Map<String, Object?> info() => {
    'hold': {
      'wallet': address,
      'treasury': config.treasury,
      'feeBps': config.feeBps,
      'refundDays': config.refundAfter.inDays,
      'tip': [config.tipMin, config.tipMax],
      'dm': [config.dmMin, config.dmMax],
      if (_broken) 'off': true,
      if (_unsaved) 'unsaved': true,
      if (_unbooked > 0) 'unbooked': _unbooked,
      if (_recoveryFailed) 'recoveryFailed': true,
      if (_recoveryFailures > 0) 'recoveryFailures': _recoveryFailures,
      'stuck': stuck,
    },
  };

  /// What each refusal says, by its code (beside stardust_v2.dart's).
  static const words = {
    'no_price': 'They don\'t take paid first messages.',
    'dm_open': 'Your first message to them is still waiting for an answer.',
    'settled': 'That was answered already.',
  };

  // --- the routes -------------------------------------------------------------------------------------------------

  /// `GET /stardust/tips?id=…` (by tip id) and `GET /stardust/dm-price/<id>`: for anyone. Null where it isn't one of
  /// them. Tips aren't listed by message: who tipped a message isn't for anyone to ask (security review, L4).
  (int, Map<String, Object?>)? read(List<String> segments, Map<String, String> query) {
    if (segments.length == 2 && segments[1] == 'tips') {
      final ids = (query['id'] ?? '').split(',').where((h) => h.isNotEmpty).toList();
      if (ids.isEmpty || ids.length > 50) return (HttpStatus.badRequest, {'ok': false, 'error': 'bad_request'});
      return (HttpStatus.ok, {'ok': true, 'byId': tipsById(ids)});
    }
    if (segments.length == 3 && segments[1] == 'dm-price') {
      if (!_goodId(segments[2])) return (HttpStatus.badRequest, {'ok': false, 'error': 'bad_request'});
      return (HttpStatus.ok, {'ok': true, 'n': priceOf(segments[2])});
    }
    return null;
  }

  /// `POST /stardust/dm-price {n}` and `POST /stardust/dm {op: look|answer|keep, id}`, for [asker] (checked by
  /// stardust_bridge.dart as every POST is).
  (int, Map<String, Object?>) route(String asker, String what, Map<String, dynamic> j) {
    (int, Map<String, Object?>) no(int status, String code) => (status, {'ok': false, 'error': code, 'message': words[code] ?? StardustV2.words[code] ?? code});
    if (what == 'dm-price') {
      final e = setPrice(asker, j['n']);
      return e == null ? (HttpStatus.ok, {'ok': true, 'n': priceOf(asker)}) : no(e == 'off' ? HttpStatus.serviceUnavailable : HttpStatus.badRequest, e);
    }
    final id = j['id'], op = j['op'];
    if (!_goodId(id)) return no(HttpStatus.badRequest, 'bad_request');
    switch (op) {
      case 'look':
        final d = dmOf(asker, id as String);
        return d == null ? no(HttpStatus.notFound, 'bad_request') : (HttpStatus.ok, {'ok': true, ...d});
      case 'answer' || 'keep':
        final e = settle(asker, id as String, keep: op == 'keep');
        return e == null ? (HttpStatus.ok, {'ok': true, ...dmOf(asker, id)!}) : no(e == 'off' ? HttpStatus.serviceUnavailable : HttpStatus.conflict, e);
      default:
        return no(HttpStatus.badRequest, 'bad_request');
    }
  }
}
