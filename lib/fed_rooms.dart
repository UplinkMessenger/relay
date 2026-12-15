/// Room connection lifecycle over federated relay links (`GHOST_ROOM_HOME`).
///
/// Extracted from `federation.dart` so room session framing, link selection,
/// disconnect/reconnect notifications, guest lifecycle, and room-owner lookups
/// evolve and test independently from packet routing.
library;

import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'sha256.dart';

/// A proven relay link as room connections see it.
abstract class RoomWire {
  /// Unique link number assigned on this relay (used to pin guest sessions).
  int get n;

  /// Remote relay's 32-hex identifier.
  String get id;

  /// Remote relay's verified hub address, or null if it has none.
  String? get url;

  /// Whether the underlying transport socket is currently open.
  bool get isOpen;

  /// Sends a text or binary frame over the link.
  void add(Object data);

  /// Records recent activity on the link.
  void touch(DateTime now);
}

/// Manages room traffic framing, home-link selection, guest link lifecycle,
/// disconnect/reconnect notifications, and room-owner lookups across relays.
class RoomConnections {
  RoomConnections({
    required this.roomHome,
    required bool Function(RoomWire wire) isKept,
    DateTime Function()? now,
    Random? random,
    void Function(RoomWire wire, Map<String, Object?> message)? tell,
  })  : _isKept = isKept,
        _now = now ?? DateTime.now,
        _random = random ?? Random.secure(),
        _tell = tell ?? _defaultTell;

  /// Wire frame opcodes for room traffic kept on [roomHome].
  static const roomOut = 40;
  static const roomBack = 41;
  static const roomGone = 42;

  /// Cache freshness, fallback retention, query timeout, and entry cap for room-owner lookups.
  static const roomOwnerFresh = Duration(minutes: 10);
  static const roomOwnerKept = Duration(days: 7);
  static const roomOwnerWithin = Duration(seconds: 5);
  static const roomOwnersMost = 4096;

  static const _present = '{"present":true';
  static final _hexOnly = RegExp(r'^[0-9a-f]+$');

  /// Canonical hub URL of the rooms' relay, or '' when this relay keeps rooms locally.
  final String roomHome;
  final bool Function(RoomWire wire) _isKept;
  final DateTime Function() _now;
  final Random _random;
  final void Function(RoomWire wire, Map<String, Object?> message) _tell;

  /// Active proven links tracked in connection order (newest last).
  final List<RoomWire> _links = [];

  /// Callbacks wired by the local hub.
  void Function(int link, int u, String id, String device, Object data) onGuest = (_, _, _, _, _) {};
  void Function(int link, int u) onGuestGone = (_, _) {};
  void Function(int link) onGuestsGone = (_) {};
  void Function(int u, Object data) onRoomBack = (_, _) {};
  void Function() onRoomHome = () {};

  /// Cached room owners reported by [roomHome], and in-flight owner queries keyed by sequence number.
  final LinkedHashMap<String, ({String owner, DateTime at})> _roomOwners = LinkedHashMap();
  final Map<int, ({int link, Completer<Map?> completer})> _ownerAsks = {};
  int _ownerSeq = 0;

  late final List<int> _placeSecret = [for (var i = 0; i < 32; i++) _random.nextInt(256)];

  static void _defaultTell(RoomWire wire, Map<String, Object?> message) {
    if (!wire.isOpen) return;
    try {
      wire.add(jsonEncode(message));
    } catch (_) {}
  }

  static bool _hex(Object? text, int length) => text is String && text.length == length && _hexOnly.hasMatch(text);
  static List<int> _unhex(String text) => [for (var i = 0; i + 1 < text.length; i += 2) int.parse(text.substring(i, i + 2), radix: 16)];
  static List<int> _said(Object data) => data is String ? [0, ...utf8.encode(data)] : [1, ...(data as List<int>)];
  static Object? _unsaid(List<int> bytes) {
    if (bytes.isEmpty) return null;
    if (bytes[0] == 1) return Uint8List.fromList(bytes.sublist(1));
    try {
      return bytes[0] == 0 ? utf8.decode(bytes.sublist(1)) : null;
    } catch (_) {
      return null;
    }
  }

  static List<int> _u(int u) => [(u >> 24) & 255, (u >> 16) & 255, (u >> 8) & 255, u & 255];
  static int _uOf(List<int> b) => (b[1] << 24) | (b[2] << 16) | (b[3] << 8) | b[4];

