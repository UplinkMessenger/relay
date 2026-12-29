import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:math';

import 'federation.dart' show Federation;

/// [file], there and readable by the user the relay runs as alone (mode 600), before anything is written to it (audit of
/// 2026-12-11, L23: what the relay keeps, who signed in and what is held for whom among it, was readable by everyone
/// on the machine). Made empty where it isn't there; nothing on Windows, where a file has no such mode. Never fatal.
File ownerOnly(File file) {
  try {
    if (!file.existsSync()) file.createSync(recursive: true);
    if (!Platform.isWindows) Federation.onlyOwner(file.path);
  } catch (_) {}
  return file;
}

/// Something keyed, kept on disk as a log of what changed: a line for each change, appended as changes are put
/// together ([flush]), so the whole is never written on the event loop; now and then written whole again (compacted),
/// in an isolate, off the event loop (found in the second review, 2026-11-23: `hub-v2.json` was rewritten whole within
/// two seconds of any change, 7 MB and 47 ms of the event loop at 200,000 keys, and `homes.json` could reach 22 MB).
///
/// Each line is JSON: `{"s": key, "x": value}` sets a key, last of all; `{"d": key}` takes it away. Read back, the last
/// line for each key stands, in the order last set. A file of the kind written before (one JSON object, written whole)
/// is read by [load]'s `whole`, and written as a log from the next [flush].
///
/// Writes are serialized, keep their in-flight generation until disk confirms them, merge newer updates over any failed
/// in-flight entries so a newer value for the same key always prevails, recover from partial writes via canonical
/// snapshot rewrite (when `all` is provided) or tail reconciliation, bound pending memory and retry frequency, expose
/// degraded state, and drain cleanly on [close] / [flushNow].
class KeptLog {
  KeptLog(
    this.file, {
    this.compactPast = 10000,
    this.maxPending = 100000,
    this.retryBase = const Duration(seconds: 1),
    this.retryMax = const Duration(seconds: 60),
    DateTime Function()? now,
    Future<void> Function(File file, String text)? appendWriter,
    Future<void> Function(String path, String tmpPath, String payload)? wholeWriter,
  })  : _now = now ?? DateTime.now,
        _appendWriter = appendWriter,
        _wholeWriter = wholeWriter;

  /// The log; `<file>.tmp*` beside it is what a whole rewrite is written to before it takes the log's place.
  final File file;

  /// How many lines past those that stand before the log is compacted (and never while one is under way).
  final int compactPast;

  /// Maximum distinct pending keys held in memory before switching to canonical snapshot rewrite on recovery.
  final int maxPending;

  /// Exponential backoff bounds for automatic retries after a persistence failure.
  final Duration retryBase;
  final Duration retryMax;

  final DateTime Function() _now;
  final Future<void> Function(File file, String text)? _appendWriter;
  final Future<void> Function(String path, String tmpPath, String payload)? _wholeWriter;

  /// Coalesced pending mutations not yet started in a write (key -> JSON line, in latest-mutation order).
  final LinkedHashMap<String, String> _pending = LinkedHashMap();

  /// The batch currently being written to disk; kept until disk confirmation so failures never lose updates.
  LinkedHashMap<String, String>? _inFlight;

  /// The batch of an active async append, tracked until the platform append completes so a synchronous [flushNow]
  /// can record superseding values to re-apply if the stale append finishes late on the same file path.
  LinkedHashMap<String, String>? _inFlightAppend;

  /// Superseding lines confirmed by [flushNow] while an async append was in flight; re-applied if the stale append
  /// completes late so the newest values always stand after a restart.
  final LinkedHashMap<String, String> _supersededLines = LinkedHashMap();

  int _lines = 0, _standing = 0;
  int _generation = 0, _flushedGeneration = 0;
  int _epoch = 0;
  int _opSeq = 0;
  bool _rewrite = false;
  int _rewriteSeq = 0;
  bool _needsReconcile = false;
  bool _degraded = false;
  bool _missingSnapshotFailure = false;
  Object? _lastError;
  int _consecutiveFailures = 0;
  DateTime? _nextRetryAt;
  DateTime? _lastLoggedAt;
  String? _lastLoggedMessage;
  Future<bool>? _running;
  Map<String, Object?> Function()? _latestAll;

  /// Whether changes wait to be confirmed on disk.
  bool get dirty => _pending.isNotEmpty || _inFlight != null || _rewrite || _flushedGeneration < _generation;

