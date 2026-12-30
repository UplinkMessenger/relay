part of 'premium_names.dart';

typedef _Row = Map<String, Object?>;

/// Public finalized token activity. No private usernames, handles, transaction
/// inputs, buyer restrictions or account-wallet mappings enter this index.
/// Directory reads are entirely local and never cause a node request.
class PremiumMarket {
  PremiumMarket(
    this._reader, {
    Directory? dataDir,
    this.onReady,
    this.window = 100,
  }) : _store = dataDir == null
           ? null
           : KeptWhole(File('${dataDir.path}/premium-market.json')) {
    _restore();
  }

  // Stay inside the 100-block limit of the production directory peers.
  static PremiumMarket? mainnet(
    PremiumDeployment deployment,
    Directory data, {
    void Function(bool)? onReady,
  }) {
    if (deployment.collection != '0x914c2cc6966be297b95217a4eac0799e6896afbf' ||
        deployment.directory != '0xc7d1a734ebe3dfffa1327dcfaa1df4558a13d8ea' ||
        deployment.firstBlock != 135101268)
      return null;
    return PremiumMarket(
      PremiumNames(deployment),
      dataDir: data,
      onReady: onReady,
    );
  }

  final void Function(bool)? onReady;
  final int window;
  final PremiumNames _reader;
  final KeptWhole? _store;
  PremiumDeployment get _net => _reader.deployment;
  final _events = <_Row>[];
  final _book = <String, _Row>{};
  final _verified = <String>{};
  static const _capacity = 4096;
  _Block? _through, _ready;
  int? get height => _through?.height;
  bool get ready => _ready != null && !_closed && _reader._recent(_ready!.time);
  bool _busy = false, _closed = false;
  Timer? _timer;
  static final _mint = PremiumNames._hash(
    'Minted(bytes32,address,address,uint256)',
  );
  static final _list = PremiumNames._hash(
    'Listed(bytes32,address,address,address,uint256,uint64,uint256)',
  );
  static final _cancel = PremiumNames._hash('Cancelled(bytes32,uint256)');
  static final _sold = PremiumNames._hash(
    'Sold(bytes32,address,address,address,uint256,uint256)',
  );
  static final _move = PremiumNames._transfer;
  static final _tags = [_mint, _list, _cancel, _sold, _move];
  static final _zero = PremiumNames._zero;
  static final _usdc = PremiumNames._addressWord(PremiumNames.monadUsdc);
  static final _word = PremiumNames._word;
  static final _require = PremiumNames._require;
  static String _num(String word) => BigInt.parse(word, radix: 16).toString();

  void start() {
    bool? seen;
    Future<void> run() async {
      await tick();
      if (_closed) return;
      if (seen != ready) {
        seen = ready;
        onReady?.call(ready);
      }
      _timer = Timer(Duration(seconds: ready ? 12 : 3), run);
    }

    unawaited(run());
  }

  void stop() {
    _closed = true;
    _timer?.cancel();
    _ready = null;
  }

  // Checkpoint only public rows already accepted by both providers. The
  // anchor and active offers are checked against the chain again at restart.
  void _restore() {
    final f = _store?.file;
    if (f == null || !f.existsSync()) return;
    try {
      final state = KeptWhole.read(f) as Map;
      if (state['v'] != 1 ||
          state['collection'] != _net.collection ||
          state['from'] != _net.firstBlock)
        return;
      final n = state['height'] as int;
      _require(n >= _net.firstBlock);
      final hash = _word(state['hash']);
      for (final raw in (state['events'] as List).cast<Map>()) {
        final row = raw.cast<String, Object?>();
        _require(
          row['name'] == null &&
              (row['key'] as String).length == 64 &&
              row['transactionHash'] is String,
        );
        _events.add(row);
      }
      for (final raw in (state['book'] as List).cast<Map>()) {
        final row = raw.cast<String, Object?>();
        _require(
          row['name'] == null &&
              (row['key'] as String).length == 64 &&
              row['kind'] == 'listed',
        );
        _book[row['key'] as String] = row;
      }
      _require(_events.length <= _capacity && _book.length <= 16384);
      _through = (height: n, hash: hash, time: 0);
    } catch (_) {
      _events.clear();
      _book.clear();
      _through = null;
    }
  }

  Future<void> _save(_Block h) async {
    final snapshot = {
      'v': 1,
      'collection': _net.collection,
      'from': _net.firstBlock,
      'height': h.height,
      'hash': '0x${h.hash}',
      'events': _events.toList(),
      'book': _book.values.toList(),
    };
    await _store?.soon(() => snapshot);
  }

