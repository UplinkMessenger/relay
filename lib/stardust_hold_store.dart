/// Durable storage and private emergency recovery channel for [StardustHold].
///
/// Separates hot active monetary state (`stardust_hold.json`: held/recent DMs, payouts, and pending tip receipt
/// outbox), DM prices (`stardust_hold_prices.json`), historical tip receipts (`stardust_hold_tips.jsonl`), and the
/// private emergency recovery journal (`stardust_hold_unbooked.jsonl`).
///
/// Atomic private writes delegate to [PrivateFile] (mode `0600` on POSIX, NTFS owner-only ACL on Windows) without
/// following symlinks or altering permissions of pre-existing directories.
///
/// Legacy single-file `stardust_hold.json` archives containing `tips` and `prices` are loaded seamlessly and migrated
/// safely without losing records on partial failures or crashes.
library;

import 'dart:convert';
import 'dart:io';

import 'private_file.dart';

class LoadedHoldData {
  const LoadedHoldData({
    required this.tips,
    required this.pendingTips,
    required this.logTipIds,
    required this.dms,
    required this.payouts,
    required this.prices,
    required this.legacyTipsInState,
    required this.legacyPricesInState,
    required this.duplicateTipsInLog,
    required this.truncatedTipsTail,
  });

  final List<Map<String, Object?>> tips;
  final List<Map<String, Object?>> pendingTips;
  final Set<String> logTipIds;
  final Map<String, Map<String, Object?>> dms;
  final Map<String, Map<String, Object?>> payouts;
  final Map<String, int> prices;
  final bool legacyTipsInState;
  final bool legacyPricesInState;
  final bool duplicateTipsInLog;
  final bool truncatedTipsTail;
}

class RecoveryWriteResult {
  const RecoveryWriteResult({required this.saved, this.targets = const [], this.error});

  final bool saved;
  final List<String> targets;
  final Object? error;
}

class StardustHoldStore {
  StardustHoldStore({
    Directory? dataDir,
    this.recoveryDir,
    PrivateFile? privateFile,
    void Function(String op, File target)? beforeWrite,
  }) : dataDir = _resolved(dataDir),
       _privateFile = privateFile ?? PrivateFile.system,
       _beforeWrite = beforeWrite;

  /// The data folder the operator named, followed once where it is a link (a deployment that keeps it on another
  /// volume): tips and paid DMs worked there in 0.13.71, and the files in it are still refused where they are links
  /// (PR #2003's review). A folder that isn't there yet is kept as it was named.
  static Directory? _resolved(Directory? d) {
    if (d == null || !FileSystemEntity.isLinkSync(d.path)) return d;
    try {
      return Directory(d.resolveSymbolicLinksSync());
    } catch (_) {
      return d;
    }
  }

  final Directory? dataDir;
  final Directory? recoveryDir;
  final PrivateFile _privateFile;
  final void Function(String op, File target)? _beforeWrite;

  Directory? _tempFallbackDir;

  int stateWrites = 0;
  int priceWrites = 0;
  int tipWrites = 0;
  int recoveryWrites = 0;

  bool get _isWindows => _privateFile.isWindowsOverride ?? Platform.isWindows;

  File? get stateFile => dataDir == null ? null : File('${dataDir!.path}/stardust_hold.json');
  File? get pricesFile => dataDir == null ? null : File('${dataDir!.path}/stardust_hold_prices.json');
  File? get tipsFile => dataDir == null ? null : File('${dataDir!.path}/stardust_hold_tips.jsonl');

  /// Whether any filesystem destination is configured for emergency recovery.
  bool get hasRecoveryStorage => dataDir != null || recoveryDir != null;