  /// Whether a canonical snapshot (`all`) is required to complete persistence (legacy migration, unreadable file, or
  /// pending buffer overflow).
  bool get needsSnapshot => _rewrite;

  /// Whether the last persistence attempt failed and has not yet recovered.
  bool get degraded => _degraded;

  /// The last error encountered while persisting, or null when healthy.
  Object? get lastError => _lastError;

  /// How many persistence attempts have failed in a row since the last success.
  int get consecutiveFailures => _consecutiveFailures;

  /// Earliest time an automatic retry (`respectBackoff: true`) should run, or null when healthy.
  DateTime? get nextRetryAt => _nextRetryAt;

  /// Remaining wait before the next automatic retry is due.
  Duration get retryRemaining {
    final at = _nextRetryAt;
    if (at == null) return Duration.zero;
    final rem = at.difference(_now());
    return rem.isNegative ? Duration.zero : rem;
  }

  /// Number of distinct keys waiting in memory (pending + in-flight).
  int get pendingCount => _pending.length + (_inFlight?.length ?? 0);

  /// Current mutation generation and the highest generation confirmed durable on disk.
  int get generation => _generation;
  int get flushedGeneration => _flushedGeneration;

  /// Reads what is kept, in order; [whole] reads a file of the kind written before (one JSON object), where there is
  /// one. A file that can't be read is started again from nothing (and written anew from the next [flush]).
  LinkedHashMap<String, Object?> load({bool strict = false, Iterable<MapEntry<String, Object?>> Function(Map whole)? whole}) {
    final out = LinkedHashMap<String, Object?>();
    _lines = 0;
    _needsReconcile = false;
    if (!file.existsSync()) return out;
    String text;
    try {
      // Read leniently: a write cut short in the middle of a multi-byte character would otherwise fail the whole
      // file, and the next flush would write the empty state over everything kept (PR #2003's review). The torn
      // line itself is then the one line that doesn't parse, and is dropped as any torn tail is.
      text = utf8.decode(file.readAsBytesSync(), allowMalformed: true);
    } catch (_) {
      _requireRewrite();
      _generation++;
      return out;
    }
    // One JSON object and no second line, with neither of a log line's keys: a file of the kind written before.
    final trimmed = text.trimLeft();
    if (whole != null && trimmed.startsWith('{') && !trimmed.contains('\n{')) {
      try {
        final all = jsonDecode(trimmed);
        if (all is Map && !all.containsKey('s') && !all.containsKey('d')) {
          out.addEntries(whole(all));
          _requireRewrite();
          _generation++;
          _standing = out.length;
          return out;
        }
      } catch (_) {}
    }
    if (strict && (text.isEmpty || !text.endsWith('\n') || text.contains('\uFFFD') ||
        const LineSplitter().convert(text).any((line) => !_isValidLogLine(line)))) {
      _requireRewrite();
      _generation++;
      return out;
    }
    replay(text, out);
    _lines = '\n'.allMatches(text).length;
    _standing = out.length;
    if (_hasPartialOrMalformedTail(text)) {
      _needsReconcile = true;
    }
    return out;
  }

  /// Plays the lines of [text] into [into]; a line that isn't one is passed over.
  static void replay(String text, Map<String, Object?> into) {
    for (final line in const LineSplitter().convert(text)) {
      if (line.isEmpty) continue;
      try {
        final m = jsonDecode(line);
        if (m is! Map) continue;
        final s = m['s'], d = m['d'];
        if (s is String) {
          into.remove(s);
          into[s] = m['x'];
        } else if (d is String) {
          into.remove(d);
        }
      } catch (_) {}
    }
  }

  static bool _isValidLogLine(String line) {
    if (line.isEmpty) return false;
    try {
      final m = jsonDecode(line);
      return m is Map && (m['s'] is String || m['d'] is String);
    } catch (_) {
      return false;
    }
  }

  static bool _hasPartialOrMalformedTail(String text) {
    if (text.isEmpty) return false;
    if (!text.endsWith('\n')) return true;
    final beforeEnd = text.length - 1;
    final prevNl = beforeEnd > 0 ? text.lastIndexOf('\n', beforeEnd - 1) : -1;
    final lastLine = text.substring(prevNl + 1, beforeEnd);
    return !_isValidLogLine(lastLine);
  }