  Future<List<ChainLog>> _logs(int first, int last) async {
    final params = [
      {
        'address': _net.collection,
        'fromBlock': PremiumNames._number(first),
        'toBlock': PremiumNames._number(last),
        // Filter after comparing the complete page. Large disjunctions
        // time out on some archive nodes even for completely empty ranges.
      },
    ];
    final result = await Future.wait([
      for (final rpc in _net.rpc)
        _reader._rpc.askOne(rpc, 'eth_getLogs', params),
    ]);
    if (result.contains(null))
      throw const HttpException('Market archive not available');
    Map<String, ChainLog>? prior;
    for (final page in result.cast<List>()) {
      final seen = <String, ChainLog>{};
      final positions = <(int, int)>{};
      for (final row in page.cast<Map>()) {
        final x = ChainLog.fromJson(row);
        _require(
          row['removed'] == false &&
              x.address.toLowerCase() == _net.collection &&
              x.block >= first &&
              x.block <= last &&
              x.index >= 0 &&
              x.index <= 0xffffffff &&
              positions.add((x.block, x.index)) &&
              _word(x.tx) != _zero &&
              _word(row['blockHash']) != _zero &&
              _word(x.topics.first) != _zero,
        );
        seen['${_word(row['blockHash'])}|${x.whole}'] = x;
      }
      _require(
        prior == null ||
            prior.length == seen.length && prior.keys.every(seen.containsKey),
      );
      prior = seen;
    }
    return prior!.values
        .where((row) => _tags.contains(row.topics.first.toLowerCase()))
        .toList()
      ..sort(
        (a, b) => a.block == b.block
            ? a.index.compareTo(b.index)
            : a.block.compareTo(b.block),
      );
  }

  // Fold a complete block range into scratch state before committing it.
  void _apply(List<ChainLog> logs) {
    final active = {..._book}, recent = <_Row>[], dirty = <String>{};
    final transferred = <String, _Row>{};
    String? tx;
    for (final log in logs) {
      if (tx != log.tx) {
        transferred.clear();
        tx = log.tx;
      }
      final topic = log.topics.first.toLowerCase();
      final t = log.topics.map(_word).toList();
      final key = topic == _move ? t[3] : t[1];
      dirty.add(key);
      if (topic == _move) {
        _require(
          t.length == 4 &&
              log.data == '0x' &&
              t[1].startsWith('0' * 24) &&
              t[2].startsWith('0' * 24),
        );
        final old = active.remove(key);
        if (old != null) transferred[key] = old;
        continue;
      }
      final count = topic == _list
          ? 4
          : topic == _sold
          ? 3
          : topic == _mint
          ? 2
          : 1;
      final raw = PremiumNames._data(log.data, 64 * count);
      final d = [
        for (var i = 0; i < raw.length; i += 64) raw.substring(i, i + 64),
      ];
      final event = <String, Object?>{
        'key': key,
        'blockNumber': log.block.toString(),
        'logIndex': log.index,
        'transactionHash': log.tx.toLowerCase(),
      };
      if (topic == _mint) {
        _require(
          t.length == 3 &&
              d.first == _zero &&
              _num(d[1]) == '1000000000000000000',
        );
        event['kind'] = 'minted';
      } else if (topic == _cancel) {
        _require(t.length == 2 && d[0] != _zero);
        if (active.remove(key) == null) continue;
        event.addAll({'kind': 'cancelled', 'revision': _num(d[0])});
      } else {
        _require(
          t.length == 4 &&
              (d.first == _zero || d.first == _usdc) &&
              d[1] != _zero &&
              d.last != _zero,
        );
        event.addAll({
          'units': _num(d[1]),
          'currency': d[0] == _zero ? 'MON' : 'USDC',
          'revision': _num(d.last),
        });
        if (topic == _list) {
          active.remove(key);
          if (t[3] != _zero)
            continue; // Never advertise a wallet-restricted offer.
          final deadline = int.parse(d[2], radix: 16);
          _require(deadline > 0 && deadline <= 8640000000000);
          event['kind'] = 'listed';
          active[key] = {...event, 'expires': deadline};
        } else {
          final sold = transferred.remove(key);
          if (sold == null) continue; // Private sale.
          _require(
            ['currency', 'units', 'revision'].every((k) => sold[k] == event[k]),
          );
          event['kind'] = 'sold';
        }
      }
      recent.add(event);
    }
    _require(active.length <= 16384);
    _verified.removeAll(dirty);
    _book
      ..clear()
      ..addAll(active);
    _events.addAll(recent);
    if (_events.length > _capacity)
      _events.removeRange(0, _events.length - _capacity);
  }