  /// Reads active state, split prices, and split tip receipts, preserving backward compatibility with legacy
  /// single-file `stardust_hold.json` archives. Tolerates a crash-truncated trailing JSONL fragment at EOF (marking
  /// [LoadedHoldData.truncatedTipsTail] for cleanup), while failing closed on interior corruption or symlinks.
  LoadedHoldData load() {
    if (dataDir != null && FileSystemEntity.isLinkSync(dataDir!.path)) {
      throw FileSystemException('Refusing symlink data directory', dataDir!.path);
    }

    final dms = <String, Map<String, Object?>>{};
    final payouts = <String, Map<String, Object?>>{};
    final tips = <Map<String, Object?>>[];
    final pendingTips = <Map<String, Object?>>[];
    final seenTipIds = <String>{};
    final logTipIds = <String>{};
    final prices = <String, int>{};
    var legacyTipsInState = false;
    var legacyPricesInState = false;
    var duplicateTipsInLog = false;
    var truncatedTipsTail = false;

    final sf = stateFile;
    Map? legacyPrices;
    if (sf != null && _existsRegularOrThrow(sf, 'state')) {
      final decoded = jsonDecode(sf.readAsStringSync());
      if (decoded is! Map) throw const FormatException('stardust_hold.json root is not an object');
      if (decoded.containsKey('tips')) {
        legacyTipsInState = true;
        final rawTips = decoded['tips'];
        if (rawTips != null) {
          if (rawTips is! List) throw const FormatException('stardust_hold.json tips is not a list');
          for (final t in rawTips) {
            final m = (t as Map).cast<String, Object?>();
            final id = m['id'];
            if (id is String && seenTipIds.add(id)) {
              tips.add(m);
            }
          }
        }
      }
      final rawPendingTips = decoded['pendingTips'];
      if (rawPendingTips != null) {
        if (rawPendingTips is! List) throw const FormatException('stardust_hold.json pendingTips is not a list');
        for (final t in rawPendingTips) {
          if (t is! Map) throw const FormatException('stardust_hold.json pendingTips entry is not an object');
          final m = t.cast<String, Object?>();
          if (m['id'] is! String || m['at'] is! int) {
            throw const FormatException('stardust_hold.json pendingTips entry missing id or at');
          }
          pendingTips.add(m);
        }
      }
      final rawDms = decoded['dms'];
      if (rawDms != null) {
        if (rawDms is! Map) throw const FormatException('stardust_hold.json dms is not an object');
        rawDms.forEach((k, v) => dms[k as String] = (v as Map).cast<String, Object?>());
      }
      final rawPayouts = decoded['payouts'];
      if (rawPayouts != null) {
        if (rawPayouts is! Map) throw const FormatException('stardust_hold.json payouts is not an object');
        rawPayouts.forEach((k, v) => payouts[k as String] = (v as Map).cast<String, Object?>());
      }
      if (decoded.containsKey('prices')) {
        legacyPricesInState = true;
        final rawPrices = decoded['prices'];
        if (rawPrices != null) {
          if (rawPrices is! Map) throw const FormatException('stardust_hold.json prices is not an object');
          legacyPrices = rawPrices;
        }
      }
    }

    final tf = tipsFile;
    if (tf != null && _existsRegularOrThrow(tf, 'tips')) {
      final bytes = tf.readAsBytesSync();
      var start = 0;
      for (var i = 0; i < bytes.length; i++) {
        if (bytes[i] != 0x0a) continue;
        final text = utf8.decode(bytes.sublist(start, i)).trim();
        start = i + 1;
        if (text.isEmpty) continue;
        _parseTipLogEntry(text, tips, seenTipIds, logTipIds, onDuplicate: () => duplicateTipsInLog = true);
      }
      if (start < bytes.length) {
        var end = bytes.length;
        while (end > start && bytes[end - 1] == 0) {
          end--;
        }
        if (end == start) {
          truncatedTipsTail = true;
        } else {
          final tailBytes = bytes.sublist(start, end);
          if (tailBytes.every((b) => b == 0x20 || b == 0x09 || b == 0x0d)) {
            truncatedTipsTail = true;
          } else if (tailBytes[0] != 0x7b) {
            throw const FormatException('stardust_hold_tips.jsonl trailing entry is corrupt');
          } else {
            String? tailText;
            try {
              tailText = utf8.decode(tailBytes);
            } on FormatException catch (e) {
              if (e.offset == tailBytes.length) {
                truncatedTipsTail = true;
              } else {
                rethrow;
              }
            }
            if (tailText != null) {
              try {
                _parseTipLogEntry(tailText, tips, seenTipIds, logTipIds, onDuplicate: () => duplicateTipsInLog = true);
                // Complete JSON object without trailing newline: mark dirty so rewrite adds '\n' before next append.
                truncatedTipsTail = true;
              } on FormatException catch (e) {
                if (e.offset == tailText.length) {
                  truncatedTipsTail = true;
                } else {
                  rethrow;
                }
              }
            }
          }
        }
      }
    }

    final pf = pricesFile;
    if (pf != null && _existsRegularOrThrow(pf, 'prices')) {
      final decoded = jsonDecode(pf.readAsStringSync());
      if (decoded is! Map) throw const FormatException('stardust_hold_prices.json root is not an object');
      decoded.forEach((k, v) => prices[k as String] = (v as num).toInt());
    } else if (legacyPrices != null) {
      legacyPrices.forEach((k, v) => prices[k as String] = (v as num).toInt());
    }

    return LoadedHoldData(
      tips: tips,
      pendingTips: pendingTips,
      logTipIds: logTipIds,
      dms: dms,
      payouts: payouts,
      prices: prices,
      legacyTipsInState: legacyTipsInState,
      legacyPricesInState: legacyPricesInState,
      duplicateTipsInLog: duplicateTipsInLog,
      truncatedTipsTail: truncatedTipsTail,
    );
  }

