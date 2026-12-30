import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'eip712.dart';
import 'keccak.dart';
import 'kept_whole.dart';
import 'tagged_names.dart';
import 'stardust_bridge.dart' show ChainLog, RpcChain;
import 'stardust_registrar.dart';

part 'premium_market.dart';
part 'premium_stardust_state.dart';

/// Deployment pins are local settings. The directory is the existing UplinkNames
/// contract. This reader never needs a wallet, an issuer key or a payer.
class PremiumDeployment {
  PremiumDeployment._(
    this.collection,
    this.directory,
    this.firstBlock,
    this.rpc,
  );

  final String collection, directory;
  final int firstBlock;
  final List<String> rpc;

  static PremiumDeployment? from(Map<String, String> env) {
    String setting(String k) => (env[k] ?? '').trim();
    final collection = setting('GHOST_COLLECTIBLE_CONTRACT').toLowerCase();
    final directory = setting('GHOST_COLLECTIBLE_DIRECTORY').toLowerCase();
    final from = int.tryParse(
      setting('GHOST_COLLECTIBLE_FROM_BLOCK'),
      radix: 10,
    );
    if (from == null || from < 1 || collection == directory) return null;
    for (final pin in [collection, directory]) {
      if (!Eip712.isAddress(pin) || pin == '0x${'0' * 40}') return null;
    }
    final urls = setting(
      'GHOST_COLLECTIBLE_RPC',
    ).split(',').map((s) => s.trim()).toList();
    final hosts = <String>{};
    for (final url in urls) {
      final uri = Uri.tryParse(url);
      if (uri == null ||
          uri.scheme != 'https' ||
          uri.userInfo.isNotEmpty ||
          uri.hasFragment ||
          uri.host.isEmpty ||
          !hosts.add(uri.host.toLowerCase()))
        return null;
    }
    if (hosts.length < 2) return null;
    return PremiumDeployment._(
      collection,
      directory,
      from,
      List.unmodifiable(urls),
    );
  }
}

typedef BatchPin = ({String helper, String codeHash});
typedef CheckoutState = ({int time, String nonce, String? holder});
typedef _Block = ({int height, String hash, int time});

/// One finalized index shared by every badges request. Queries from people
/// never trigger an RPC and never disclose who someone is looking at to a node.
class PremiumNames {
  PremiumNames(
    this.deployment, {
    Directory? dataDir,
    DateTime Function()? now,
    this.onAvailability,
    Future<Object?> Function(String, Map<String, Object?>)? post,
  }) : _now = now ?? DateTime.now,
       _rpc = RpcChain(deployment.rpc, post: post),
       _store = dataDir == null
           ? null
           : KeptWhole(File('${dataDir.path}/premium-keys.json')) {
    _restore();
    if (dataDir != null) {
      _labels = KeptWhole(File('${dataDir.path}/premium-published.json'));
      if (_labels!.file.existsSync()) {
        try {
          final rows = (KeptWhole.read(_labels!.file) as Map)
              .cast<String, Map>();
          for (final entry in rows.entries) {
            final row = entry.value;
            _public[entry.key] = (
              name: row['name'] as String,
              id: row['id'] as String,
              epoch: row['epoch'] as String,
            );
          }
        } catch (_) {
          _public.clear();
          _badLabels = true;
        }
      }
    }
  }

  final PremiumDeployment deployment;
  final DateTime Function() _now;
  final void Function(bool)? onAvailability;
  bool? _available;
  final RpcChain _rpc;
  final KeptWhole? _store;
  // Consent is separate from badges, the legacy spellings and display
  // preferences. A transfer changes the ownership epoch even on a buyback.
  KeptWhole? _labels;
  bool _badLabels = false;
  final _public = <String, ({String name, String id, String epoch})>{};
  final _epochs = <String, String>{};

