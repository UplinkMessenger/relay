import 'dart:io';

import 'kept_whole.dart';

/// The helper is the NFT buyer. The payer and final owner cannot be inferred
/// from that address, so seal them with the checkout nonce before signing.
typedef BatchSeal = ({
  String payer,
  String recipient,
  String nonce,
  int deadline,
});
typedef _Hold = ({
  String id,
  int expires,
  String? buyer,
  bool secondary,
  BatchSeal? batch,
});

/// Short checkout holds. Only the directory that arbitrates free claims writes
/// this file. A hold conveys neither ownership nor an authorization to mint.
class UsernameHolds {
  UsernameHolds(Directory? directory)
    : _store = directory == null
          ? null
          : KeptWhole(File('${directory.path}/username-holds.json'));

  static const lifetime = Duration(minutes: 10);
  static const _capacity = 2048;
  final KeptWhole? _store;
  final _holds = <String, _Hold>{};
  final _attempts = <String, List<int>>{};
  bool broken = false;

  void load(int now) {
    final file = _store?.file;
    if (file == null || !file.existsSync()) return;
    try {
      final entries = KeptWhole.read(file) as Map;
      if (entries.length > _capacity) throw const FormatException();
      for (final e in entries.entries) {
        final entry = e.value as Map;
        final expires = entry['expires'] as int;
        final buyer = entry['buyer'] as String?;
        if (entry.containsKey('buyer') && !validBuyer(buyer)) {
          throw const FormatException();
        }
        if (!RegExp(r'^[0-9a-f]{64}$').hasMatch(e.key as String))
          throw const FormatException();
        final secondary = entry.containsKey('secondary')
            ? entry['secondary'] as bool
            : false;
        if (secondary &&
            (!RegExp(r'^[0-9a-f]{32}$').hasMatch(entry['id'] as String) ||
                expires > now + lifetime.inMilliseconds))
          throw const FormatException();
        BatchSeal? batch;
        if (entry.containsKey('batch')) {
          if (expires > now + lifetime.inMilliseconds)
            throw const FormatException();
          final record = entry['batch'] as Map;
          batch = (
            payer: record['payer'] as String,
            recipient: record['recipient'] as String,
            nonce: record['nonce'] as String,
            deadline: record['deadline'] as int,
          );
          if (buyer == null ||
              !_validSeal(batch, buyer, expires) ||
              !RegExp(r'^[0-9a-f]{32}$').hasMatch(entry['id'] as String)) {
            throw const FormatException();
          }
        }
        if (expires > now)
          _holds[e.key as String] = (
            id: entry['id'] as String,
            secondary: secondary,
            expires: expires,
            buyer: buyer,
            batch: batch,
          );
      }
    } catch (_) {
      // Never let a bad snapshot free a name early for another account.
      broken = true;
    }
  }

  bool _save() =>
      _store?.now({
        for (final e in _holds.entries)
          e.key: {
            'id': e.value.id,
            'expires': e.value.expires,
            'buyer': ?e.value.buyer,
            if (e.value.batch case final b?)
              'batch': {
                'payer': b.payer,
                'recipient': b.recipient,
                'nonce': b.nonce,
                'deadline': b.deadline,
              },
            if (e.value.secondary) 'secondary': true,
          },
      }) ??
      true;

  void sweep(int now) {
    final before = _holds.length;
    _holds.removeWhere((_, v) => v.expires <= now);
    if (!broken && before != _holds.length) _save();
    _attempts.removeWhere(
      (_, times) =>
          times.isEmpty || now - times.last >= Duration.millisecondsPerHour,
    );
  }

  bool allow(String bucket, int now, int max) {
    if (!_attempts.containsKey(bucket) && _attempts.length >= 16384)
      return false;
    final times = _attempts[bucket] ??= [];
    times.removeWhere((t) => now - t >= Duration.millisecondsPerHour);
    if (times.length >= max) return false;
    times.add(now);
    return true;
  }

  _Hold? at(String key, int now) {
    final hold = _holds[key];
    return hold == null || hold.expires <= now ? null : hold;
  }

  bool blocks(String key, String id, int now) {
    final hold = at(key, now);
    return broken || (hold != null && hold.id != id);
  }

  /// No async gap between checking availability, persisting and replying.
  /// Retrying a checkout can read the original expiry but never extend it.
  String? reserve(
    String key,
    String id,
    String place,
    int now, {
    bool secondary = false,
    bool Function(String key)? issued,
  }) {
    if (broken) return 'down';
    final existing = at(key, now);
    if (existing != null) return existing.id == id ? null : 'unavailable';
    final why = _retire(id, now, issued);
    if (why != null) return why;
    if (_holds.length >= _capacity ||
        !allow('id/$id', now, 3) ||
        !allow('starts/$id', now, 12) ||
        (place.isNotEmpty && !allow('from/$place', now, 12)))
      return 'limit';
    _holds[key] = (
      id: id,
      expires: now + lifetime.inMilliseconds,
      buyer: null,
      batch: null,
      secondary: secondary,
    );
    if (_save()) return null;
    _holds.remove(key);
    return 'down';
  }