  static void _parseTipLogEntry(
    String text,
    List<Map<String, Object?>> tips,
    Set<String> seenTipIds,
    Set<String> logTipIds, {
    required void Function() onDuplicate,
  }) {
    final decoded = jsonDecode(text);
    if (decoded is! Map) throw const FormatException('stardust_hold_tips.jsonl entry is not an object');
    final m = decoded.cast<String, Object?>();
    final id = m['id'];
    final at = m['at'];
    if (id is! String || at is! int) {
      throw const FormatException('stardust_hold_tips.jsonl entry missing id or at');
    }
    if (!logTipIds.add(id)) onDuplicate();
    if (seenTipIds.add(id)) {
      tips.add(m);
    }
  }

  static bool _existsRegularOrThrow(File file, String label) {
    final type = FileSystemEntity.typeSync(file.path, followLinks: false);
    if (type == FileSystemEntityType.notFound) return false;
    if (type == FileSystemEntityType.link) {
      throw FileSystemException('Refusing symlink $label file', file.path);
    }
    if (type != FileSystemEntityType.file) {
      throw FileSystemException('Expected regular $label file', file.path);
    }
    return true;
  }

  /// Atomically writes active monetary state (`dms`, `payouts`, optional `pendingTips` outbox, and optional legacy
  /// fallback fields) via [PrivateFile.writeText] (flushed before rename so signed transactions are durable before
  /// broadcast).
  void saveState({
    required Map<String, Map<String, Object?>> dms,
    required Map<String, Map<String, Object?>> payouts,
    List<Map<String, Object?>>? pendingTips,
    List<Map<String, Object?>>? includeLegacyTips,
    Map<String, int>? includeLegacyPrices,
  }) {
    final sf = stateFile;
    if (sf == null) return;
    _beforeWrite?.call('state', sf);
    final payload = <String, Object?>{
      'dms': dms,
      'payouts': payouts,
      if (pendingTips != null && pendingTips.isNotEmpty) 'pendingTips': pendingTips,
      if (includeLegacyTips != null) 'tips': includeLegacyTips,
      if (includeLegacyPrices != null) 'prices': includeLegacyPrices,
    };
    _writeAtomicPrivate(sf, jsonEncode(payload));
    stateWrites++;
  }