  /// [key] is now [value], last of all.
  void set(String key, Object? value) => _enqueue(key, jsonEncode({'s': key, 'x': value}));

  /// [key] is kept no more.
  void remove(String key) => _enqueue(key, jsonEncode({'d': key}));

  void _enqueue(String key, String line) {
    _generation++;
    _pending.remove(key);
    _pending[key] = line;
    _enforcePendingLimit();
  }

  void _requireRewrite() {
    _rewrite = true;
    _rewriteSeq++;
  }

  void _setSnapshotProvider(Map<String, Object?> Function()? all) {
    if (all == null) return;
    _latestAll = all;
    if (_missingSnapshotFailure) {
      _missingSnapshotFailure = false;
      _nextRetryAt = null;
    }
  }

  void _enforcePendingLimit() {
    if (maxPending <= 0 || _pending.length <= maxPending) return;
    while (_pending.length > maxPending) {
      _pending.remove(_pending.keys.first);
    }
    // Older deltas were dropped to bound memory: require a canonical snapshot rewrite when `all` is available.
    _requireRewrite();
  }

  void _mergeUnderPending(LinkedHashMap<String, String> older) {
    if (older.isEmpty) return;
    final merged = LinkedHashMap<String, String>();
    for (final e in older.entries) {
      if (!_pending.containsKey(e.key)) {
        merged[e.key] = e.value;
      }
    }
    merged.addAll(_pending);
    _pending
      ..clear()
      ..addAll(merged);
    _enforcePendingLimit();
  }

  /// Merges a failed in-flight batch back before [_pending], preserving newer mutations for the same key.
  void _restoreInFlight() {
    final failed = _inFlight;
    _inFlight = null;
    if (failed == null) return;
    _mergeUnderPending(failed);
  }

  void _recordFailure(Object e, String verb, {bool missingSnapshot = false}) {
    final now = _now();
    _degraded = true;
    _missingSnapshotFailure = missingSnapshot;
    _lastError = e;
    _consecutiveFailures++;
    final shift = (_consecutiveFailures - 1).clamp(0, 10);
    final delayMs = min(retryMax.inMilliseconds, retryBase.inMilliseconds * (1 << shift));
    _nextRetryAt = now.add(Duration(milliseconds: delayMs));
    final msg = '$e'.split('\n').first;
    final shouldLog = _lastLoggedAt == null || msg != _lastLoggedMessage || now.difference(_lastLoggedAt!) >= retryMax;
    if (shouldLog) {
      _lastLoggedAt = now;
      _lastLoggedMessage = msg;
      stderr.writeln('relay: ${file.path} could not be $verb ($msg; failures=$_consecutiveFailures)');
    }
  }

  void _recordMissingSnapshot() {
    _recordFailure(StateError('snapshot callback (`all`) required to rewrite ${file.path}'), 'written', missingSnapshot: true);
  }

  void _clearFailure() {
    _degraded = false;
    _missingSnapshotFailure = false;
    _lastError = null;
    _consecutiveFailures = 0;
    _nextRetryAt = null;
    _lastLoggedAt = null;
    _lastLoggedMessage = null;
  }

  bool _backoffActive() {
    final at = _nextRetryAt;
    return at != null && _now().isBefore(at);
  }

  /// Writes what changed since: appended, off the event loop (the write is the platform's; what is said is a line a
  /// change). [standing] is how many keys there are now, so the log can be compacted once it has grown far past
  /// them; [all] gives them, for a file that must be written anew (one that couldn't be read, of the old kind, or
  /// recovering from a partial write).
  ///
  /// When [respectBackoff] is true (automatic timer retries), skips disk I/O while retry backoff has not elapsed.
  /// Returns true when the write succeeded (or nothing was dirty), false when still degraded / deferred.
  Future<bool> flush({required int standing, Map<String, Object?> Function()? all, bool respectBackoff = false}) async {
    _standing = standing;
    _setSnapshotProvider(all);
    if (!dirty && _running == null) return !_degraded;
    while (true) {
      final active = _running;
      if (active != null) {
        await active;
        if (!dirty) return !_degraded;
        if (respectBackoff && _backoffActive()) return false;
        continue;
      }
      if (!dirty) return !_degraded;
      if (respectBackoff && _backoffActive()) return false;
      final run = _drain(respectBackoff: respectBackoff);
      _running = run;
      final bool ok;
      try {
        ok = await run;
      } finally {
        if (identical(_running, run)) _running = null;
      }
      return ok && !dirty && !_degraded;
    }
  }

