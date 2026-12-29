import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'kept_log.dart';
import 'p256.dart';
import 'sha256.dart';

typedef TaggedHolder = ({String id, String key});

/// Free directory aliases. Separate from the bare-name, privilege and payment
/// indices. Only the directory assigns suffixes, never a client or satellite.
class TaggedNames {
  TaggedNames(Directory? data, this._random)
    : _store = data == null
          ? null
          : KeptLog(File('${data.path}/tagged-names.log'));

  static const _version = '@tagged-v1';
  static const _cutover = '@legacy-tagged-at';
  static const _count = 9999;
  final KeptLog? _store;
  final Random _random;
  final _owners = <String, TaggedHolder>{};
  final _mine = <String, String>{};
  final _retired = <String>{};
  bool broken = false;
  int? _migratedAt;

  /// The activation deadline, committed with the complete first assignment.
  /// A restart or a clock rollback must never restore the old public aliases.
  int? get migratedAt => _migratedAt;

  /// Compare the compressed key proved at sign-in to the authenticated hub id.
  /// Forwarded claims go through the same check as local ones.
  static bool validProof(String id, String? key) {
    if (id.length != 32 || key == null || key.length != 44) return false;
    try {
      final bytes = base64Decode(key);
      return bytes.length == 33 &&
          base64Encode(bytes) == key &&
          hexOf(sha256(bytes).sublist(0, 16)) == id &&
          P256.isKey(bytes);
    } on FormatException {
      return false;
    }
  }

  /// Only a complete four-digit discriminator can resolve a person.
  static String? baseOf(String canonical) {
    final part = RegExp(
      r'^([a-z0-9][a-z0-9._]{2,19})#([0-9]{4})$',
    ).firstMatch(canonical);
    if (part == null || part[2] == '0000' || canonical.contains('..'))
      return null;
    return part[1];
  }

  String? mine(String id) => _mine[id];
  TaggedHolder? lookup(String canonical) => _owners[canonical];

  void load() {
    final store = _store;
    if (store == null || !store.file.existsSync()) return;
    try {
      final index = store.load(strict: true);
      if (store.needsSnapshot || index.remove(_version) != 1)
        throw const FormatException();
      if (index.containsKey(_cutover)) {
        final at = index.remove(_cutover) as int;
        if (at <= 0) throw const FormatException();
        _migratedAt = at;
      }
      for (final entry in index.entries) {
        if (baseOf(entry.key) == null) throw const FormatException();
        if (entry.value == 'retired') {
          _retired.add(entry.key);
          continue;
        }
        final row = entry.value as Map;
        final id = row['id'] as String, key = row['key'] as String;
        if (_mine.containsKey(id) || !validProof(id, key)) {
          throw const FormatException();
        }
        _owners[entry.key] = (id: id, key: key);
        _mine[id] = entry.key;
      }
    } catch (_) {
      // Never repair a partial index by silently reassigning somebody's tag.
      broken = true;
      stderr.writeln(
        'relay: tagged names unavailable. Restore the saved directory before retrying.',
      );
    }
  }

  /// Commit the marker and all aliases in one replacement, including when
  /// new accounts have already claimed tags during the priority interval.
  void migrate(
    int deadline,
    Iterable<({String name, String id, String key})> original,
  ) {
    if (broken || _migratedAt != null) return;
    for (final row in original) {
      if (_mine.containsKey(row.id) || !validProof(row.id, row.key)) continue;
      _assign(row.name, row.id, row.key);
    }
    _migratedAt = deadline;
    _flush(compact: true);
  }

  /// Callers validate the base and proof first. Repeating a request returns
  /// the same name, even when another device won a race to claim it.
  String? claim(String base, String id, String key) {
    if (broken) return null;
    final held = _mine[id];
    if (held != null) return baseOf(held) == base ? held : null;
    final assigned = _assign(base, id, key);
    if (assigned == null) return null;
    _store?.set(_version, 1);
    return _flush() ? assigned : null;
  }

  String? _assign(String base, String id, String key) {
    final start = _random.nextInt(_count);
    for (var i = 0; i < _count; i++) {
      final suffix = (1 + (start + i) % _count).toString().padLeft(4, '0');
      final name = '$base#$suffix';
      if (_owners.containsKey(name) || _retired.contains(name)) continue;
      _set(name, id, key);
      return name;
    }
    return null;
  }

  void _set(String name, String id, String key) {
    _owners[name] = (id: id, key: key);
    _mine[id] = name;
    _store?.set(name, {'id': id, 'key': key});
  }

  void _remove(String id) {
    final name = _mine.remove(id);
    if (name == null) return;
    _owners.remove(name);
    _retired.add(name);
    _store?.set(name, 'retired');
  }

  /// A moved identity keeps its original tag, just as it keeps the bare name.
  /// Also used when contested moves go back to the frozen old key.
  void move(String from, String to, String key) {
    final name = _mine[from];
    if (broken || from == to || name == null) return;
    if (!validProof(to, key)) {
      broken = true;
      return;
    }
    _remove(to);
    _mine.remove(from);
    _set(name, to, key);
    _flush(compact: true);
  }

  bool forget(String id) {
    if (broken) return false;
    if (!_mine.containsKey(id)) return true;
    _remove(id);
    // Keep the suffix unavailable to impersonators and remove all old
    // references to the identity from this directory before acknowledging.
    return _flush(compact: true);
  }

  bool _flush({bool compact = false}) {
    final store = _store;
    if (store == null) return true;
    final saved = store.flushNow(
      standing:
          _owners.length + _retired.length + (_migratedAt == null ? 1 : 2),
      compact: compact,
      all: () => {
        _version: 1,
        _cutover: ?_migratedAt,
        for (final retired in _retired) retired: 'retired',
        for (final e in _owners.entries)
          e.key: {'id': e.value.id, 'key': e.value.key},
      },
    );
    if (!saved) broken = true;
    return saved;
  }
}
