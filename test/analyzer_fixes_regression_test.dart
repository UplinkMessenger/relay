import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:ghost_relay/bounty.dart';
import 'package:ghost_relay/feedback.dart';
import 'package:ghost_relay/files.dart';
import 'package:ghost_relay/files_roster.dart';
import 'package:ghost_relay/keccak.dart';
import 'package:ghost_relay/p256.dart';
import 'package:ghost_relay/pass_on.dart';
import 'package:ghost_relay/peek.dart';
import 'package:ghost_relay/public_relays.dart';
import 'package:ghost_relay/sha256.dart';
import 'package:ghost_relay/souls_send.dart';
import 'package:ghost_relay/stardust_bridge.dart';
import 'package:ghost_relay/vpn_authority.dart';
import 'package:ghost_relay/vpn_lease.dart';
import 'package:ghost_relay/vpn_node.dart';
import 'package:test/test.dart';

/// Minimal in-memory [HttpHeaders] for driving HTTP handlers directly in regression tests.
class _FakeHeaders implements HttpHeaders {
  _FakeHeaders([Map<String, String>? initial]) {
    if (initial != null) {
      initial.forEach((k, v) => _values[k.toLowerCase()] = [v]);
    }
  }

  final Map<String, List<String>> _values = {};
  @override
  ContentType? contentType;
  @override
  int contentLength = -1;
  @override
  bool persistentConnection = true;
  @override
  bool chunkedTransferEncoding = false;
  @override
  DateTime? date;
  @override
  DateTime? expires;
  @override
  DateTime? ifModifiedSince;
  @override
  String? host;
  @override
  int? port;

  @override
  List<String>? operator [](String name) => _values[name.toLowerCase()];

  @override
  String? value(String name) {
    final v = _values[name.toLowerCase()];
    if (v == null || v.isEmpty) return null;
    if (v.length > 1) throw HttpException('More than one value for header $name');
    return v.single;
  }

  @override
  void add(String name, Object value, {bool preserveHeaderCase = false}) {
    (_values[name.toLowerCase()] ??= []).add('$value');
  }

  @override
  void set(String name, Object value, {bool preserveHeaderCase = false}) {
    _values[name.toLowerCase()] = ['$value'];
  }

  @override
  void remove(String name, Object value) {
    _values[name.toLowerCase()]?.remove('$value');
  }

  @override
  void removeAll(String name) {
    _values.remove(name.toLowerCase());
  }

  @override
  void forEach(void Function(String name, List<String> values) action) {
    _values.forEach(action);
  }

  @override
  void noFolding(String name) {}

  @override
  void clear() => _values.clear();
}

/// Fake [HttpResponse] that records every status write, body write, and close call,
/// and can inject an asynchronous error or pause on [close].
class _FakeResponse implements HttpResponse {
  _FakeResponse({this.closeError, this.closeGate});

  final Object? closeError;
  final Completer<void>? closeGate;

  final List<int> statuses = [];
  final List<int> bodyBytes = [];
  int closeCalls = 0;
  int _statusCode = HttpStatus.ok;

  @override
  int get statusCode => _statusCode;

  @override
  set statusCode(int value) {
    _statusCode = value;
    statuses.add(value);
  }

  @override
  final HttpHeaders headers = _FakeHeaders();

  @override
  bool persistentConnection = true;
  @override
  int contentLength = -1;
  @override
  bool bufferOutput = true;
  @override
  String reasonPhrase = 'OK';
  @override
  Duration? deadline;
  @override
  Encoding encoding = utf8;

  @override
  void add(List<int> data) => bodyBytes.addAll(data);

  @override
  void write(Object? object) => bodyBytes.addAll(encoding.encode('$object'));

  @override
  void writeAll(Iterable objects, [String separator = '']) => write(objects.join(separator));

  @override
  void writeln([Object? object = '']) => write('$object\n');

  @override
  void writeCharCode(int charCode) => write(String.fromCharCode(charCode));

  @override
  void addError(Object error, [StackTrace? stackTrace]) {}

  @override
  Future<void> addStream(Stream<List<int>> stream) async {
    await for (final chunk in stream) {
      bodyBytes.addAll(chunk);
    }
  }

  @override
  Future<void> flush() async {}

  @override
  Future<void> close() async {
    closeCalls++;
    if (closeGate != null) await closeGate!.future;
    if (closeError != null) throw closeError!;
  }

