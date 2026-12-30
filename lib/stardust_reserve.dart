part of 'stardust_v2.dart';

/// Fixed deployments for the next sale. The guard is opt-in and verifies
/// finalized code before using these pins. An env var cannot choose a payee.
class StardustReserve {
  StardustReserve._(this.read);
  final StardustPilot read;
  static const address = '0x083bb211762e7aa55f67126bda3853e16076dad2';
  static const sale = '0xe85c7ff317ef84f08645d4160209b540d5649e7f';
  static const runtime = '0x445462d56340484b30a799d42feab2b22fb80b494b99f080f7c816401185ed31';
  static const saleRuntime = '0x5227160636d016d03850b33b92a4d76ddc8a59f04b81501221d1117a08c8da56';
  static final chunk = BigInt.from(500000) * StardustV2.unit;
  static final rewards = BigInt.from(10) * chunk;
  static final daily = BigInt.from(13) * chunk;

  static StardustReserve? from(
    Map<String, String> env, {
    required RpcChain rpc,
    required bool Function(Object?) safeOwners,
    required BigInt Function() outstanding,
    Future<void> Function(Duration)? pause,
  }) {
    final raw = env['GHOST_STARDUST_RESERVE_MONTH'] ?? '';
    if (raw.isEmpty) return null;
    final period = int.tryParse(raw) ?? 0;
    // Reserve the whole pilot namespace, including unknown or obsolete settings.
    final pilotSetting = RegExp(r'^GHOST_STARDUST_PILOT_');
    if (!StardustPilot._validMonth(period) ||
        period.toString() != raw ||
        rpc.urls.map((s) => Uri.parse(s).host).toSet().length < 2 ||
        rpc.urls.any((u) => Uri.parse(u).scheme != 'https' || Uri.parse(u).userInfo.isNotEmpty) ||
        env.entries.any((e) => pilotSetting.hasMatch(e.key) && e.value.isNotEmpty)) {
      throw StateError('Invalid or overlapping inventory configuration');
    }
    // Reuse the bounded, paced multi-provider reader and obligations source.
    return StardustReserve._(StardustPilot._(sale, saleRuntime, '', period, null, rpc, safeOwners, outstanding, pause ?? Future<void>.delayed));
  }

  // Matches keccak256(abi.encode(string,uint256,address,uint256)).
  static String voucherId(int index) {
    final name = utf8.encode('Uplink.Stardust.Reserve.v1');
    return Eip712.hex0x(
      keccak256(
        [
          Eip712.uintWord(BigInt.from(128)),
          Eip712.uintWord(BigInt.from(143)),
          Eip712.addressWord(address),
          Eip712.uintWord(BigInt.from(index)),
          Eip712.uintWord(BigInt.from(name.length)),
          name,
          List<int>.filled(32 - name.length, 0),
        ].expand((part) => part).toList(),
      ),
    );
  }

