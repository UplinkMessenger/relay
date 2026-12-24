import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'kept_whole.dart' show KeptWhole;
import 'p256.dart';

/// Waking an app that is closed when something is held for it (Android checks
/// every fifteen minutes on its own, hub.dart's `peek`): an iPhone says, over its connection, the token Apple gave it
/// for push notifications, and when a packet is held for it this asks Apple to show "New message".
///
/// - **What is kept** (`pushes.json`): per device of an install (the `device` its hello says: two iPhones signed in to
///   one account are one install to the hub, each with a token of its own), the token and whether it is Apple's sandbox
///   (a build from Xcode) or production, and the day. Nothing about who sent what: the notification says only that
///   something came. An app from before devices says none, and is kept as the install's device '' as it always was.
///   One device saying `{"push": null}` (a wiped or signed-out iPhone) takes its own token alone, never a sibling's
///   (third review); what is held wakes every device of the install that gave one.
/// - **How often**: at most once a minute per install ([quiet]), however much is held.
/// - **Apple's side** needs a key from the Apple Developer account (an APNs .p8 file, its key id, the team id and the
///   app's bundle id: [ApnsConfig.fromEnvironment]). Without one nothing is sent and registrations are still kept.
class Pushes {
  Pushes({this.dataDir, ApnsConfig? config, this.send, DateTime Function()? now, this.quiet = const Duration(minutes: 1), this.saveDelay = const Duration(seconds: 2)})
      : config = config ?? const ApnsConfig(),
        _now = now ?? DateTime.now {
    _load();
  }

  final Directory? dataDir;
  final ApnsConfig config;
  final Duration quiet;
  final Duration saveDelay;
  final DateTime Function() _now;

  /// Sends one notification to a token; Apple's by default ([Apns.send]). A test gives its own.
  final Future<bool> Function(String token, bool sandbox)? send;

  /// `install|device` -> its token (a key from before devices, the install alone, is read as `install|`).
  final Map<String, _PushToken> _tokens = {};

  // Keep the disk format unchanged. Each install has at most devicesMost current keys.
  final Map<String, List<String>> _devices = {};

  void _put(String key, _PushToken value) {
    if (!_tokens.containsKey(key)) (_devices[_idOf(key)] ??= []).add(key);
    _tokens[key] = value;
  }

  void _forget(String key) {
    if (_tokens.remove(key) == null) return;
    final id = _idOf(key);
    final keys = _devices[id]!..remove(key);
    if (keys.isEmpty) {
      _devices.remove(id);
      _last.remove(id);
    }
  }

  /// The key a device's token is kept under, and the install such a key belongs to.
  static String _key(String id, String device) => '$id|$device';
  static String _idOf(String key) => key.contains('|') ? key.substring(0, key.indexOf('|')) : key;
  final Map<String, DateTime> _last = {};
  Apns? _apns;

  File? get _file => dataDir == null ? null : File('${dataDir!.path}/pushes.json');

  int get registered => _tokens.length;

  /// Reads pushes.json: `{<name>: {t: token, s: sandbox, d: day}}`. One that can't be read is started empty.
  void _load() {
    final f = _file;
    if (f == null || !f.existsSync()) return;
    try {
      final j = KeptWhole.read(f) as Map;
      for (final e in j.entries) {
        final v = e.value as Map;
        final key = '${e.key}';
        _put(key.contains('|') ? key : _key(key, ''), _PushToken(token: '${v['t']}', sandbox: v['s'] == true, day: '${v['d']}'));
      }
    } catch (_) {}
  }

  /// Writes every token off the relay isolate via [KeptWhole.soon] (atomic temp-file write + rename, owner-only): at
  /// once when nothing was written lately, else coalesced after [saveDelay]. [flush] writes synchronously for shutdown
  /// or tests and invalidates any in-flight background write so stale state never overwrites newer state.
  void _save() {
    if (_whole == null || _closing) return;
    _dirty = true;
    _generation++;
    final last = _saved;
    if (last == null || _now().difference(last).abs() >= saveDelay) {
      return _saveAsync();
    }
    _saver ??= Timer(saveDelay, _saveAsync);
  }

  void _saveAsync() {
    _saver?.cancel();
    _saver = null;
    final whole = _whole;
    if (whole == null || !_dirty || _closing) return;
    _saved = _now();
    final at = _generation;
    unawaited(whole.soon(() => _tokens, done: () {
      if (at == _generation) _dirty = false;
      _degraded = false;
    }));
  }

  late final KeptWhole? _whole = _file == null ? null : KeptWhole(_file!);
  Timer? _saver;
  DateTime? _saved;
  bool _dirty = false;
  int _generation = 0;

  bool _degraded = false;
  bool get degraded => _degraded || (_whole?.degraded ?? false);
  bool _closing = false;

  /// Waits for any background write in flight to finish.
  Future<void> settled() => _whole?.settled() ?? Future.value();