  @override
  Future<void> get done => Future<void>.value();

  String get bodyText => utf8.decode(bodyBytes);

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _FakeConnectionInfo implements HttpConnectionInfo {
  @override
  InternetAddress get remoteAddress => InternetAddress.loopbackIPv4;
  @override
  int get remotePort => 12345;
  @override
  int get localPort => 8080;
}

/// Fake [HttpRequest] backed by an arbitrary [Stream<Uint8List>] and [_FakeResponse].
class _FakeRequest extends Stream<Uint8List> implements HttpRequest {
  _FakeRequest({
    required this.method,
    required this.uri,
    Map<String, String>? headers,
    Stream<Uint8List>? body,
    this.contentLength = -1,
    _FakeResponse? response,
  })  : headers = _FakeHeaders(headers),
        _body = body ?? const Stream<Uint8List>.empty(),
        response = response ?? _FakeResponse();

  @override
  final String method;
  @override
  final Uri uri;
  @override
  Uri get requestedUri => uri;
  @override
  final HttpHeaders headers;
  @override
  final int contentLength;
  @override
  final _FakeResponse response;
  @override
  final HttpConnectionInfo connectionInfo = _FakeConnectionInfo();

  final Stream<Uint8List> _body;

  @override
  StreamSubscription<Uint8List> listen(
    void Function(Uint8List event)? onData, {
    Function? onError,
    void Function()? onDone,
    bool? cancelOnError,
  }) =>
      _body.listen(onData, onError: onError, onDone: onDone, cancelOnError: cancelOnError);

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _Key {
  _Key(int seed) : scalar = List.generate(32, (i) => (seed * 37 + i * 11 + 3) & 0xff) {
    public = P256.publicOf(scalar);
    id = FilesRoster.idOf(public);
  }
  final List<int> scalar;
  late final List<int> public;
  late final String id;
  int _nonce = 1;

  String get keyHex => hexOf(public);

  Map<String, String> signWords(String words, int time) {
    final nonce = sha256([...scalar, _nonce++, ...utf8.encode(words)]);
    return {
      'x-ghost-key': base64Encode(public),
      'x-ghost-time': '$time',
      'x-ghost-sig': base64Encode(P256.sign(scalar, utf8.encode(words), nonce)),
    };
  }
}

class _NoopChain implements StardustChain {
  @override
  Future<int?> head() async => 0;
  @override
  Future<List<ChainLog>?> logs(int from, int to, List<String> addresses, List<String> topics) async => const [];
  @override
  Future<int?> blockTime(int block) async => 0;
  @override
  Future<int?> statusOf(String bridge, List<int> id, int block) async => 0;
}

class _StubPeek extends Peek {
  _StubPeek(this._onFetch);
  final Future<({int status, String type, Uint8List body})?> Function(Uri url, bool picture) _onFetch;