  Future<_StockRound?> next(StardustV2Config config, int scanned, int now, int first) async {
    final r = read;
    const bridge = StardustPilot.replacement, token = StardustPilot.token, safe = StardustPilot.safe;
    r._watch
      ..reset()
      ..start();
    r._lastRead = -400;
    r._limit = 48000;
    try {
      r._check(await r._hex('eth_chainId', [], 'network') == '0x8f', 'network');
      final heads = await r._all('eth_getBlockByNumber', ['finalized', false], 'head');
      final height = min(scanned, heads.cast<Map>().map((h) => int.parse(h['number'] as String)).reduce(min));
      final block = StardustPilot._number(height);
      final head = await r._block(height, 'round');
      r._check(height >= config.fromBlock && (now - head.time).abs() <= 60 && StardustPilot._period(head.time) == r.month, 'stale or wrong month');
      final amount = await r._wordAt(address, 'due()', block);
      if (amount == BigInt.zero) return null;
      final count = first == 18 ? 2 : 3;
      r._check(amount == chunk * BigInt.from(count), 'wrong allocation');
      for (final (at, hash) in [(address, runtime), (sale, saleRuntime), (bridge, StardustPilot.replacementHash)]) {
        final code = await r._hex('eth_getCode', [at, block], 'runtime');
        r._check(code.length > 2 && Eip712.hex0x(keccak256(Eip712.unhex(code))) == hash, 'runtime mismatch');
      }
      r._check(r.safeOwners(await r._call(safe, 'getOwners()', block)), 'owners');
      final checks = <(String, String, BigInt)>[
        (safe, 'getThreshold()', BigInt.two),
        (address, 'issued()', chunk * BigInt.from(first)),
        (address, 'month()', BigInt.from(r.month)),
        (address, 'bridge()', BigInt.parse(bridge)),
        (address, 'sale()', BigInt.parse(sale)),
        (sale, 'dailyLimit()', chunk * BigInt.from(3)),
        (sale, 'treasury()', BigInt.parse(StardustPilot.treasury)),
        (sale, 'rate()', BigInt.from(2000)),
        (sale, 'usdc()', BigInt.parse(StardustPilot.usdc)),
        (token, 'cap()', StardustPilot._cap),
        (token, 'minter()', BigInt.parse(bridge)),
        (token, 'pendingMinter()', BigInt.zero),
        (bridge, 'signer()', BigInt.parse(Secp256k1.addressOfScalar(config.signerKey))),
        (bridge, 'pendingSigner()', BigInt.zero),
        (bridge, 'maxPerClaim()', chunk),
        (bridge, 'dailyMintCap()', daily),
        (bridge, 'hardDailyCap()', daily),
        for (final at in [bridge, token]) ...[
          (at, 'owner()', BigInt.parse(safe)),
          (at, 'pendingOwner()', BigInt.zero),
          (at, 'guardian()', BigInt.parse(StardustPilot.guardian)),
          (at, 'paused()', BigInt.zero),
        ],
      ];
      for (final (at, method, want) in checks) {
        r._check(await r._wordAt(at, method, block) == want, method);
      }
      final supply = await r._wordAt(token, 'totalSupply()', block);
      final until = (await r._wordAt(address, 'expires()', block)).toInt();
      final deadline = min(head.time + 600, until - 1);
      r._check(StardustPilot._period(deadline) == r.month, 'expiry');
      final round = _StockRound(first, count, height, deadline, supply);
      for (final id in round.ids) {
        final arg = id.substring(2);
        for (final at in [block, 'latest']) {
          r._check(await r._wordAt(bridge, 'statusOf(bytes32)', at, arg) == BigInt.zero, 'used id');
        }
      }
      r._check((await r._block(height, 'canonical')).hash == head.hash, 'reorg');
      r._check(await r._wordAt(address, 'due()', 'latest') == amount && await r._wordAt(bridge, 'mintable()', 'latest') >= rewards + amount, 'reward floor');
      return round;
    } finally {
      r._watch.stop();
    }
  }
}

class _StockRound {
  _StockRound(this.first, this.count, this.height, this.deadline, this.supply);
  final int first, count, height, deadline;
  final BigInt supply;
  String? tx;
  final claims = <String, String>{};
  late final ids = List.generate(count, (i) => StardustReserve.voucherId(first + i));
  bool get settled => claims.length == count;

  Map<String, Object?> json() => {
    'first': first,
    'count': count,
    'height': height,
    'deadline': deadline,
    'supply': supply.toString(),
    'claims': claims,
    'tx': ?tx,
  };
  factory _StockRound.read(Map row, int next) {
    final round = _StockRound(row['first'] as int, row['count'] as int, row['height'] as int, row['deadline'] as int, BigInt.parse(row['supply'] as String));
    if (round.first != next ||
        round.count != (next == 18 ? 2 : 3) ||
        round.height <= 135376999 ||
        round.deadline <= 1799260461 ||
        round.supply.isNegative ||
        round.supply > StardustPilot._cap)
      throw const FormatException('Unexpected inventory sequence');
    round.tx = row['tx'] as String?;
    if (round.tx != null && !StardustPilot._validHash(round.tx!)) throw const FormatException('Invalid round transaction');
    for (final entry in (row['claims'] as Map).entries) {
      if (!round.ids.contains(entry.key) || !RegExp(r'^0x[0-9a-f]{64}:[0-9]+:[0-9]+$').hasMatch(entry.value as String)) {
        throw const FormatException('Invalid inventory claim');
      }
      round.claims[entry.key as String] = entry.value as String;
    }
    return round;
  }
}