  /// Waits for any in-flight write or compaction to finish, then performs a final flush ignoring backoff.
  /// Returns true when all pending changes have been durably confirmed on disk.
  Future<bool> close({required int standing, Map<String, Object?> Function()? all}) async {
    _standing = standing;
    _setSnapshotProvider(all);
    while (_running != null) {
      await _running;
    }
    if (!dirty) return !_degraded;
    return flush(standing: standing, all: all, respectBackoff: false);
  }

  Future<bool> _drain({required bool respectBackoff}) async {
    while (true) {
      if (!dirty) return !_degraded;
      if (respectBackoff && _backoffActive()) return false;
      final stepEpoch = _epoch;
      final ok = await _writeStep();
      if (!ok) return false;
      if (stepEpoch == _epoch && !_degraded && !_rewrite && !_needsReconcile && _lines > _standing + compactPast) {
        await _compactStep();
      }
      if (!dirty) return !_degraded;
    }
  }

  Future<bool> _writeStep() async {
    final snapshotFn = _latestAll;
    if (_rewrite) {
      if (snapshotFn != null) {
        return _writeWholeStep(snapshotFn);
      }
      _recordMissingSnapshot();
      return false;
    }
    if (_needsReconcile && snapshotFn != null) {
      return _writeWholeStep(snapshotFn);
    }
    if (_pending.isEmpty) {
      if (_needsReconcile) {
        try {
          _reconcileTailSync(file);
          _needsReconcile = false;
        } catch (e) {
          _recordFailure(e, 'reconciled');
          return false;
        }
      }
      if (_inFlight == null && _flushedGeneration < _generation) {
        _flushedGeneration = _generation;
      }
      return true;
    }
    final batchGen = _generation;
    final opEpoch = _epoch;
    final batch = LinkedHashMap<String, String>.of(_pending);
    _pending.clear();
    _inFlight = batch;
    _inFlightAppend = batch;
    final text = '${batch.values.join('\n')}\n';
    final count = batch.length;
    try {
      file.parent.createSync(recursive: true);
      if (_needsReconcile) {
        _reconcileTailSync(file);
        _needsReconcile = false;
      }
      if (!file.existsSync()) ownerOnly(file);
      final writer = _appendWriter;
      if (writer != null) {
        await writer(file, text);
      } else {
        await file.writeAsString(text, mode: FileMode.append, flush: true);
      }
      if (identical(_inFlightAppend, batch)) _inFlightAppend = null;
      if (opEpoch != _epoch) {
        // A synchronous `flushNow` superseded this append while it was in flight.
        if (identical(_inFlight, batch)) _inFlight = null;
        return _repairAfterStaleAppend();
      }
      if (identical(_inFlight, batch)) _inFlight = null;
      _lines += count;
      if (batchGen > _flushedGeneration) _flushedGeneration = batchGen;
      _clearFailure();
      return true;
    } catch (e) {
      if (identical(_inFlightAppend, batch)) _inFlightAppend = null;
      if (opEpoch == _epoch) {
        _restoreInFlight();
        _needsReconcile = true;
        _recordFailure(e, 'written');
        return false;
      }
      if (identical(_inFlight, batch)) _inFlight = null;
      return _repairAfterStaleAppend();
    }
  }

  /// Re-applies mutations confirmed by [flushNow] after a stale in-flight async append finishes late on [file].
  bool _repairAfterStaleAppend() {
    if (_supersededLines.isEmpty) {
      if (!_degraded) {
        try {
          _reconcileTailSync(file);
        } catch (e) {
          _needsReconcile = true;
          _recordFailure(e, 'written');
          return false;
        }
      } else {
        _needsReconcile = true;
      }
      return !_degraded;
    }
    final toReplay = LinkedHashMap<String, String>.of(_supersededLines);
    _supersededLines.clear();
    try {
      file.parent.createSync(recursive: true);
      _reconcileTailSync(file);
      if (!file.existsSync()) ownerOnly(file);
      file.writeAsStringSync('${toReplay.values.join('\n')}\n', mode: FileMode.append, flush: true);
      _lines += toReplay.length;
      return !_degraded;
    } catch (e) {
      _mergeUnderPending(toReplay);
      _needsReconcile = true;
      _recordFailure(e, 'written');
      return false;
    }
  }