  // A single request cannot overlap any unfinished row of another batch.
  // Only finalized issuance returns attempt credit. Never credit the hourly cap.
  String? _retire(String id, int now, bool Function(String)? issued) {
    final completed = <String, _Hold>{};
    for (final entry in _holds.entries) {
      final previous = entry.value;
      if (previous.expires <= now || previous.id != id) continue;
      if (previous.buyer == null || issued?.call(entry.key) != true)
        return 'conflict';
      completed[entry.key] = previous;
    }
    if (completed.isEmpty) return null;
    for (final key in completed.keys) {
      _holds.remove(key);
    }
    if (!_save()) {
      _holds.addAll(completed);
      return 'down';
    }
    for (final hold in completed.values) {
      _attempts['id/$id']?.remove(hold.expires - lifetime.inMilliseconds);
    }
    return null;
  }

  static const batchLimit = 3;
  static bool _validSeal(BatchSeal b, String helper, int expires) =>
      validBuyer(b.payer) &&
      validBuyer(b.recipient) &&
      b.payer != helper &&
      b.recipient != helper &&
      RegExp(r'^0x[0-9a-f]{64}$').hasMatch(b.nonce) &&
      b.deadline > 0 &&
      b.deadline <= expires ~/ 1000 &&
      b.deadline > (expires - lifetime.inMilliseconds) ~/ 1000;

  /// Commit every new row in a single durable snapshot. All retries are
  /// restricted to exactly the originally signed terms and time window.
  bool lockBatch(
    String id,
    String place,
    String helper,
    Map<String, BatchSeal> rows,
    int now, {
    required bool secondary,
    required bool Function(String key)? issued,
  }) {
    final expires = now + lifetime.inMilliseconds;
    if (broken ||
        rows.isEmpty ||
        rows.length > batchLimit ||
        !validBuyer(helper) ||
        !RegExp(r'^[0-9a-f]{32}$').hasMatch(id) ||
        rows.entries.any(
          (e) =>
              !RegExp(r'^[0-9a-f]{64}$').hasMatch(e.key) ||
              !_validSeal(e.value, helper, expires) ||
              e.value.deadline <= now ~/ 1000 ||
              e.value.payer != rows.values.first.payer,
        ))
      return false;
    if (rows.keys.any((k) => at(k, now) != null)) {
      return rows.entries.every((e) {
        final h = at(e.key, now);
        return h != null &&
            h.id == id &&
            h.buyer == helper &&
            h.secondary == secondary &&
            h.batch == e.value;
      });
    }
    if (_retire(id, now, issued) != null ||
        _holds.length + rows.length > _capacity)
      return false;
    for (var i = 0; i < rows.length; i++) {
      if (!allow('id/$id', now, 3) ||
          !allow('starts/$id', now, 12) ||
          place.isNotEmpty && !allow('from/$place', now, 12))
        return false;
    }
    for (final e in rows.entries) {
      _holds[e.key] = (
        id: id,
        expires: expires,
        buyer: helper,
        secondary: secondary,
        batch: e.value,
      );
    }
    if (_save()) return true;
    for (final key in rows.keys) {
      _holds.remove(key);
    }
    return false;
  }

  static bool validBuyer(String? buyer) =>
      buyer != null &&
      buyer.length == 42 &&
      RegExp(r'^0x[0-9a-f]{40}$').hasMatch(buyer) &&
      buyer != '0x${'0' * 40}';

  /// Once a voucher can exist, its hold stays locked to this buyer until
  /// the original expiry. An interrupted request can retry the same checkout.
  bool seal(String key, String id, int expires, String buyer, int now) {
    final hold = at(key, now);
    if (broken ||
        hold == null ||
        hold.id != id ||
        hold.batch != null ||
        hold.expires != expires ||
        !validBuyer(buyer))
      return false;
    if (hold.buyer != null) return hold.buyer == buyer;
    _holds[key] = (
      id: id,
      expires: expires,
      buyer: buyer,
      batch: null,
      secondary: hold.secondary,
    );
    if (_save()) return true;
    _holds[key] = hold;
    return false;
  }

  bool cancel(String key, String id) {
    final hold = _holds[key];
    if (broken || hold == null || hold.id != id || hold.buyer != null)
      return false;
    _holds.remove(key);
    if (_save()) return true;
    _holds[key] = hold;
    return false;
  }
}