extension _Restocks on StardustV2 {
  void _restoreStocks(Map ledger, Iterable<_Mint> mints) {
    if (!ledger.containsKey('reserveRounds')) return;
    if (!_replacement) throw const FormatException('Wrong inventory chain');
    int first = 0;
    final rewards = {
      for (final m in mints) ...[m.key, m.id, ...m.ids],
    };
    for (final row in ledger['reserveRounds'] as List) {
      final previous = _rounds.lastOrNull;
      final round = _StockRound.read(row as Map, first);
      if (round.ids.any(rewards.contains) || previous != null && (!previous.settled || round.height <= previous.height)) {
        throw const FormatException('Overlapping inventory claims');
      }
      _rounds.add(round);
      first += round.count;
    }
  }

  Future<void> _restock(StardustReserve reserve) async {
    final now = _now().millisecondsSinceEpoch ~/ 1000;
    final last = _rounds.lastOrNull;
    if (!_replacement ||
        !_loaded ||
        _broken ||
        _file == null ||
        !_file!.existsSync() ||
        pilot != null ||
        config.maxPerClaim != 500000 ||
        now < _nextReserve ||
        StardustPilot._period(now) != reserve.read.month ||
        last != null && !last.settled)
      return;
    _nextReserve = now + 300;
    try {
      if (_pilotObligations(reserve.read, now * 1000) == null) return;
      final first = last == null ? 0 : last.first + last.count;
      final round = await reserve.next(config, _scanned, now, first);
      if (round == null) return;
      final then = _now().millisecondsSinceEpoch ~/ 1000;
      final owed = _pilotObligations(reserve.read, then * 1000);
      if (owed == null ||
          then < now ||
          then - now > 50 ||
          then + 30 >= round.deadline ||
          round.supply + owed * StardustV2.unit + StardustReserve.rewards + BigInt.from(round.count) * StardustReserve.chunk > StardustPilot._cap)
        return;
      // Persist all IDs as a single attempt before handing any signature to
      // the payer. Never retry after an uncertain or partial result.
      _rounds.add(round);
      try {
        _save();
      } catch (_) {
        _rounds.removeLast();
        rethrow;
      }
      final signatures = <int>[];
      for (final id in round.ids) {
        final v = Voucher(to: StardustReserve.address, amount: StardustReserve.chunk, id: Eip712.unhex(id), deadline: round.deadline);
        signatures.addAll(Secp256k1.signDigest(config.signerKey, StardustV2.voucherDigest(v, config.chainId, config.bridge)));
      }
      final data = Abi.tupleAndBytes('fund(uint256,uint64,bytes)', [
        Eip712.uintWord(BigInt.from(first)),
        Eip712.uintWord(BigInt.from(round.deadline)),
      ], signatures);
      final tx = await payer.send(StardustReserve.address, data, 600000);
      if (tx != null && StardustPilot._validHash(tx.toLowerCase())) {
        round.tx = tx.toLowerCase();
        _save();
      }
      stderr.writeln('Stardust inventory awaiting reconciliation at index $first.');
    } on _PilotWait catch (error) {
      stderr.writeln('Stardust reserve waiting for ${error.reason}');
    } catch (_) {
      stderr.writeln('Stardust reserve unavailable. Reconcile attempted claims before retrying.');
    }
  }

  bool _takeStock(_StockRound round, String id, ChainLog log, List<ChainLog> batch) {
    final to = StardustPilot._word(BigInt.parse(StardustReserve.address));
    final units = StardustPilot._word(StardustReserve.chunk);
    final tx = log.tx.toLowerCase();
    final receipt = '$tx:${log.block}:${log.index}';
    // Claim events are followed immediately by the token mint. A single
    // transaction has two or three identical amounts, so bind the log index.
    final matching = batch.where(
      (item) =>
          !item.removed &&
          item.block == log.block &&
          item.index == log.index + 1 &&
          item.tx.toLowerCase() == tx &&
          item.address.toLowerCase() == StardustPilot.token &&
          item.topics.length == 3 &&
          item.topics.first.toLowerCase() == StardustV2.transferTopic &&
          item.topics[1].toLowerCase() == StardustPilot._word(BigInt.zero) &&
          item.topics[2].toLowerCase() == to &&
          item.data.toLowerCase() == units,
    );
    if (log.removed ||
        !StardustPilot._validHash(tx) ||
        log.block <= round.height ||
        log.topics[2].toLowerCase() != to ||
        log.data.toLowerCase() != units ||
        matching.length != 1 ||
        round.claims[id] != null && round.claims[id] != receipt) {
      _stop(log.key, 'Unexpected Stardust inventory receipt. Reconcile the bridge and reserve.');
      return false;
    }
    round.claims[id] = receipt;
    _save();
    return true;
  }
}