  /// Registers [wire] as active and notifies [onRoomHome] if it connects to [roomHome].
  void linked(RoomWire wire) {
    if (!_links.contains(wire)) _links.add(wire);
    if (roomHome.isNotEmpty && wire.url == roomHome) onRoomHome();
  }

  /// Removes [wire] on disconnect, unblocks any pending owner queries bound to it,
  /// notifies [onGuestsGone], and notifies [onRoomHome] if it was a link to [roomHome].
  void lost(RoomWire wire) {
    if (!_links.remove(wire)) return;
    for (final entry in _ownerAsks.entries.toList()) {
      if (entry.value.link == wire.n) {
        _ownerAsks.remove(entry.key);
        if (!entry.value.completer.isCompleted) entry.value.completer.complete(null);
      }
    }
    onGuestsGone(wire.n);
    if (roomHome.isNotEmpty && wire.url == roomHome) onRoomHome();
  }

  /// Clears tracked links and fails any pending owner queries (for shutdown).
  void clear() {
    for (final entry in _ownerAsks.values.toList()) {
      if (!entry.completer.isCompleted) entry.completer.complete(null);
    }
    _ownerAsks.clear();
    _links.clear();
  }

  /// The newest open link to [roomHome], or null when none is configured or up.
  RoomWire? get homeLink {
    if (roomHome.isEmpty) return null;
    for (final l in _links.reversed) {
      if (l.url == roomHome && l.isOpen) return l;
    }
    return null;
  }

  /// Whether this relay's people's rooms are currently hosted on an open [roomHome] link.
  bool get roomsAway => homeLink != null;

  /// The link number to [roomHome] that a newly signed-in connection pins itself to, or null.
  int? get homeLinkNumber => homeLink?.n;

  /// Open link numbers currently connected to [roomHome], oldest first.
  List<int> get homeLinkNumbers => [
        for (final l in _links)
          if (roomHome.isNotEmpty && l.url == roomHome && l.isOpen) l.n,
      ];

  /// Whether link [n] is currently an open link to [roomHome].
  bool homeLinkOpen(int n) => roomHome.isNotEmpty && _links.any((l) => l.n == n && l.url == roomHome && l.isOpen);

  RoomWire? _homeLinkNumbered(int n) {
    if (roomHome.isEmpty) return null;
    for (final l in _links) {
      if (l.n == n && l.url == roomHome && l.isOpen) return l;
    }
    return null;
  }

  /// Whether link [n] is currently open for a guest connection hosted here.
  bool guestLinkOpen(int n) => _links.any((l) => l.n == n && l.isOpen);

  /// Stable per-run anonymized 16-hex mark for [place], sent to [roomHome] so per-place limits work without leaking IPs.
  String placeMark(String place) => hexOf(sha256([..._placeSecret, ...utf8.encode(place)]).sublist(0, 8));

  /// Sends a room message or frame from local connection [u] ([id], [device]) to [roomHome] over pinned link [over].
  bool roomTo(int u, String id, String device, Object data, {required int over, String place = ''}) {
    final link = _homeLinkNumbered(over);
    if (link == null) return false;
    final dev = utf8.encode(device);
    if (dev.length > 255) return false;
    if (place.isNotEmpty && data is String && data.startsWith(_present) && data.length <= 4096) {
      try {
        data = jsonEncode({...(jsonDecode(data) as Map), 'g': placeMark(place)});
      } catch (_) {}
    }
    try {
      link.add(Uint8List.fromList([roomOut, ..._u(u), ..._unhex(id), dev.length, ...dev, ..._said(data)]));
      link.touch(_now());
      return true;
    } catch (_) {
      return false;
    }
  }

  /// Notifies [roomHome] over pinned link [over] that local connection [u] closed.
  void roomEnded(int u, {required int over}) {
    final link = _homeLinkNumbered(over);
    if (link == null) return;
    try {
      link.add(Uint8List.fromList([roomGone, ..._u(u)]));
    } catch (_) {}
  }

  /// Sends [data] back from the rooms' relay to guest connection [u] on link [n].
  void roomBackTo(int n, int u, Object data) {
    for (final l in _links) {
      if (l.n != n || !l.isOpen) continue;
      try {
        l.add(Uint8List.fromList([roomBack, ..._u(u), ..._said(data)]));
        l.touch(_now());
      } catch (_) {}
      return;
    }
  }