  bool publish(String key, String id, String name, bool show) {
    final epoch = _epochs[key];
    if (_badLabels || epoch == null || holder(key) != id) return false;
    final previous = _public[key];
    if (show) {
      if (previous == null && _public.length >= 16384) return false;
      _public[key] = (name: name, id: id, epoch: epoch);
    } else {
      _public.remove(key);
    }
    if (_labels?.now({
          for (final e in _public.entries)
            e.key: {
              'name': e.value.name,
              'id': e.value.id,
              'epoch': e.value.epoch,
            },
        }) ??
        true)
      return true;
    if (previous == null) {
      _public.remove(key);
    } else {
      _public[key] = previous;
    }
    return false;
  }

  String? published(String key) {
    final grant = _public[key];
    if (grant == null || grant.epoch != _epochs[key] || grant.id != holder(key))
      return null;
    return grant.name;
  }

  final _bound = <String, String>{};
  final _waiting = <String>{};
  final _issued = <String>{};

  /// An ERC-721 transfer or binding permanently ends ordinary bare-name
  /// routing. This negative guard survives outages, but never grants a badge.
  bool issued(String nameKey) => _issued.contains(nameKey);

  _Block? _through;
  int? _freshAt;
  bool _busy = false, _stopped = false;
  Timer? _timer;
  static const _life = 30;
  static const monadUsdc = '0x754704bc059f8c67012fed69bc8a327a5aafb603';
  static final _hex = RegExp(r'^[0-9a-f]+$');
  static final _zero = '0' * 64;
  static String _hash(String value) =>
      Eip712.hex0x(keccak256(utf8.encode(value)));
  static String _number(int value) => '0x${value.toRadixString(16)}';
  static String _addressWord(String address) =>
      address.substring(2).padLeft(64, '0');
  static final _changed = _hash('BindingChanged(bytes32,bytes16,uint256)');
  static final _transfer = _hash('Transfer(address,address,uint256)');
  static final _moved = _hash('Moved(bytes32,bytes16,bytes16,bytes)');
  int get _seconds => _now().millisecondsSinceEpoch ~/ 1000;
  bool _recent(int stamp) => _seconds >= stamp && _seconds - stamp <= _life;

  /// Only a specific queried name hash can return a binding. No reverse listing.
  String? holder(String nameKey) {
    final at = _freshAt;
    return !_stopped && at != null && _recent(at) ? _bound[nameKey] : null;
  }

  void start() {
    Future<void> poll() async {
      await tick();
      if (!_stopped) {
        final available = _freshAt != null;
        if (_available != available) {
          _available = available;
          onAvailability?.call(available);
        }
        _timer = Timer(
          Duration(seconds: _waiting.isNotEmpty && available ? 1 : 10),
          poll,
        );
      }
    }

    if (!_stopped && _timer == null && !_busy) unawaited(poll());
  }

  void stop() {
    _stopped = true;
    _timer?.cancel();
    _freshAt = null;
  }

  /// A checkpoint holds only candidate hashes. Every restart verifies them
  /// again using lookup() before any account can get a checkmark.
  void _restore() {
    final file = _store?.file;
    if (file == null || !file.existsSync()) return;
    try {
      final saved = KeptWhole.read(file) as Map;
      if (saved['collection'] != deployment.collection ||
          saved['directory'] != deployment.directory ||
          saved['from'] != deployment.firstBlock)
        return;
      final keys = (saved['keys'] as List).cast<String>().toSet();
      final issued = (saved['issued'] as List).cast<String>().toSet();
      if (issued.any((k) => k.length != 64 || !_hex.hasMatch(k)) ||
          !issued.containsAll(keys))
        return;
      final height = saved['height'] as int;
      if (height < deployment.firstBlock) return;
      final hash = _word(saved['hash']);
      _through = (height: height, hash: hash, time: 0);
      _waiting.addAll(keys);
      _issued.addAll(issued);
    } catch (_) {
      // This is only an acceleration. Rebuild from the deployment block.
    }
  }

  Future<void> _save(_Block block) async {
    await _store?.soon(
      () => {
        'collection': deployment.collection,
        'directory': deployment.directory,
        'from': deployment.firstBlock,
        'height': block.height,
        'hash': '0x${block.hash}',
        'keys': [..._bound.keys, ..._waiting],
        'issued': _issued.toList(),
      },
    );
  }

  static void _require(bool ok) {
    if (!ok) throw const FormatException('Invalid finalized username data');
  }