  @override
  Future<({int status, String type, Uint8List body})?> fetch(Uri url, {required bool picture}) => _onFetch(url, picture);
}

Stream<Uint8List> _chunks(List<Uint8List> items, {Object? cancelError}) {
  final controller = StreamController<Uint8List>();
  controller.onCancel = () async {
    if (cancelError != null) throw cancelError;
  };
  Future<void>.microtask(() {
    for (final item in items) {
      if (!controller.isClosed) controller.add(item);
    }
    if (!controller.isClosed) controller.close();
  });
  return controller.stream;
}

void main() {
  const closeFailure = SocketException('client disconnected');
  final fixedNow = DateTime.utc(2026, 12, 14, 12);
  final fixedMs = fixedNow.millisecondsSinceEpoch;
  final key = _Key(9);

  group('single HTTP response on async errors without double reply or wrong catch classification', () {
    test('Bounty: oversized body with async close error responds once with 413, never 400', () async {
      final bounty = Bounty(key: key.keyHex, give: (_, _, _) => 0, now: () => fixedNow);
      final res = _FakeResponse(closeError: closeFailure);
      final req = _FakeRequest(
        method: 'POST',
        uri: Uri.parse('http://relay.test/bounty'),
        body: _chunks([Uint8List(Bounty.most + 1)]),
        response: res,
      );

      await expectLater(bounty.handle(req), throwsA(closeFailure));
      expect(res.closeCalls, 1);
      expect(res.statuses, [HttpStatus.requestEntityTooLarge]);
      expect(res.persistentConnection, isFalse);
    });

    test('Bounty: oversized body whose stream cancel throws still responds once with 413', () async {
      final bounty = Bounty(key: key.keyHex, give: (_, _, _) => 0, now: () => fixedNow);
      final res = _FakeResponse();
      final req = _FakeRequest(
        method: 'POST',
        uri: Uri.parse('http://relay.test/bounty'),
        body: _chunks([Uint8List(Bounty.most + 1), Uint8List(10)], cancelError: const SocketException('reset on cancel')),
        response: res,
      );

      await bounty.handle(req);
      expect(res.closeCalls, 1);
      expect(res.statuses, [HttpStatus.requestEntityTooLarge]);
    });

    test('Feedback: filed ticket with async close error responds once with 200, never falls into 502 catch', () async {
      final feedback = Feedback(
        config: const FeedbackConfig(notionToken: 'ntn_test', dataSource: 'ds-1'),
        ownsName: (_, _) => false,
        now: () => fixedNow,
        notion: (method, url, headers, body) async => (
          200,
          jsonEncode({
            'id': 'page-1',
            'properties': {
              'ID': {'unique_id': {'prefix': 'GMFB', 'number': 42}},
            },
          }),
        ),
      );
      final payload = Uint8List.fromList(utf8.encode(jsonEncode({'type': 'bug', 'text': 'Something broke'})));
      final headers = key.signWords(Feedback.signedWords('/feedback', fixedMs, hexOf(sha256(payload))), fixedMs);
      final res = _FakeResponse(closeError: closeFailure);
      final req = _FakeRequest(
        method: 'POST',
        uri: Uri.parse('http://relay.test/feedback'),
        headers: headers,
        contentLength: payload.length,
        body: _chunks([payload]),
        response: res,
      );

      await expectLater(feedback.handle(req), throwsA(closeFailure));
      expect(res.closeCalls, 1);
      expect(res.statuses, [HttpStatus.ok]);
      expect(jsonDecode(res.bodyText), {'ok': true, 'id': 'GMFB-42'});
    });

    test('SoulsSend: oversized body with async close error responds once with 413, never 400', () async {
      final souls = SoulsSend(
        send: (_, _, _, _) => (error: null, receipt: null, again: false),
        receiptOf: (_, _) => null,
        soulsOf: (_) => 0,
        now: () => fixedNow,
      );
      final headers = key.signWords(SoulsSend.signedWords('/souls/send', fixedMs, hexOf(sha256(const []))), fixedMs);
      final res = _FakeResponse(closeError: closeFailure);
      final req = _FakeRequest(
        method: 'POST',
        uri: Uri.parse('http://relay.test/souls/send'),
        headers: headers,
        body: _chunks([Uint8List(SoulsSend.most + 1)]),
        response: res,
      );

      await expectLater(souls.handle(req, 'send'), throwsA(closeFailure));
      expect(res.closeCalls, 1);
      expect(res.statuses, [HttpStatus.requestEntityTooLarge]);
      expect(res.persistentConnection, isFalse);
    });

    test('StardustBridge: oversized body with async close error responds once with 413, never 400', () async {
      final bridge = StardustBridge(
        config: StardustConfig(
          chainId: 10143,
          rpc: const ['http://127.0.0.1:1'],
          token: '0x00000000000000000000000000000000000000aa',
          bridge: '0x00000000000000000000000000000000000000bb',
          signerKey: keccak256(utf8.encode('signer')),
        ),
        chain: _NoopChain(),
        soulsOf: (_) => 0,
        freeOf: (_) => 0,
        takeFree: (_, _, _, _) => false,
        creditFree: (_, _, _, _) => 0,
        phoneKeyOf: (_) => null,
        whoOf: (_) => null,
        sinceOf: (_) => null,
        now: () => fixedNow,
      );
      final headers = key.signWords(StardustBridge.signedWords('/stardust/list', fixedMs, hexOf(sha256(const []))), fixedMs);
      final res = _FakeResponse(closeError: closeFailure);
      final req = _FakeRequest(
        method: 'POST',
        uri: Uri.parse('http://relay.test/stardust/list'),
        headers: headers,
        body: _chunks([Uint8List(StardustBridge.most + 1)]),
        response: res,
      );

      await expectLater(bridge.handle(req, ['stardust', 'list']), throwsA(closeFailure));
      expect(res.closeCalls, 1);
      expect(res.statuses, [HttpStatus.requestEntityTooLarge]);
      expect(res.persistentConnection, isFalse);
    });

    test('VpnAuthority: oversized body with async close error responds once with 413, never 400', () async {
      final vpn = VpnAuthority(
        config: VpnConfig(key: key.scalar, nodes: const []),
        madeDayOf: (_) => null,
        now: () => fixedNow,
      );
      final headers = key.signWords(vpnAppWords('/vpn/challenge', fixedMs, hexOf(sha256(const []))), fixedMs);
      final res = _FakeResponse(closeError: closeFailure);
      final req = _FakeRequest(
        method: 'POST',
        uri: Uri.parse('http://relay.test/vpn/challenge'),
        headers: headers,
        body: _chunks([Uint8List(VpnAuthority.most + 1)]),
        response: res,
      );

      await expectLater(vpn.handle(req, ['vpn', 'challenge']), throwsA(closeFailure));
      expect(res.closeCalls, 1);
      expect(res.statuses, [HttpStatus.requestEntityTooLarge]);
      expect(res.persistentConnection, isFalse);
    });

    test('VpnNodeService: oversized body with async close error responds once with 413, never 400', () async {
      final node = VpnNodeService(
        code: 'ewr',
        key: key.scalar,
        authorityKey: key.public,
        authority: Uri.parse('https://relay.test/vpn'),
        subnet: 1,
        server: 'wg-pub',
        endpoint: '1.2.3.4:51820',
        run: (_, _) async => '',
        post: (_, _, _) async => null,
        now: () => fixedNow,
      );
      final res = _FakeResponse(closeError: closeFailure);
      final req = _FakeRequest(
        method: 'POST',
        uri: Uri.parse('http://relay.test/vpn-node/join'),
        body: _chunks([Uint8List(VpnNodeService.most + 1)]),
        response: res,
      );

      await expectLater(node.handle(req), throwsA(closeFailure));
      expect(res.closeCalls, 1);
      expect(res.statuses, [HttpStatus.requestEntityTooLarge]);
      expect(res.persistentConnection, isFalse);
    });
  });

  group('finally semantics and single reply in PassOn, Peek, and Files', () {
    test('PassOn: async close errors on null, success, and timeout never double-reply and always release slots', () async {
      var mode = 'null';
      final passOn = PassOn(
        what: 'usage',
        mostIn: 1024,
        mostOut: 1024,
        mostAtOnce: 1,
        mostAtOnceAPlace: 1,
        send: (_, _, _) async {
          switch (mode) {
            case 'null':
              return null;
            case 'timeout':
              throw TimeoutException('upstream timed out');
            case 'error':
              throw StateError('upstream failed');
            default:
              return (status: HttpStatus.created, type: 'application/json', body: Uint8List.fromList(utf8.encode('{"ok":true}')));
          }
        },
        now: () => fixedNow,
      );
      final target = Uri.parse('https://upstream.test/batch');
      final body = Uint8List.fromList(utf8.encode('{}'));

      for (final entry in [
        ('null', HttpStatus.badGateway),
        ('ok', HttpStatus.created),
        ('timeout', HttpStatus.gatewayTimeout),
        ('error', HttpStatus.badGateway),
      ]) {
        mode = entry.$1;
        final res = _FakeResponse(closeError: closeFailure);
        final req = _FakeRequest(method: 'POST', uri: Uri.parse('http://relay.test/usage'), response: res);
        await expectLater(passOn.pass(req, target, body, place: 'p1'), throwsA(closeFailure));
        expect(res.closeCalls, 1, reason: 'mode=${entry.$1}');
        expect(res.statuses, [entry.$2], reason: 'mode=${entry.$1}');
      }

      // Slots were released by finally across every error path above.
      mode = 'ok';
      final okRes = _FakeResponse();
      await passOn.pass(_FakeRequest(method: 'POST', uri: Uri.parse('http://relay.test/usage'), response: okRes), target, body, place: 'p1');
      expect(okRes.closeCalls, 1);
      expect(okRes.statuses, [HttpStatus.created]);
    });

    test('PassOn: finally holds concurrency slot until null-result refuse finishes', () async {
      final closeGate = Completer<void>();
      final passOn = PassOn(
        what: 'usage',
        mostIn: 1024,
        mostOut: 1024,
        mostAtOnce: 1,
        mostAtOnceAPlace: 1,
        send: (_, _, _) async => null,
        now: () => fixedNow,
      );
      final target = Uri.parse('https://upstream.test/batch');
      final body = Uint8List.fromList(utf8.encode('{}'));

      final firstRes = _FakeResponse(closeGate: closeGate);
      final first = passOn.pass(_FakeRequest(method: 'POST', uri: Uri.parse('http://relay.test/usage'), response: firstRes), target, body, place: 'p1');
      await Future<void>.delayed(Duration.zero);
      expect(firstRes.closeCalls, 1);

      // While first refuse is still flushing, slot is still held -> 503.
      final secondRes = _FakeResponse();
      await passOn.pass(_FakeRequest(method: 'POST', uri: Uri.parse('http://relay.test/usage'), response: secondRes), target, body, place: 'p1');
      expect(secondRes.statuses, [HttpStatus.serviceUnavailable]);

      closeGate.complete();
      await first;

      // After first refuse finishes, slot is released -> 502 (not 503).
      final thirdRes = _FakeResponse();
      await passOn.pass(_FakeRequest(method: 'POST', uri: Uri.parse('http://relay.test/usage'), response: thirdRes), target, body, place: 'p1');
      expect(thirdRes.statuses, [HttpStatus.badGateway]);
    });

    test('Peek: async close errors on null, success, and timeout never double-reply and always release slots', () async {
      var mode = 'null';
      final peek = _StubPeek((url, picture) async {
        switch (mode) {
          case 'null':
            return null;
          case 'timeout':
            throw TimeoutException('fetch timed out');
          case 'error':
            throw StateError('fetch failed');
          default:
            return (status: HttpStatus.ok, type: 'text/html; charset=utf-8', body: Uint8List.fromList(utf8.encode('<html/>')));
        }
      });

      final targetUri = Uri.parse('http://relay.test/peek?u=${Uri.encodeQueryComponent('https://example.com/')}');
      for (final entry in [
        ('null', HttpStatus.badGateway),
        ('ok', HttpStatus.ok),
        ('timeout', HttpStatus.gatewayTimeout),
        ('error', HttpStatus.badGateway),
      ]) {
        mode = entry.$1;
        final res = _FakeResponse(closeError: closeFailure);
        final req = _FakeRequest(method: 'GET', uri: targetUri, response: res);
        await expectLater(peek.handle(req, ['peek']), throwsA(closeFailure));
        expect(res.closeCalls, 1, reason: 'mode=${entry.$1}');
        expect(res.statuses, [entry.$2], reason: 'mode=${entry.$1}');
      }

      // Repeat more than Peek.mostAtOnce times with failing close to prove _running never leaks.
      mode = 'null';
      for (var i = 0; i < Peek.mostAtOnce + 2; i++) {
        final res = _FakeResponse(closeError: closeFailure);
        final req = _FakeRequest(method: 'GET', uri: targetUri, headers: {'x-forwarded-for': '198.51.100.$i'}, response: res);
        await expectLater(peek.handle(req, ['peek']), throwsA(closeFailure));
        expect(res.statuses, [HttpStatus.badGateway]);
      }
    });

    test('Files DELETE /log releases appending turn in finally before slow 404 refuse finishes', () async {
      final dir = Directory.systemTemp.createTempSync('files-delete-log-regression');
      addTearDown(() => dir.deleteSync(recursive: true));
      final files = Files(dir: dir, now: () => fixedNow);
      const spaceId = '0123456789abcdef0123456789abcdef';
      final token = 'b' * 64;

      var tick = 0;
      Map<String, String> auth(String method, String path, List<int> body) {
        final t = fixedMs + (tick++);
        return {
          'authorization': 'Ghost $token',
          ...key.signWords(Files.signedWords(method, path, t, hexOf(sha256(body))), t),
        };
      }

      // Create the space owned by key.
      final putBody = Uint8List.fromList(utf8.encode(jsonEncode({'owner': key.keyHex})));
      final putRes = _FakeResponse();
      await files.handle(_FakeRequest(
        method: 'PUT',
        uri: Uri.parse('/files/$spaceId'),
        headers: auth('PUT', '/files/$spaceId', putBody),
        contentLength: putBody.length,
        body: _chunks([putBody]),
        response: putRes,
      ));
      expect(putRes.statuses, [HttpStatus.created]);

      // Start a POST /log that holds s.appending across its async disk write,
      // then queue two DELETE /log requests (first with a paused response.close),
      // then remove the space synchronously via DELETE /files/<space>.
      final opBody = Uint8List.fromList(utf8.encode('{"op":"hello"}'));
      final postRes = _FakeResponse();
      final postFuture = files.handle(_FakeRequest(
        method: 'POST',
        uri: Uri.parse('/files/$spaceId/log'),
        headers: auth('POST', '/files/$spaceId/log', opBody),
        contentLength: opBody.length,
        body: _chunks([opBody]),
        response: postRes,
      ));

      // Let POST /log finish reading its body and enter _appendLine (holding s.appending).
      await Future<void>.delayed(Duration.zero);

      final slowClose = Completer<void>();
      final delLog1Res = _FakeResponse(closeGate: slowClose);
      final delLog1 = files.handle(_FakeRequest(
        method: 'DELETE',
        uri: Uri.parse('/files/$spaceId/log'),
        headers: auth('DELETE', '/files/$spaceId/log', const []),
        response: delLog1Res,
      ));

      final delLog2Res = _FakeResponse();
      final delLog2 = files.handle(_FakeRequest(
        method: 'DELETE',
        uri: Uri.parse('/files/$spaceId/log'),
        headers: auth('DELETE', '/files/$spaceId/log', const []),
        response: delLog2Res,
      ));

      // Remove the space so s.removed becomes true before delLog1/delLog2 run.
      final delSpaceRes = _FakeResponse();
      await files.handle(_FakeRequest(
        method: 'DELETE',
        uri: Uri.parse('/files/$spaceId'),
        headers: auth('DELETE', '/files/$spaceId', const []),
        response: delSpaceRes,
      ));
      expect(delSpaceRes.statuses, [HttpStatus.ok]);

      await postFuture;

      // delLog2 must finish WITHOUT waiting for delLog1's slowClose, proving finally released turn before _refuse!
      await delLog2.timeout(const Duration(seconds: 2));
      expect(delLog2Res.closeCalls, 1);
      expect(delLog2Res.statuses, [HttpStatus.notFound]);
      expect(slowClose.isCompleted, isFalse);

      slowClose.complete();
      await delLog1;
      expect(delLog1Res.closeCalls, 1);
      expect(delLog1Res.statuses, [HttpStatus.notFound]);
    });
  });

  group('PublicStore room validation without redundant cast', () {
    test('rejects non-string and invalid rooms, accepts hex64 and wildcard where allowed', () {
      final share = PublicStore(capacity: 1 << 20);
      final room = 'a' * 64;
      final data = Uint8List.fromList([1, 2, 3, 4]);
      final hash = hexOf(sha256(data));

      expect(share.answer({'t': 'chunk-room', 'id': 1, 'room': null})?['a'], Answer.gone);
      expect(share.answer({'t': 'chunk-room', 'id': 2, 'room': 123})?['a'], Answer.gone);
      expect(share.answer({'t': 'chunk-room', 'id': 3, 'room': 'not-hex'})?['a'], Answer.gone);
      expect(share.answer({'t': 'chunk-put', 'id': 4, 'room': '*', 'hash': hash, 'bytes': base64Encode(data)})?['a'], Answer.gone);
      expect(share.answer({'t': 'chunk-room', 'id': 5, 'room': '*'})?['a'], Answer.ok);

      expect(share.answer({'t': 'chunk-put', 'id': 6, 'room': room, 'hash': hash, 'bytes': base64Encode(data)})?['a'], Answer.ok);
      final got = share.answer({'t': 'chunk-get', 'id': 7, 'room': room, 'hash': hash});
      expect(got?['a'], Answer.ok);
      expect(base64Decode(got?['bytes'] as String), data);
      expect(share.answer({'t': 'chunk-del', 'id': 8, 'room': room, 'hash': hash})?['a'], Answer.ok);
      expect(share.answer({'t': 'chunk-get', 'id': 9, 'room': room, 'hash': hash})?['a'], Answer.gone);
    });
  });
}