  /// Atomically writes DM prices without touching tips, DMs, or payouts.
  void savePrices(Map<String, int> prices) {
    final pf = pricesFile;
    if (pf == null) return;
    _beforeWrite?.call('prices', pf);
    _writeAtomicPrivate(pf, jsonEncode(prices));
    priceWrites++;
  }

  /// Appends a single tip receipt durably to `stardust_hold_tips.jsonl` (O(1) write).
  void appendTip(Map<String, Object?> tip) {
    final tf = tipsFile;
    if (tf == null) return;
    _beforeWrite?.call('appendTip', tf);
    _appendPrivateLine(tf, jsonEncode(tip));
    tipWrites++;
  }

  /// Atomically rewrites `stardust_hold_tips.jsonl` with only current non-expired tips.
  void rewriteTips(Iterable<Map<String, Object?>> tips) {
    final tf = tipsFile;
    if (tf == null) return;
    _beforeWrite?.call('rewriteTips', tf);
    final buf = StringBuffer();
    for (final t in tips) {
      buf
        ..write(jsonEncode(t))
        ..write('\n');
    }
    _writeAtomicPrivate(tf, buf.toString());
    tipWrites++;
  }

  /// Appends an emergency recovery JSON line to a private (mode `0600` / Windows owner-only ACL), durable
  /// (`flushSync`) file.
  ///
  /// Write policy:
  /// - Tries `dataDir/stardust_hold_unbooked.jsonl` when `dataDir` is set.
  /// - When `recoveryDir` is explicitly configured, also writes `recoveryDir/stardust_hold_unbooked.jsonl` so a copy
  ///   survives primary disk exhaustion/failure. Pre-existing `recoveryDir` permissions are verified (`0700` /
  ///   Windows owner-only ACL) without mutating them.
  /// - When `recoveryDir` is NOT configured and `dataDir` fails, falls back to a private (`0700` / Windows ACL)
  ///   `mkdtemp` directory under `Directory.systemTemp`.
  /// - Succeeds if at least one private durable write succeeded; otherwise reports the failure explicitly.
  RecoveryWriteResult writeRecoveryLine(String jsonLine) {
    final targets = <String>[];
    Object? lastError;

    final d = dataDir;
    if (d != null) {
      try {
        final f = File('${d.path}/stardust_hold_unbooked.jsonl');
        _beforeWrite?.call('recovery', f);
        _appendPrivateLine(f, jsonLine);
        targets.add(f.path);
        recoveryWrites++;
      } catch (e) {
        lastError = e;
      }
    }

    final r = recoveryDir;
    if (r != null) {
      try {
        _ensurePrivateDirectory(r);
        final f = File('${r.path}/stardust_hold_unbooked.jsonl');
        _beforeWrite?.call('recovery', f);
        _appendPrivateLine(f, jsonLine);
        targets.add(f.path);
        recoveryWrites++;
      } catch (e) {
        lastError = e;
      }
    } else if (targets.isEmpty && d != null) {
      try {
        final fb = _ensureTempFallbackDir();
        final f = File('${fb.path}/stardust_hold_unbooked.jsonl');
        _beforeWrite?.call('recovery', f);
        _appendPrivateLine(f, jsonLine);
        targets.add(f.path);
        recoveryWrites++;
      } catch (e) {
        lastError = e;
      }
    }

    return RecoveryWriteResult(saved: targets.isNotEmpty, targets: targets, error: targets.isEmpty ? lastError : null);
  }

  /// Path of the temporary emergency recovery fallback directory, if one was created.
  Directory? get tempFallbackDir => _tempFallbackDir;

  Directory _ensureTempFallbackDir() {
    final existing = _tempFallbackDir;
    if (existing != null && _isOwnerOnlyDir(existing.path)) {
      return existing;
    }
    final created = Directory.systemTemp.createTempSync('uplink-stardust-hold-recovery-');
    if (!_enforceOwnerOnlyDir(created.path)) {
      try {
        created.deleteSync();
      } catch (_) {}
      throw PrivateFileException('Could not enforce owner-only permissions on emergency directory', created.path);
    }
    _tempFallbackDir = created;
    return created;
  }