  Future<bool> _writeWholeStep(Map<String, Object?> Function() snapshotFn) async {
    final path = file.path;
    final tmpPath = '$path.tmp.$pid.${++_opSeq}';
    final batchGen = _generation;
    final rewriteSeq = _rewriteSeq;
    final opEpoch = _epoch;
    final batch = LinkedHashMap<String, String>.of(_pending);
    _pending.clear();
    _inFlight = batch;
    try {
      final snap = snapshotFn();
      final lines = [for (final e in snap.entries) jsonEncode({'s': e.key, 'x': e.value})];
      final payload = lines.isEmpty ? '' : '${lines.join('\n')}\n';
      final writer = _wholeWriter;
      if (writer != null) {
        await writer(path, tmpPath, payload);
      } else {
        await Isolate.run(() {
          File(path).parent.createSync(recursive: true);
          ownerOnly(File(tmpPath)).writeAsStringSync(payload, flush: true);
        });
      }
      if (opEpoch != _epoch) {
        _deleteQuietly(tmpPath);
        if (identical(_inFlight, batch)) _inFlight = null;
        return !_degraded;
      }
      File(tmpPath).renameSync(path);
      if (identical(_inFlight, batch)) _inFlight = null;
      _lines = lines.length;
      if (_rewriteSeq == rewriteSeq) {
        _rewrite = false;
      }
      _needsReconcile = false;
      if (batchGen > _flushedGeneration) _flushedGeneration = batchGen;
      _clearFailure();
      return true;
    } catch (e) {
      _deleteQuietly(tmpPath);
      if (opEpoch == _epoch) {
        _restoreInFlight();
        _requireRewrite();
        _recordFailure(e, 'written');
      } else if (identical(_inFlight, batch)) {
        _inFlight = null;
      }
      return false;
    }
  }

  Future<void> _compactStep() async {
    final path = file.path;
    final tmpPath = '$path.tmp.$pid.${++_opSeq}';
    final opEpoch = _epoch;
    try {
      final result = await Isolate.run(() {
        final f = File(path);
        if (!f.existsSync()) return (exists: false, standing: 0, readLen: 0);
        final bytes = f.readAsBytesSync();
        final kept = LinkedHashMap<String, Object?>();
        replay(utf8.decode(bytes, allowMalformed: true), kept);
        final payload = [for (final e in kept.entries) '${jsonEncode({'s': e.key, 'x': e.value})}\n'].join();
        ownerOnly(File(tmpPath)).writeAsStringSync(payload, flush: true);
        return (exists: true, standing: kept.length, readLen: bytes.length);
      });
      if (!result.exists || opEpoch != _epoch) {
        _deleteQuietly(tmpPath);
        return;
      }
      // Defensive: if anything was appended externally while compacting, preserve it before rename.
      final f = File(path);
      final nowLen = f.existsSync() ? f.lengthSync() : 0;
      if (nowLen > result.readLen) {
        final raf = f.openSync()..setPositionSync(result.readLen);
        try {
          File(tmpPath).writeAsBytesSync(raf.readSync(nowLen - result.readLen), mode: FileMode.append, flush: true);
        } finally {
          raf.closeSync();
        }
      }
      File(tmpPath).renameSync(path);
      _lines = result.standing;
    } catch (e) {
      _deleteQuietly(tmpPath);
      stderr.writeln('relay: $path could not be compacted (${'$e'.split('\n').first})');
    }
  }