  static String _data(Object? raw, int digits) {
    final text = (raw as String).toLowerCase();
    _require(
      text.length == digits + 2 &&
          text.startsWith('0x') &&
          _hex.hasMatch(text.substring(2)),
    );
    return text.substring(2);
  }

  static String _word(Object? raw) => _data(raw, 64);
  static int _int(Object? raw) {
    final s = raw as String;
    _require(
      s.startsWith('0x') && s.length <= 17 && _hex.hasMatch(s.substring(2)),
    );
    return int.parse(s.substring(2), radix: 16);
  }

  Future<List<Object?>> _all(String method, List<Object?> params) async {
    final results = await _rpc.ask(method, params);
    _require(results != null && results.length == deployment.rpc.length);
    return results!;
  }

  /// The nodes can be a few blocks apart. Ask both to identify the lower
  /// finalized height, then pin every contract read to that canonical hash.
  Future<_Block> _block(int height) async {
    final rows = await _all('eth_getBlockByNumber', [_number(height), false]);
    final answers = {
      for (final row in rows.cast<Map>())
        (
          height: _int(row['number']),
          hash: _word(row['hash']),
          time: _int(row['timestamp']),
        ),
    };
    _require(
      answers.length == 1 &&
          answers.first.height == height &&
          answers.first.hash != _zero,
    );
    return answers.first;
  }

  Future<String> _call(
    _Block at,
    String method, {
    String? to,
    String key = '',
    int? digits,
  }) async {
    final rows = await _all('eth_call', [
      {
        'to': to ?? deployment.collection,
        'data': _hash(method).substring(0, 10) + key,
      },
      {'blockHash': '0x${at.hash}', 'requireCanonical': true},
    ]);
    final words = {
      for (final row in rows)
        _data(
          row,
          digits == -1
              ? ((row as String).length == 258 ? 256 : 384)
              : digits ?? (key.isEmpty ? 64 : 512),
        ),
    };
    _require(words.length == 1);
    return words.first;
  }

  Future<_Block> _head() async {
    final chain = await _all('eth_chainId', []);
    _require(chain.every((v) => _int(v) == 143));
    final tips = await _all('eth_getBlockByNumber', ['finalized', false]);
    final height = tips.cast<Map>().map((r) => _int(r['number'])).reduce(min);
    _require(height >= deployment.firstBlock);
    final head = await _block(height);
    _require(_recent(head.time));
    for (final row in tips.cast<Map>()) {
      if (_int(row['number']) == height) {
        _require(
          _word(row['hash']) == head.hash &&
              _int(row['timestamp']) == head.time,
        );
      }
    }
    _require(await _call(head, 'active()') == '1'.padLeft(64, '0'));
    _require(
      await _call(head, 'directory()') == _addressWord(deployment.directory),
    );
    _require(
      await _call(head, 'registrar()', to: deployment.directory) ==
          _addressWord(deployment.collection),
    );
    _require(await _call(head, 'usdc()') == _addressWord(monadUsdc));
    return head;
  }

  /// Fresh independent reads for checkout. The badge cache deliberately
  /// omits unbound tokens and therefore cannot tell whether a name is free.
  /// No config from the plugin, payer or caller. Require the audited runtime
  /// and collection on both providers at the same finalized block as each name.
  Future<List<CheckoutState>?> batchState(
    BatchPin pin,
    List<String> keys,
    String issuer,
    int end,
  ) async {
    if (_stopped ||
        keys.isEmpty ||
        keys.length > 3 ||
        keys.any((k) => k.length != 64 || !_hex.hasMatch(k)))
      return null;
    final head = await _head();
    final results = await _all('eth_getCode', [
      pin.helper,
      {'blockHash': '0x${head.hash}', 'requireCanonical': true},
    ]);
    for (final raw in results) {
      if (raw is! String ||
          raw.length <= 2 ||
          raw.length > 49154 ||
          !raw.startsWith('0x') ||
          Eip712.hex0x(keccak256(Eip712.unhex(raw))) != pin.codeHash)
        return null;
    }
    if (await _call(head, 'collection()', to: pin.helper) !=
            _addressWord(deployment.collection) ||
        await _call(head, 'PRICE()', to: pin.helper) !=
            _wordOf(1000000000000000000))
      return null;
    if (!await _checkoutOpen(head, issuer, end)) return null;
    final states = <CheckoutState>[];
    for (final key in keys) {
      final state = await _checkoutAt(head, key);
      if (state == null || state.holder != null) return null;
      states.add(state);
    }
    return states;
  }