  void _ensurePrivateDirectory(Directory dir) {
    final type = FileSystemEntity.typeSync(dir.path, followLinks: false);
    if (type == FileSystemEntityType.link) {
      throw FileSystemException('Refusing symlink emergency recovery directory', dir.path);
    }
    if (type == FileSystemEntityType.notFound) {
      if (FileSystemEntity.isLinkSync(dir.parent.path)) {
        throw FileSystemException('Refusing symlink parent directory', dir.parent.path);
      }
      dir.createSync(recursive: true);
      if (!_enforceOwnerOnlyDir(dir.path)) {
        try {
          dir.deleteSync();
        } catch (_) {}
        throw PrivateFileException('Could not enforce owner-only permissions on emergency directory', dir.path);
      }
      return;
    }
    if (type != FileSystemEntityType.directory) {
      throw FileSystemException('Emergency recovery path is not a directory', dir.path);
    }
    // Never mutate permissions of a pre-existing directory; verify exact owner-only permissions instead.
    if (!_isOwnerOnlyDir(dir.path)) {
      throw PrivateFileException(
        'Refusing non-private pre-existing emergency recovery directory (expected mode 0700)',
        dir.path,
      );
    }
  }

  void _refuseSymlinkOrNonRegularTarget(File target) {
    if (FileSystemEntity.isLinkSync(target.parent.path)) {
      throw FileSystemException('Refusing symlink parent directory', target.parent.path);
    }
    final type = FileSystemEntity.typeSync(target.path, followLinks: false);
    if (type == FileSystemEntityType.link) {
      throw FileSystemException('Refusing symlink target file', target.path);
    }
    if (type != FileSystemEntityType.notFound && type != FileSystemEntityType.file) {
      throw FileSystemException('Target is not a regular file', target.path);
    }
  }

  void _writeAtomicPrivate(File target, String content) {
    _refuseSymlinkOrNonRegularTarget(target);
    _privateFile.writeText(target, content);
  }

  void _appendPrivateLine(File target, String line) {
    _refuseSymlinkOrNonRegularTarget(target);
    if (FileSystemEntity.typeSync(target.path, followLinks: false) == FileSystemEntityType.notFound) {
      // First write uses atomic private file creation so permissions/ACLs are verified before any bytes hit disk.
      _privateFile.writeText(target, '$line\n');
      return;
    }
    _ensureAppendFilePrivate(target.path);
    final raf = target.openSync(mode: FileMode.append);
    try {
      _verifyAppendFilePrivate(target.path);
      raf.writeFromSync(utf8.encode('$line\n'));
      raf.flushSync();
    } finally {
      raf.closeSync();
    }
  }

  void _ensureAppendFilePrivate(String path) {
    if (_isWindows) {
      final restricted = (_privateFile.restrictWindowsAcl ?? _restrictWindowsFileAcl)(path);
      final verified = restricted && (_privateFile.verifyWindowsAcl ?? _verifyWindowsFileAcl)(path);
      if (!verified) {
        throw PrivateFileException('Refusing to append to private file without verified owner-only Windows ACL', path);
      }
      return;
    }
    final verify = _privateFile.verifyPosix ?? PrivateFile.isOwnerOnlyPosix;
    if (verify(path)) return;
    final restricted = (_privateFile.restrictPosix ?? PrivateFile.onlyOwner)(path);
    if (!restricted || !verify(path)) {
      throw PrivateFileException(
        'Refusing to append to private file without verified owner-only POSIX mode 0600',
        path,
      );
    }
  }

  void _verifyAppendFilePrivate(String path) {
    if (_isWindows) {
      if (!(_privateFile.verifyWindowsAcl ?? _verifyWindowsFileAcl)(path)) {
        throw PrivateFileException('Private append file Windows ACL verification failed', path);
      }
      return;
    }
    final verify = _privateFile.verifyPosix ?? PrivateFile.isOwnerOnlyPosix;
    if (!verify(path)) {
      throw PrivateFileException('Private append file POSIX mode verification failed (expected 0600)', path);
    }
  }