  void flush({bool closing = false}) {
    if (closing) _closing = true;
    final whole = _whole;
    _saver?.cancel();
    _saver = null;
    if (whole == null || (!_dirty && !whole.waiting)) return;
    _dirty = false;
    _saved = _now();
    if (whole.now(_tokens)) {
      _degraded = false;
    } else {
      _degraded = _dirty = true;
      if (!_closing) _saver ??= Timer(const Duration(seconds: 5), _saveAsync);
    }
  }

  /// The most devices of one install a token is kept for (as many as may be signed in under one name at once), and
  /// the most tokens kept in all: one key said a token for device after device it made up, and each was kept (L13).
  /// Past the first the install's oldest goes; past the second a new one is not kept.
  static const devicesMost = 8, tokensMost = 200000;

  /// What an install's [device] says about its token (`{"push": {"apns": "<hex>", "sandbox": true}}`, or
  /// `{"push": null}` to forget it). Said over its own connection, so only it can set its own; and its own device's
  /// alone. The same token kept under another of the install's devices (the same iPhone before it said which device it
  /// is) is taken off there.
  void said(String id, Object? what, {String device = ''}) {
    final key = _key(id, device);
    if (what is Map && what['apns'] is String && RegExp(r'^[0-9a-fA-F]{32,200}$').hasMatch(what['apns'] as String)) {
      final token = (what['apns'] as String).toLowerCase();
      for (final k in _devices[id]?.toList() ?? const <String>[]) {
        if (k != key && _tokens[k]!.token == token) _forget(k);
      }
      if (!_tokens.containsKey(key)) {
        final mine = _devices[id]?.toList() ?? const <String>[];
        if (mine.length >= devicesMost) {
          mine.sort((a, b) => _tokens[a]!.day.compareTo(_tokens[b]!.day));
          _forget(mine.first);
        } else if (_tokens.length >= tokensMost) {
          return;
        }
      }
      _put(key, _PushToken(token: token, sandbox: what['sandbox'] == true, day: _now().toIso8601String().substring(0, 10)));
    } else {
      _forget(key);
    }
    _save();
  }

  /// Something was held for [id], who is not connected: each of their devices that gave a token is asked to wake, if
  /// it can be.
  void held(String id) {
    final now = _now();
    final last = _last[id];
    if (last != null && !now.isBefore(last) && now.difference(last) < quiet) return;
    final mine = _devices[id]?.toList() ?? const <String>[];
    if (mine.isEmpty) return;
    _last.remove(id);
    _last[id] = now;
    // (Only those of the last [quiet] matter: the rest are let go once there are many.)
    while (_last.length > 50000 && now.difference(_last.values.first) >= quiet) {
      _last.remove(_last.keys.first);
    }
    if (send == null && !config.ready) return;
    for (final key in mine) {
      if (_queue.length >= 1024) {
        dropped++;
        continue;
      }
      _queue.add(key);
    }
    _pump();
  }

  final _queue = <String>{};
  int _active = 0;
  int dropped = 0;
  int failed = 0;

  void _pump() {
    while (!_closing && _active < 8 && _queue.isNotEmpty) {
      final key = _queue.first;
      _queue.remove(key);
      final value = _tokens[key];
      if (value == null) continue;
      _active++;
      unawaited(_deliver(key, value.token, value.sandbox).whenComplete(() {
        _active--;
        _pump();
      }));
    }
  }

  Future<void> _deliver(String key, String token, bool sandbox) async {
    try {
      final s = send;
      final result = s == null
          ? await (_apns ??= Apns(config)).send(token, sandbox: sandbox)
          : (ok: await s(token, sandbox), gone: false);
      if (!result.ok) failed++;
      final current = _tokens[key];
      if (!_closing && result.gone && current?.token == token && current?.sandbox == sandbox) {
        _forget(key);
        _save();
      }
    } catch (_) {
      failed++;
    }
  }
}

/// One device's push token entry, deeply immutable so [KeptWhole.soon] sends it to a worker isolate without copying
/// nested maps on the relay isolate.
@pragma('vm:deeply-immutable')
final class _PushToken {
  const _PushToken({required this.token, required this.sandbox, required this.day});

  final String token;
  final bool sandbox;
  final String day;

  Map<String, Object> toJson() => {'t': token, 's': sandbox, 'd': day};
}

/// Apple's push service: what is needed to speak to it (from the environment on the server).
class ApnsConfig {
  const ApnsConfig({this.keyFile = '', this.keyId = '', this.teamId = '', this.topic = ''});

  factory ApnsConfig.fromEnvironment(Map<String, String> env) => ApnsConfig(
        keyFile: env['GHOST_APNS_KEY_FILE'] ?? '',
        keyId: env['GHOST_APNS_KEY_ID'] ?? '',
        teamId: env['GHOST_APNS_TEAM_ID'] ?? '',
        topic: env['GHOST_APNS_TOPIC'] ?? 'com.infamousvague.ghostmessaging',
      );