  Future<void> _verifyOffer(_Block head, String key) async {
    final row = _book[key]!;
    final raw = await _reader._call(head, 'lookup(bytes32)', key: key);
    final d = [
      for (var i = 0; i < raw.length; i += 64) raw.substring(i, i + 64),
    ];
    _require(
      d[0] != _zero &&
          d[4] == _zero &&
          _num(d[3]) == row['revision'] &&
          d[5] == (row['currency'] == 'MON' ? _zero : _usdc) &&
          _num(d[6]) == row['units'] &&
          _num(d[7]) == row['expires'].toString(),
    );
    _verified.add(key);
  }

  Future<void> tick({bool reportFailure = false}) async {
    if (_busy || _closed) return;
    _busy = true;
    try {
      final head = await _reader._head();
      final previous = _through;
      if (previous != null) {
        _require(
          previous.height <= head.height &&
              (await _reader._block(previous.height)).hash == previous.hash,
        );
      }
      var first = previous == null ? _net.firstBlock : previous.height + 1;
      var changed = false;
      final logs = <ChainLog>[];
      // Refresh finality and persist the partial replay regularly. Never
      // serve a partial replay, even on a slow or rate-limited connection.
      var last = first - 1;
      // Fetch two independent providers per range and checkpoint only the
      // contiguous verified prefix. A timeout cannot create a missing page.
      for (var i = 0; i < 24 && first <= head.height && !_closed; i += 3) {
        Future<List<ChainLog>?> read(int start) async {
          try {
            return await _logs(start, min(head.height, start + window - 1));
          } on HttpException {
            return null;
          }
        }

        final pages = await Future.wait([
          for (var j = 0; j < 3 && first + j * window <= head.height; j++)
            read(first + j * window),
        ]);
        for (final page in pages) {
          if (page == null) break;
          logs.addAll(page);
          last = min(head.height, first + window - 1);
          first = last + 1;
        }
        if (pages.contains(null) || !_reader._recent(head.time)) break;
      }
      if (last < _net.firstBlock ||
          previous != null &&
              head.height > previous.height &&
              last == previous.height) {
        throw const HttpException('Archive query failed');
      }
      if (_closed) return;
      final at = await _reader._block(last);
      _require(last != head.height || at == head);
      if (logs.isNotEmpty) {
        _apply(logs);
        changed = true;
      }
      _through = at;
      _ready = null;
      _book.removeWhere((_, row) => (row['expires'] as int) <= at.time);
      _verified.retainAll(_book.keys.toSet());
      if (previous == null ||
          changed ||
          at.height < head.height ||
          previous.height ~/ 1000 != at.height ~/ 1000)
        await _save(at);
      if (last != head.height || !_reader._recent(at.time)) return;
      for (final k
          in _book.keys.where((k) => !_verified.contains(k)).take(16)) {
        await _verifyOffer(head, k);
      }
      if (_verified.length == _book.length &&
          _reader._recent(head.time) &&
          !_closed)
        _ready = head;
    } catch (_) {
      _ready = null;
      if (reportFailure) rethrow;
    } finally {
      _busy = false;
    }
  }

  /// The cursor is a position in this view, never a provider page token.
  Map<String, Object?>? page(
    Map request,
    String? Function(String key) publicName,
  ) {
    final head = _ready;
    final kind = request['kind'],
        count = request['limit'] ?? 20,
        cursor = request['cursor'];
    if (!ready ||
        head == null ||
        !['events', 'listings'].contains(kind) ||
        count is! int ||
        count < 1 ||
        count > 50 ||
        cursor != null && (cursor is! String || cursor.length > 150))
      return null;
    final rows = kind == 'events'
        ? _events.reversed
        : _book.values.toList().reversed.where(
            (r) => (r['expires'] as int) > _reader._seconds,
          );
    String pos(_Row r) =>
        '${kind}_${r['blockNumber']}_${r['logIndex']}_${r['transactionHash']}';
    bool past = cursor == null;
    final items = <_Row>[];
    String? next, last;
    for (final row in rows) {
      if (!past) {
        past = pos(row) == cursor;
        continue;
      }
      if (items.length == count) {
        next = last;
        break;
      }
      last = pos(row);
      final key = row['key'] as String;
      items.add({
        'key': key,
        'name': ?publicName(key),
        for (final k
            in kind == 'events'
                ? [
                    'kind',
                    'transactionHash',
                    'blockNumber',
                    'logIndex',
                    'revision',
                    'currency',
                    'units',
                  ]
                : ['revision', 'currency', 'units', 'expires'])
          if (row.containsKey(k)) k: row[k],
      });
    }
    if (!past) return null;
    return {
      'dir': 'premiumMarket',
      'kind': kind,
      'ok': true,
      'chain': 143,
      'collection': _net.collection,
      'finalizedBlock': head.height.toString(),
      'blockHash': '0x${head.hash}',
      'items': items,
      'nextCursor': ?next,
    };
  }
}