  bool _isOwnerOnlyDir(String path) {
    try {
      if (FileSystemEntity.typeSync(path, followLinks: false) != FileSystemEntityType.directory) {
        return false;
      }
      if (_isWindows) {
        return (_privateFile.verifyWindowsAcl ?? _verifyWindowsDirAcl)(path);
      }
      return (FileStat.statSync(path).mode & 0x1ff) == 0x1c0;
    } catch (_) {
      return false;
    }
  }

  bool _enforceOwnerOnlyDir(String path) {
    if (FileSystemEntity.typeSync(path, followLinks: false) != FileSystemEntityType.directory) {
      return false;
    }
    if (_isWindows) {
      final restricted = (_privateFile.restrictWindowsAcl ?? _restrictWindowsDirAcl)(path);
      return restricted && _isOwnerOnlyDir(path);
    }
    if (_isOwnerOnlyDir(path)) return true;
    try {
      final res = Process.runSync('chmod', ['700', path]);
      if (res.exitCode != 0) return false;
    } catch (_) {
      return false;
    }
    return _isOwnerOnlyDir(path);
  }

  static String? _windowsPrincipal() {
    final user = Platform.environment['USERNAME']?.trim();
    if (user == null || user.isEmpty) return null;
    final domain = Platform.environment['USERDOMAIN']?.trim();
    return (domain != null && domain.isNotEmpty) ? '$domain\\$user' : user;
  }

  static bool _restrictWindowsFileAcl(String path) => _runIcaclsGrant(path, FileSystemEntityType.file, '(R,W)');
  static bool _restrictWindowsDirAcl(String path) => _runIcaclsGrant(path, FileSystemEntityType.directory, '(OI)(CI)F');
  static bool _verifyWindowsFileAcl(String path) => _verifyWindowsAcl(path, FileSystemEntityType.file);
  static bool _verifyWindowsDirAcl(String path) => _verifyWindowsAcl(path, FileSystemEntityType.directory);

  static bool _runIcaclsGrant(String path, FileSystemEntityType expectedType, String perms) {
    if (FileSystemEntity.typeSync(path, followLinks: false) != expectedType) return false;
    final principal = _windowsPrincipal();
    if (principal == null) return false;
    try {
      final res = Process.runSync('icacls', [path, '/inheritance:r', '/grant:r', '$principal:$perms']);
      return res.exitCode == 0;
    } catch (_) {
      return false;
    }
  }

  static bool _verifyWindowsAcl(String path, FileSystemEntityType expectedType) {
    if (FileSystemEntity.typeSync(path, followLinks: false) != expectedType) return false;
    final principal = _windowsPrincipal();
    final user = Platform.environment['USERNAME']?.trim();
    if (principal == null || user == null || user.isEmpty) return false;
    try {
      final res = Process.runSync('icacls', [path]);
      if (res.exitCode != 0) return false;
      final allowed = {principal.toLowerCase(), user.toLowerCase()};
      final pathLower = path.toLowerCase();
      var sawOwner = false;
      for (final raw in const LineSplitter().convert(res.stdout.toString())) {
        var line = raw;
        if (line.toLowerCase().startsWith(pathLower)) line = line.substring(path.length);
        line = line.trim();
        final colon = line.indexOf(':(');
        if (colon <= 0) continue;
        if (!allowed.contains(line.substring(0, colon).trim().toLowerCase())) return false;
        sawOwner = true;
      }
      return sawOwner;
    } catch (_) {
      return false;
    }
  }
}

/// Sanitizes an exception for ordinary logs so JSON snippets or file contents are never leaked.
String safeHoldError(Object error) {
  if (error is FileSystemException) {
    final os = error.osError?.message;
    return os == null || os.isEmpty ? error.message : '${error.message} ($os)';
  }
  if (error is FormatException) return 'invalid format';
  return '${error.runtimeType}';
}