  /// Handles an inbound binary room frame ([roomOut], [roomGone], [roomBack]) received on [link].
  void frame(RoomWire link, List<int> data) {
    if (data.length < 5) return;
    final u = _uOf(data);
    if (data[0] == roomBack) {
      if (roomHome.isEmpty || link.url != roomHome) return;
      final said = _unsaid(data.sublist(5));
      if (said != null) onRoomBack(u, said);
      return;
    }
    if (!_isKept(link)) return;
    link.touch(_now());
    if (data[0] == roomGone) return onGuestGone(link.n, u);
    if (data.length < 22) return;
    final id = hexOf(data.sublist(5, 21));
    final len = data[21];
    if (data.length < 22 + len) return;
    String device;
    try {
      device = utf8.decode(data.sublist(22, 22 + len));
    } catch (_) {
      return;
    }
    final said = _unsaid(data.sublist(22 + len));
    if (said == null) return;
    var place = '${link.id}|';
    if (said is String && said.startsWith(_present) && said.length <= 4096) {
      try {
        final g = (jsonDecode(said) as Map)['g'];
        if (_hex(g, 16)) place = '${link.id}|$g';
      } catch (_) {}
    }
    final told = onGuest;
    if (told is void Function(int, int, String, String, Object, {String place})) {
      told(link.n, u, id, device, said, place: place);
    } else {
      told(link.n, u, id, device, said);
    }
  }

  /// Resolves the owner of each circle room in [rooms], querying [roomHome] over its active link when needed and
  /// falling back to cached owners within [roomOwnerKept] if the link is down or drops mid-query.
  Future<Map<String, String?>> ownersOf(
    Set<String> rooms, {
    required String Function(String roomHash)? localOwner,
    required bool isSelfRoomHome,
  }) async {
    final out = <String, String?>{};
    if (rooms.isEmpty) return out;
    if (roomHome.isEmpty || isSelfRoomHome) {
      for (final r in rooms) {
        out[r] = localOwner?.call(r) ?? '';
      }
      return out;
    }
    final now = _now();
    final ask = <String>[];
    for (final r in rooms) {
      final had = _roomOwners[r];
      if (had != null && now.difference(had.at) < roomOwnerFresh) {
        out[r] = had.owner;
      } else {
        ask.add(r);
      }
    }
    if (ask.isNotEmpty) {
      final link = homeLink;
      Map? said;
      if (link != null) {
        final q = _ownerSeq = (_ownerSeq + 1) & 0x7fffffff;
        final answer = Completer<Map?>();
        _ownerAsks[q] = (link: link.n, completer: answer);
        _tell(link, {'fed': 'room-owner', 'q': q, 'rooms': ask});
        said = await answer.future.timeout(roomOwnerWithin, onTimeout: () => null);
        _ownerAsks.remove(q);
      }
      final at = _now();
      for (final r in ask) {
        final o = said?[r];
        if (o is String && _hex(o, 32)) {
          _roomOwners.remove(r);
          _roomOwners[r] = (owner: o, at: at);
          out[r] = o;
        } else if (o == '') {
          _roomOwners.remove(r);
          out[r] = '';
        } else {
          final had = _roomOwners[r];
          out[r] = had != null && at.difference(had.at) < roomOwnerKept ? had.owner : null;
        }
      }
      while (_roomOwners.length > roomOwnersMost) {
        _roomOwners.remove(_roomOwners.keys.first);
      }
    }
    if (localOwner != null) {
      for (final r in rooms) {
        if (out[r] == '') out[r] = localOwner(r);
      }
    }
    return out;
  }

  /// Answers a kept peer's `fed: room-owner` query from [localOwner].
  void ownersAsked(
    RoomWire link,
    Map m, {
    required String Function(String roomHash)? localOwner,
    required int maxRooms,
  }) {
    final q = m['q'], rooms = m['rooms'];
    if (q is! int || rooms is! List || !_isKept(link)) return;
    link.touch(_now());
    _tell(link, {
      'fed': 'room-owner',
      'q': q,
      'owners': {
        for (final r in rooms.take(maxRooms))
          if (r is String && _hex(r, 64)) r: localOwner?.call(r) ?? '',
      },
    });
  }

  /// Delivers a `fed: room-owner` response received on [link].
  void ownerAnswered(RoomWire link, Map m) {
    final owners = m['owners'];
    if (roomHome.isEmpty || link.url != roomHome || owners is! Map) return;
    final pending = _ownerAsks.remove(m['q']);
    if (pending != null && !pending.completer.isCompleted) {
      pending.completer.complete(owners);
    }
  }
}