  /// The .p8 file Apple gave for the key.
  final String keyFile;
  final String keyId;
  final String teamId;

  /// The app's bundle id.
  final String topic;

  /// Whether everything needed is set and the key's file is there; where not, nothing is sent.
  bool get ready => keyFile.isNotEmpty && keyId.isNotEmpty && teamId.isNotEmpty && topic.isNotEmpty && File(keyFile).existsSync();
}

/// Sends to Apple: a token signed with the key (ES256, made again every fifty minutes), over HTTP/2, which Dart's
/// own client does not speak, so by `curl --http2` (the server has it); nothing fetched into the relay.
class Apns {
  Apns(this.config);
  final ApnsConfig config;
  String? _jwt;
  DateTime? _made;

  /// The private key's 32 bytes, from the PKCS#8 the .p8 holds: the OCTET STRING after the version inside the
  /// ECPrivateKey (04 20 then the key).
  static List<int> scalarOf(String pem) {
    final der = base64Decode(pem.split('\n').where((l) => !l.startsWith('-----') && l.trim().isNotEmpty).join());
    for (var i = 0; i + 34 <= der.length; i++) {
      // ECPrivateKey: 02 01 01 (version 1), then 04 20 (32 bytes).
      if (der[i] == 0x02 && der[i + 1] == 0x01 && der[i + 2] == 0x01 && der[i + 3] == 0x04 && der[i + 4] == 0x20) {
        return der.sublist(i + 5, i + 37);
      }
    }
    throw const FormatException('No P-256 private key in that .p8');
  }

  static String _b64(List<int> b) => base64Url.encode(b).replaceAll('=', '');

  /// A provider token for Apple: header and claims, signed ES256 with the key.
  static String token(List<int> scalar, {required String keyId, required String teamId, required int issuedAt, Random? random}) {
    final header = _b64(utf8.encode(jsonEncode({'alg': 'ES256', 'kid': keyId})));
    final claims = _b64(utf8.encode(jsonEncode({'iss': teamId, 'iat': issuedAt})));
    final signed = '$header.$claims';
    final rnd = random ?? Random.secure();
    final nonce = [for (var i = 0; i < 32; i++) rnd.nextInt(256)];
    return '$signed.${_b64(P256.sign(scalar, utf8.encode(signed), nonce))}';
  }

  /// The provider token in use, made again once it is fifty minutes old (Apple takes one for an hour).
  String _jwtNow() {
    final now = DateTime.now();
    if (_jwt == null || _made == null || now.difference(_made!) > const Duration(minutes: 50)) {
      final scalar = scalarOf(File(config.keyFile).readAsStringSync());
      _jwt = token(scalar, keyId: config.keyId, teamId: config.teamId, issuedAt: now.millisecondsSinceEpoch ~/ 1000);
      _made = now;
    }
    return _jwt!;
  }

  /// The relay cannot read the message. The tone is bundled in the iOS app.
  static const payload = '{"aps":{"alert":{"title":"Uplink","body":"New message"},"sound":"new-message.wav","thread-id":"ghost"}}';

  /// What curl is run with to post [payload] to [url], and what it is given on its standard input: the headers, one
  /// a line (`-H @-`), so the provider token [jwt] is never among the arguments, which anyone on the machine can read
  /// in the list of processes.
  static (List<String>, String) curlFor(String url, {required String jwt, required String topic}) => (
        ['--http2', '-s', '-o', '/dev/stderr', '-w', '%{http_code}', '--max-time', '15', '-H', '@-', '-d', payload, url],
        'authorization: bearer $jwt\napns-topic: $topic\napns-push-type: alert\napns-priority: 10\n',
      );

  /// Runs curl with [args], [input] on its standard input: what it printed on stdout and on stderr.
  static Future<(String, String)> curl(List<String> args, String input) async {
    final p = await Process.start('curl', args);
    final out = p.stdout.transform(utf8.decoder).join(), err = p.stderr.transform(const Utf8Decoder(allowMalformed: true)).join();
    try {
      p.stdin.write(input);
      await p.stdin.close();
    } catch (_) {
      // curl ended before it read them: its status says what happened.
    }
    await p.exitCode;
    return (await out, await err);
  }

  /// Asks Apple to show [payload] on the device with [token]; true where Apple took it (200). curl prints the status
  /// on stdout and Apple's answer on stderr, which is read for why a token was refused (per attempt).
  Future<({bool ok, bool gone})> send(String token, {bool sandbox = false}) async {
    final host = sandbox ? 'api.sandbox.push.apple.com' : 'api.push.apple.com';
    try {
      final (args, input) = curlFor('https://$host/3/device/$token', jwt: _jwtNow(), topic: config.topic);
      final (out, err) = await curl(args, input);
      final status = out.trim();
      final gone = status == '410' || err.contains('BadDeviceToken') || err.contains('Unregistered');
      return (ok: status == '200', gone: gone);
    } catch (_) {
      return (ok: false, gone: false);
    }
  }
}