  /// Writes what waits now, on this thread: for stopping, when nothing comes after.
  /// Returns true when all pending changes were confirmed on disk.
  /// [compact] replaces the file with [all] so removed values cannot remain
  /// in old log entries. Ordinary writes retain the incremental append path.
  bool flushNow({required int standing, Map<String, Object?> Function()? all, bool compact = false}) {
    if (compact) {
      if (all == null) throw ArgumentError.notNull('all');
      _requireRewrite();
    }
    _epoch++;
    _standing = standing;
    _setSnapshotProvider(all);
    final activeAppend = _inFlightAppend;
    if (_inFlight != null) {
      _restoreInFlight();
      _needsReconcile = true;
    }
    if (!dirty) return !_degraded;
    final snapshotFn = _latestAll;
    if (_rewrite) {
      if (snapshotFn == null) {
        _recordMissingSnapshot();
        return false;
      }
      return _flushNowWhole(snapshotFn, activeAppend);
    }
    if (_needsReconcile && snapshotFn != null) {
      return _flushNowWhole(snapshotFn, activeAppend);
    }
    if (_pending.isEmpty) {
      if (_needsReconcile) {
        try {
          _reconcileTailSync(file);
          _needsReconcile = false;
        } catch (e) {
          _recordFailure(e, 'reconciled');
          return false;
        }
      }
      if (_flushedGeneration < _generation) _flushedGeneration = _generation;
      return !_degraded;
    }
    try {
      file.parent.createSync(recursive: true);
      if (_needsReconcile) {
        _reconcileTailSync(file);
        _needsReconcile = false;
      }
      if (!file.existsSync()) ownerOnly(file);
      final flushed = LinkedHashMap<String, String>.of(_pending);
      file.writeAsStringSync('${flushed.values.join('\n')}\n', mode: FileMode.append, flush: true);
      if (activeAppend != null) {
        _recordSupersededLines(flushed);
      }
      _lines += flushed.length;
      _pending.clear();
      _flushedGeneration = _generation;
      _clearFailure();
      return true;
    } catch (e) {
      _needsReconcile = true;
      _recordFailure(e, 'written');
      return false;
    }
  }

  void _recordSupersededLines(LinkedHashMap<String, String> flushed) {
    for (final e in flushed.entries) {
      _supersededLines.remove(e.key);
      _supersededLines[e.key] = e.value;
    }
  }

  bool _flushNowWhole(Map<String, Object?> Function() snapshotFn, LinkedHashMap<String, String>? activeAppend) {
    final tmpPath = '${file.path}.tmp.$pid.${++_opSeq}';
    try {
      file.parent.createSync(recursive: true);
      final snap = snapshotFn();
      final lines = [for (final e in snap.entries) jsonEncode({'s': e.key, 'x': e.value})];
      final payload = lines.isEmpty ? '' : '${lines.join('\n')}\n';
      final tmp = ownerOnly(File(tmpPath))..writeAsStringSync(payload, flush: true);
      tmp.renameSync(file.path);
      if (activeAppend != null) {
        final affected = <String>{
          ...activeAppend.keys,
          ..._supersededLines.keys,
          ..._pending.keys,
        };
        final latest = LinkedHashMap<String, String>();
        for (final e in snap.entries) {
          if (affected.contains(e.key)) {
            latest[e.key] = jsonEncode({'s': e.key, 'x': e.value});
          }
        }
        for (final k in affected) {
          if (!snap.containsKey(k)) {
            latest[k] = jsonEncode({'d': k});
          }
        }
        _supersededLines
          ..clear()
          ..addAll(latest);
      }
      _pending.clear();
      _rewrite = false;
      _needsReconcile = false;
      _lines = lines.length;
      _flushedGeneration = _generation;
      _clearFailure();
      return true;
    } catch (e) {
      _deleteQuietly(tmpPath);
      _requireRewrite();
      _recordFailure(e, 'written');
      return false;
    }
  }

  /// Truncates any trailing incomplete or malformed line from [f] so the next append starts on a valid line boundary.
  static void _reconcileTailSync(File f) {
    if (!f.existsSync()) return;
    final len = f.lengthSync();
    if (len == 0) return;
    final bytes = f.readAsBytesSync();
    var end = bytes.length;
    while (end > 0) {
      if (bytes[end - 1] != 0x0a) {
        // Incomplete trailing line with no newline: step back to the preceding newline.
        var pos = end - 1;
        while (pos > 0 && bytes[pos - 1] != 0x0a) {
          pos--;
        }
        end = pos;
        continue;
      }
      // Line ends at `end - 1` ('\n'). Find its start.
      var start = end - 1;
      while (start > 0 && bytes[start - 1] != 0x0a) {
        start--;
      }
      String? decoded;
      try {
        decoded = utf8.decode(bytes.sublist(start, end - 1));
      } catch (_) {}
      if (decoded != null && _isValidLogLine(decoded)) {
        break;
      }
      end = start;
    }
    if (end < bytes.length) {
      final raf = f.openSync(mode: FileMode.append);
      try {
        raf.truncateSync(end);
        raf.flushSync();
      } finally {
        raf.closeSync();
      }
    }
  }

  static void _deleteQuietly(String path) {
    try {
      final f = File(path);
      if (f.existsSync()) f.deleteSync();
    } catch (_) {}
  }

  /// Lines in the file now, for a test.
  int get lines => _lines;
}