  static String _wordOf(int n) => n.toRadixString(16).padLeft(64, '0');

  Future<CheckoutState?> checkoutState(
    String key,
    String issuer,
    int end,
  ) async {
    if (_stopped || key.length != 64 || !_hex.hasMatch(key)) return null;
    final head = await _head();
    if (!await _checkoutOpen(head, issuer, end)) return null;
    return _checkoutAt(head, key);
  }

  Future<bool> _checkoutOpen(_Block head, String issuer, int end) async {
    final answers = await Future.wait([
      _call(head, 'signer()'),
      _call(head, 'priorityEndsAt()'),
      _call(head, 'priorityStartsAt()'),
      _call(head, 'MINT_PRICE()'),
    ]);
    return !_stopped &&
        _recent(head.time) &&
        answers[0] == _addressWord(issuer) &&
        answers[1] == _wordOf(end) &&
        answers[2] == _wordOf(end - 90 * 86400) &&
        answers[3] == _wordOf(1000000000000000000);
  }

  Future<CheckoutState?> _checkoutAt(_Block head, String key) async {
    final answers = await Future.wait([
      _call(head, 'protectedName(bytes32)', key: key, digits: 64),
      _call(head, 'lookup(bytes32)', key: key),
      _call(head, 'mintNonce(bytes32)', key: key, digits: 64),
      _call(
        head,
        'holderOf(bytes32)',
        key: key,
        to: deployment.directory,
        digits: -1,
      ),
    ]);
    if (_stopped ||
        !_recent(head.time) ||
        answers[0] != _zero ||
        answers[1] != _zero * 8)
      return null;
    final record = answers[3];
    String? holder;
    if (record != _wordOf(96) + _zero * 3) {
      if (record.length != 384 ||
          !record.startsWith(_wordOf(96)) ||
          record.substring(96, 128) != '0' * 32 ||
          record.substring(192, 256) != _wordOf(33) ||
          !{'02', '03'}.contains(record.substring(256, 258)) ||
          !record.endsWith('0' * 62))
        return null;
      holder = record.substring(64, 96);
      if (holder == '0' * 32 ||
          !TaggedNames.validProof(
            holder,
            base64Encode(Eip712.unhex(record.substring(256, 322))),
          ))
        return null;
    }
    return (time: head.time, nonce: '0x' + answers[2], holder: holder);
  }

  /// Check the complete ABI framing. A mint alone has no hub id. lookup()
  /// also masks retired ids and rejects conflicts with the legacy registry.
  Future<String?> _binding(_Block at, String key) async {
    final result = await _call(at, 'lookup(bytes32)', key: key);
    final words = [
      for (var i = 0; i < 512; i += 64) result.substring(i, i + 64),
    ];
    if (words.every((s) => s == _zero)) return null;
    _require(
      words[0] != _zero && words[0] != _addressWord(deployment.collection),
    );
    for (final i in [0, 4, 5]) {
      _require(words[i].startsWith('0' * 24));
    }
    _require(
      words[1].endsWith('0' * 32) &&
          words[2] != _zero &&
          words[3].compareTo(words[2]) >= 0,
    );
    _require(words[7].startsWith('0' * 48));
    _require(words[5] == _zero || words[5] == _addressWord(monadUsdc));
    if (words[6] == _zero) {
      _require(words[4] == _zero && words[5] == _zero && words[7] == _zero);
    } else {
      _require(BigInt.parse(words[7], radix: 16) > BigInt.from(at.time));
    }
    if (words[1] != _zero) _epochs[key] = words[2];
    return words[1] == _zero ? null : words[1].substring(0, 32);
  }

  /// Events only identify which keys need a fresh lookup. Transfers clear
  /// bindings even when the old wallet buys back its own alias. A directory
  /// move retires the old hub id for every alias bound to it.
  Future<Set<String>> _changes(int from, int to) async {
    final rows = await _all('eth_getLogs', [
      {
        'fromBlock': _number(from),
        'toBlock': _number(to),
        'address': [deployment.collection, deployment.directory],
        'topics': [
          [_changed, _transfer, _moved],
        ],
      },
    ]);
    final keys = <String>{}, retired = <String>{};
    Set<String>? previous;
    for (final rowsAtNode in rows.cast<List>()) {
      final seen = <String>{};
      for (final raw in rowsAtNode.cast<Map>()) {
        final log = ChainLog.fromJson(raw);
        _require(
          !log.removed &&
              log.block >= from &&
              log.block <= to &&
              log.index >= 0,
        );
        _require(_word(log.tx) != _zero && _word(raw['blockHash']) != _zero);
        _require(seen.add('${_word(raw['blockHash'])}|${log.whole}'));
        final topic = log.topics.first.toLowerCase();
        final fields = log.topics.map(_word).toList();
        if (topic == _moved) {
          _require(
            log.address.toLowerCase() == deployment.directory &&
                fields.length == 4,
          );
          _require(
            fields[2].endsWith('0' * 32) && fields[3].endsWith('0' * 32),
          );
          retired.add(fields[2].substring(0, 32));
        } else {
          _require(log.address.toLowerCase() == deployment.collection);
          if (topic == _transfer) {
            _require(fields.length == 4 && log.data == '0x');
            _require(
              fields[1].startsWith('0' * 24) && fields[2].startsWith('0' * 24),
            );
            keys.add(fields[3]);
          } else {
            _require(
              topic == _changed &&
                  fields.length == 3 &&
                  _word(log.data) != _zero,
            );
            _require(fields[2].endsWith('0' * 32));
            keys.add(fields[1]);
          }
        }
      }
      _require(
        previous == null ||
            seen.length == previous.length && seen.containsAll(previous),
      );
      previous = seen;
    }
    if (retired.isNotEmpty) {
      keys.addAll(_bound.keys.where((k) => retired.contains(_bound[k])));
    }
    return keys;
  }

  Future<void> tick() async {
    if (_busy || _stopped) return;
    _busy = true;
    try {
      final head = await _head();
      final previous = _through;
      if (previous != null) {
        _require(previous.height <= head.height);
        final confirmed = previous.height == head.height
            ? head
            : await _block(previous.height);
        _require(confirmed.hash == previous.hash);
      }
      var next = previous == null ? deployment.firstBlock : previous.height + 1;
      var changed = false;
      // Stay within the relay's 100-block log window. Checkpoint catch-up
      // work without advertising a partial or stale result.
      while (next <= head.height && !_stopped) {
        final end = min(next + 99, head.height);
        final changes = await _changes(next, end);
        changed |= changes.isNotEmpty;
        _issued.addAll(changes);
        for (final key in changes) {
          _bound.remove(key);
          _epochs.remove(key);
          _waiting.add(key);
        }
        next = end + 1;
        if (end < head.height && !_recent(head.time)) {
          _freshAt = null;
          _through = await _block(end);
          await _save(_through!);
          return;
        }
      }
      if (_stopped) return;
      final work = _waiting.take(24).toList();
      final verified = <String, String>{};
      for (var i = 0; i < work.length; i += 4) {
        final batch = work.skip(i).take(4).toList();
        final ids = await Future.wait(batch.map((key) => _binding(head, key)));
        for (var n = 0; n < ids.length; n++) {
          if (ids[n] case final id?) verified[batch[n]] = id;
        }
      }
      _require(await _block(head.height) == head);
      if (_stopped) return;
      _bound.addAll(verified);
      _waiting.removeAll(work);
      _through = head;
      _freshAt = _recent(head.time) ? head.time : null;
      if (previous == null ||
          changed ||
          work.length != verified.length ||
          previous.height ~/ 1000 != head.height ~/ 1000) {
        await _save(head);
      }
    } catch (_) {
      _freshAt = null;
    } finally {
      _busy = false;
    }
  }
}
