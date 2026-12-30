part of 'stardust_v2.dart';

/// A single Safe-approved allocation, gated by deployment and receipt evidence.
/// No HTTP handler, user ID, mutable destination or operator-supplied quantity.
/// Even a later approval month reuses the same globally consumed bridge ID.
class StardustPilot {
  StardustPilot._(this.sale, this.runtime, this.approval, this.month, this.retryAfter, this.rpc, this.safeOwners, this.outstanding, this._pause);

  static const address = '0x692b0ff75a7583e01c758421850aa4f7e9583d5b';
  static const codeHash = '0x0f64201c247c3baecd7329ecf6c052ade3e738fe61bfd7d0eba63515c3dc2229';
  static const safe = '0x39fe23cbfab7df7df07940749596dc210bae6d06';
  static const token = '0x6dea2dbd05c2d5d535c861decc7d3c13263f93fd';
  static const bridge = '0x211f5e951216646ff25ab48e36a873085b2863ee';
  static const usdc = '0x754704bc059f8c67012fed69bc8a327a5aafb603';
  static const treasury = '0xbeb2836305ef8a5d8968200e344c8cc709252a45';
  static const guardian = '0x52f6207ef126f73cd4cd0d490d7413a99aff68a8';
  // Replacement is usable only after the token reports it as the active minter.
  static const replacement = '0x7d7e02571e4d9e83592de7c1ed397de2dceda25e';
  static const replacementHash = '0xa422030931fd13ab37c12c3a73287437818b1ac9bf869754aa4b386fc9161db5';
  static const amount = 50000;
  static final units = BigInt.from(amount) * StardustV2.unit;
  static final rewardUnits = BigInt.from(500000) * StardustV2.unit;
  static final _cap = BigInt.from(1000000000) * StardustV2.unit;
  static final id = StardustV2._topic('Uplink.Stardust.Sale.Pilot.v1/143/50000');
  static final _event = StardustV2._topic('PilotApproved(uint256,bytes32,address,uint256)');
  static final _hash = RegExp(r'^0x[0-9a-f]{64}$');

  final String sale, runtime, approval;
  final int month;
  final int? retryAfter;
  final RpcChain rpc;
  final bool Function(Object?) safeOwners;
  final BigInt Function() outstanding;
  final Future<void> Function(Duration) _pause;

  static bool _validMonth(int month) => month >= 202612 && month <= 999912 && month % 100 >= 1 && month % 100 <= 12;
  static bool _validHash(String value) => _hash.hasMatch(value) && BigInt.parse(value) != BigInt.zero;

  static StardustPilot? from(
    Map<String, String> env, {
    required RpcChain rpc,
    required bool Function(Object?) safeOwners,
    required BigInt Function() outstanding,
    Future<void> Function(Duration)? pause,
  }) {
    String setting(String name) => (env[name] ?? '').trim().toLowerCase();
    final sale = setting('GHOST_STARDUST_PILOT_SALE');
    final runtime = setting('GHOST_STARDUST_PILOT_RUNTIME');
    final approval = setting('GHOST_STARDUST_PILOT_APPROVAL');
    final period = setting('GHOST_STARDUST_PILOT_MONTH');
    final month = int.tryParse(period) ?? 0;
    final retry = setting('GHOST_STARDUST_PILOT_RETRY_AFTER');
    if ([sale, runtime, approval, period, retry].every((v) => v.isEmpty)) return null;
    if (sale != address ||
        runtime != codeHash ||
        !_validHash(approval) ||
        !_validMonth(month) ||
        period != month.toString() ||
        retry.isNotEmpty && (int.tryParse(retry) ?? 0) <= 0 ||
        rpc.urls.map((url) => Uri.parse(url).host).toSet().length < 2 ||
        rpc.urls.any((url) => Uri.parse(url).scheme != 'https' || Uri.parse(url).userInfo.isNotEmpty)) {
      throw StateError('Incomplete or invalid Stardust pilot configuration');
    }
    return StardustPilot._(sale, runtime, approval, month, int.tryParse(retry), rpc, safeOwners, outstanding, pause ?? Future<void>.delayed);
  }

  static int _period(int seconds) {
    final time = DateTime.fromMillisecondsSinceEpoch(seconds * 1000, isUtc: true);
    return time.year * 100 + time.month;
  }

  static String _number(int n) => '0x${n.toRadixString(16)}';
  static String _word(BigInt value) => Eip712.hex0x(Eip712.uintWord(value));
  // The ledger serializes pilot checks. Read one value at a time from all
  // nodes in parallel. Never replace a reply from a node that already answered.
  final Stopwatch _watch = Stopwatch();
  int _lastRead = -400, _limit = 48000;
  String _stage = 'preflight';

  void _check(bool ok, String reason) {
    if (!ok) throw _PilotWait('$_stage ($reason)');
  }

  Future<List<Object?>> _all(String method, List<Object?> args, String phase) async {
    _stage = '$phase $method';
    _check(const {'eth_chainId', 'eth_getBlockByNumber', 'eth_getTransactionReceipt', 'eth_getCode', 'eth_call'}.contains(method), 'read only');
    final answers = List<Object?>.filled(rpc.urls.length, null);
    for (var attempt = 0; attempt < 3; attempt++) {
      final missing = [
        for (var i = 0; i < answers.length; i++)
          if (answers[i] == null) i,
      ];
      final pauseMs = attempt == 0 ? max(0, _lastRead + 400 - _watch.elapsedMilliseconds) : 1000 * attempt;
      _check(_watch.elapsedMilliseconds + pauseMs < _limit, 'read budget exhausted');
      if (pauseMs > 0) await _pause(Duration(milliseconds: pauseMs));
      _lastRead = _watch.elapsedMilliseconds;
      final remaining = _limit - _lastRead;
      _check(remaining > 0, 'read budget exhausted');
      try {
        await Future.wait(
          missing.map((i) async {
            final reply = await rpc.askOne(rpc.urls[i], method, args);
            if (reply != null) answers[i] = reply;
          }),
        ).timeout(Duration(milliseconds: min(remaining, 6000)));
      } on TimeoutException {
        throw _PilotWait('$_stage (read timeout)');
      }
      _check(_watch.elapsedMilliseconds < _limit, 'read budget exhausted');
      if (!answers.contains(null)) return answers;
      // If more than two nodes are configured, never poll through a conflict
      // between two successful reads while another provider is unavailable.
      _check(answers.where((v) => v != null).map(jsonEncode).toSet().length <= 1, 'provider disagreement');
      final providers = [
        for (var i = 0; i < answers.length; i++)
          if (answers[i] == null) i + 1,
      ];
      _check(attempt < 2, 'no answer from provider $providers after 3 reads');
    }
    throw _PilotWait('$_stage (incomplete)');
  }

  Future<String> _hex(String method, List<Object?> args, String phase) async {
    final values = await _all(method, args, phase);
    final first = values.first;
    _check(first is String && values.every((s) => s == first), 'provider disagreement or malformed value');
    return first as String;
  }

  Future<String> _call(String to, String selector, String block, [String argument = '', String? stage]) {
    final contract = to == safe
        ? 'Safe'
        : to == sale
        ? 'sale'
        : to == bridge
        ? 'bridge'
        : 'token';
    final phase = stage ?? (block == 'latest' ? 'latest' : 'finalized');
    return _hex('eth_call', [
      {'to': to, 'data': Eip712.hex0x(Abi.selector(selector)) + argument},
      block,
    ], '$phase $contract.$selector at $block');
  }

  Future<BigInt> _wordAt(String to, String selector, String block, [String argument = '', String? stage]) async {
    final hex = await _call(to, selector, block, argument, stage);
    _check(_hash.hasMatch(hex), selector);
    return BigInt.parse(hex);
  }

  Future<({String hash, int time})> _block(int height, String phase) async {
    final headers = await _all('eth_getBlockByNumber', [_number(height), false], '$phase #$height');
    final hash = (headers.first as Map)['hash'] as String;
    final time = int.parse((headers.first as Map)['timestamp'] as String);
    _check(
      _validHash(hash) && headers.every((b) => b is Map && b['hash'] == hash && b['number'] == _number(height) && b['timestamp'] == _number(time)),
      'block',
    );
    return (hash: hash, time: time);
  }

  Future<int> _approvalBlock(int height) async {
    final receipts = await _all('eth_getTransactionReceipt', [approval], 'Safe approval');
    final first = receipts.first as Map;
    final block = int.parse(first['blockNumber'] as String);
    _check(block > 0 && block <= height, 'approval not final');
    final header = await _block(block, 'approval');
    _check(_period(header.time) == month, 'approval month');
    _stage = 'Safe approval eth_getTransactionReceipt';
    final topics = [_event, _word(BigInt.from(month)), id, _word(BigInt.parse(safe))];
    for (final r in receipts.cast<Map>()) {
      _check(
        r['status'] == '0x1' && r['transactionHash'] == approval && r['blockNumber'] == _number(block) && r['blockHash'] == header.hash,
        'approval receipt',
      );
      final events = (r['logs'] as List).cast<Map>().where((log) => log['address'] == sale && (log['topics'] as List).firstOrNull == _event);
      final log = events.single;
      _check(
        log['transactionHash'] == approval &&
            log['blockHash'] == header.hash &&
            log['blockNumber'] == _number(block) &&
            (log['removed'] ?? false) == false &&
            (log['topics'] as List).length == topics.length &&
            topics.asMap().entries.every((e) => log['topics'][e.key] == e.value) &&
            log['data'] == _word(units),
        'approval event',
      );
    }
    return block;
  }

  // The Safe must have cancelled the increase before approving the pilot.
  // Check the approval block, the reconciled snapshot and the latest state.
  Future<void> _bridgeLimits(String block, String stage) async {
    final terms = {
      'dailyMintCap()': rewardUnits,
      'maxPerClaim()': units,
      'pendingMaxPerClaim()': BigInt.zero,
      'pendingDailyMintCap()': BigInt.zero,
      'pendingLimitsAt()': BigInt.zero,
    };
    for (final entry in terms.entries) {
      _check(await _wordAt(bridge, entry.key, block, '', stage) == entry.value, entry.key);
    }
  }

  /// Read only the same finalized block on both nodes. The watcher must have
  /// covered that block. Never spend predicted refill or anticipated burns.
  Future<_PilotAttempt> _proof(StardustV2Config config, int scanned, int now, _PilotAttempt? prior) async {
    _watch
      ..reset()
      ..start();
    _lastRead = -400;
    _limit = 48000;
    try {
      return await _snapshot(config, scanned, now, prior);
    } on _PilotWait {
      rethrow;
    } catch (_) {
      throw _PilotWait('$_stage (unavailable or malformed)');
    } finally {
      _watch.stop();
    }
  }

  Future<_PilotAttempt> _snapshot(StardustV2Config config, int scanned, int now, _PilotAttempt? prior) async {
    _check(await _hex('eth_chainId', [], 'network') == '0x8f', 'chain');
    final heads = await _all('eth_getBlockByNumber', ['finalized', false], 'finalized head');
    final height = min(scanned, heads.cast<Map>().map((h) => int.parse(h['number'] as String)).reduce(min));
    _check(height >= config.fromBlock, 'watcher');
    final block = _number(height);
    final head = await _block(height, 'snapshot');
    // Leave time for the existing 60 second freshness check before signing.
    _limit = min(_limit, (head.time + 57 - now) * 1000);
    _check((head.time - now).abs() <= 60 && _period(head.time) == month && _period(now) == month, 'chain time');
    _check(prior == null || head.time > prior.deadline, 'existing voucher');
    final approvedAt = await _approvalBlock(height);
    await _bridgeLimits(_number(approvedAt), 'approval limits');
    await _bridgeLimits(block, 'finalized limits');
    final code = await _hex('eth_getCode', [sale, block], 'sale runtime');
    _check(code.length > 2 && Eip712.hex0x(keccak256(Eip712.unhex(code))) == runtime, 'runtime');
    _check(safeOwners(await _call(safe, 'getOwners()', block)), 'Safe owners');

    final checks = <(String, String, BigInt)>[
      (safe, 'getThreshold()', BigInt.two),
      for (final contract in [token, bridge]) ...[
        (contract, 'owner()', BigInt.parse(safe)),
        (contract, 'guardian()', BigInt.parse(guardian)),
        (contract, 'paused()', BigInt.zero),
      ],
      (token, 'minter()', BigInt.parse(bridge)),
      (token, 'cap()', _cap),
      (bridge, 'token()', BigInt.parse(token)),
      (bridge, 'signer()', BigInt.parse(Secp256k1.addressOfScalar(config.signerKey))),
      (bridge, 'hardDailyCap()', BigInt.from(5000000) * StardustV2.unit),
      (bridge, 'mintable()', rewardUnits),
      (sale, 'token()', BigInt.parse(token)),
      (sale, 'usdc()', BigInt.parse(usdc)),
      (sale, 'treasury()', BigInt.parse(treasury)),
      (sale, 'rate()', BigInt.from(2000)),
      (sale, 'pendingRate()', BigInt.zero),
      (sale, 'dailyLimit()', BigInt.from(2000000) * StardustV2.unit),
      (sale, 'paused()', BigInt.one),
      (sale, 'activated()', BigInt.zero),
      (sale, 'pilotMonth()', BigInt.from(month)),
      (sale, 'pilotRecipient()', BigInt.parse(safe)),
      (sale, 'PILOT_ID()', BigInt.parse(id)),
      (sale, 'PILOT_AMOUNT()', units),
      (sale, 'pilotRemaining()', units),
    ];
    for (final (to, name, want) in checks) {
      _check(await _wordAt(to, name, block) == want, name);
    }
    _check(await _wordAt(token, 'balanceOf(address)', block, _word(BigInt.parse(sale)).substring(2)) == BigInt.zero, 'existing stock');
    final supply = await _wordAt(token, 'totalSupply()', block);
    _check((await _block(height, 'canonical snapshot')).hash == head.hash, 'canonical block');
    for (final at in [block, 'latest']) {
      _check(await _wordAt(bridge, 'statusOf(bytes32)', at, id.substring(2)) == BigInt.zero, 'used ID');
    }
    await _bridgeLimits('latest', 'latest limits');
    _check(await _wordAt(bridge, 'mintable()', 'latest') == rewardUnits, 'remaining bridge capacity');
    final expires = min(head.time + 600, DateTime.utc(month ~/ 100, month % 100 + 1).millisecondsSinceEpoch ~/ 1000 - 1);
    return _PilotAttempt(sale, runtime, approval, month, approvedAt, height, head.hash, head.time, supply, expires);
  }
}

class _PilotWait implements Exception {
  const _PilotWait(this.reason);
  final String reason;
}

/// This record is distinct from a user reward or migration. It is saved before
/// handoff to the payer. A lost response cannot initiate a second submission.
class _PilotAttempt {
  _PilotAttempt(this.sale, this.runtime, this.approval, this.month, this.approvedAt, this.height, this.blockHash, this.time, this.supply, this.deadline);

  final String sale, runtime, approval, blockHash;
  final int month, approvedAt, height, time, deadline;
  final BigInt supply;
  BigInt? outstanding;
  String? tx;
  int? claimedBlock, claimedIndex;

  Map<String, Object?> json() => {
    'id': StardustPilot.id,
    'to': StardustPilot.safe,
    'amount': StardustPilot.amount,
    'sale': sale,
    'runtime': runtime,
    'approval': approval,
    'month': month,
    'approvedAt': approvedAt,
    'height': height,
    'blockHash': blockHash,
    'time': time,
    'supplyBaseUnits': supply.toString(),
    'unissuedWhole': outstanding.toString(),
    'deadline': deadline,
    'tx': ?tx,
    'claimedBlock': ?claimedBlock,
    'claimedIndex': ?claimedIndex,
  };

  factory _PilotAttempt.read(Map j) {
    final a =
        _PilotAttempt(
            j['sale'] as String,
            j['runtime'] as String,
            j['approval'] as String,
            j['month'] as int,
            j['approvedAt'] as int,
            j['height'] as int,
            j['blockHash'] as String,
            j['time'] as int,
            BigInt.parse(j['supplyBaseUnits'] as String),
            j['deadline'] as int,
          )
          ..outstanding = BigInt.parse(j['unissuedWhole'] as String)
          ..tx = j['tx'] as String?
          ..claimedBlock = j['claimedBlock'] as int?
          ..claimedIndex = j['claimedIndex'] as int?;
    if (j['id'] != StardustPilot.id ||
        j['to'] != StardustPilot.safe ||
        j['amount'] != StardustPilot.amount ||
        a.sale != StardustPilot.address ||
        a.runtime != StardustPilot.codeHash ||
        !StardustPilot._validHash(a.approval) ||
        !StardustPilot._validHash(a.blockHash) ||
        a.approvedAt <= 0 ||
        a.approvedAt > a.height ||
        !StardustPilot._validMonth(a.month) ||
        a.time <= 0 ||
        a.deadline <= a.time ||
        a.deadline - a.time > 600 ||
        StardustPilot._period(a.time) != a.month ||
        StardustPilot._period(a.deadline) != a.month ||
        a.supply < BigInt.zero ||
        a.outstanding! < BigInt.zero ||
        !a.fits ||
        a.tx != null && !StardustPilot._validHash(a.tx!) ||
        (a.claimedBlock == null) != (a.claimedIndex == null) ||
        a.claimedBlock != null && (a.tx == null || a.claimedBlock! <= a.height || a.claimedIndex! < 0)) {
      throw const FormatException('Invalid Stardust pilot record');
    }
    return a;
  }

  bool get fits => supply + outstanding! * StardustV2.unit + StardustPilot.rewardUnits + StardustPilot.units <= StardustPilot._cap;
}

/// Preserve the original token-bucket ceiling and refill of 500,000 per day
/// even if the bridge has more room. Account on observation of a finalized
/// claim. Pending vouchers are reserved separately by the existing sender.
class _RewardBudget {
  _RewardBudget(this.at, this.remaining);
  final int at;
  final BigInt remaining;

  BigInt available(int now, BigInt limit) {
    final elapsed = BigInt.from(max(0, now - at));
    final refill = limit * elapsed ~/ BigInt.from(Duration.millisecondsPerDay);
    final next = remaining + refill;
    return next < limit ? next : limit;
  }

  Map<String, Object?> json() => {'at': at, 'baseUnits': remaining.toString()};

  factory _RewardBudget.read(Map j, BigInt limit) {
    final b = _RewardBudget(j['at'] as int, BigInt.parse(j['baseUnits'] as String));
    if (b.at < 0 || b.remaining < BigInt.zero || b.remaining > limit) throw const FormatException('Invalid reward budget');
    return b;
  }
}

extension _Inventory on StardustV2 {
  void _loadPilot(Map j, Iterable<_Mint> mints) {
    if (j['rewardBudget'] != null) _rewardBudget = _RewardBudget.read(j['rewardBudget'] as Map, _rewardLimit);
    if (config.chainId == 143 && mints.any((m) => m.key == StardustPilot.id || m.id == StardustPilot.id || m.ids.contains(StardustPilot.id))) {
      throw const FormatException('Reserved pilot voucher in reward ledger');
    }
    if (!j.containsKey('salePilot')) return;
    final history = j['salePilot'] as List;
    if (config.chainId != 143 || config.token != StardustPilot.token || (config.bridge != StardustPilot.bridge && !_replacement) || history.isEmpty) {
      throw const FormatException('Invalid inventory deployment');
    }
    for (final row in history) {
      final a = _PilotAttempt.read(row as Map);
      if (_replacement && a.claimedBlock == null) throw const FormatException('Unreconciled outgoing pilot');
      final prior = _pilotHistory.lastOrNull;
      if (prior != null &&
          (prior.claimedBlock != null || a.time <= prior.deadline || a.month < prior.month || a.month == prior.month && a.approval != prior.approval)) {
        throw const FormatException('Overlapping inventory attempts');
      }
      _pilotHistory.add(a);
    }
  }

  // Count unissued balances and launch slots once. Unresolved migrations
  // block the sale. User payouts always take priority over this allocation.
  BigInt? _pilotObligations(StardustPilot pilot, int now) {
    if (_planned.isNotEmpty || _stopped != null || _broken || freezeBlock != null) return null;
    var total = pilot.outstanding();
    if (total < BigInt.zero) return null;
    var launchSlots = StardustLaunch.limit;
    for (final m in _mints.values) {
      if (m.bonus != null) launchSlots--;
      if (m.state == 'claimed') continue;
      if (m.n <= 0 || m.sig != null || m.state == 'sent' || m.state == 'signed' || m.notBefore <= now && m.state != 'review') return null;
      total += BigInt.from(m.n);
    }
    if (launchSlots < 0) return null;
    return total + BigInt.from(launchSlots * StardustLaunch.amount);
  }

  Future<void> _pilotTick(StardustPilot pilot) async {
    final now = _now().millisecondsSinceEpoch ~/ 1000;
    if (!_loaded ||
        _file == null ||
        !_file!.existsSync() ||
        _scanned < config.fromBlock ||
        config.chainId != 143 ||
        config.token != StardustPilot.token ||
        config.bridge != StardustPilot.bridge ||
        config.maxPerClaim != StardustPilot.amount ||
        now < _pilotNext ||
        StardustPilot._period(now) != pilot.month)
      return;
    final prior = _pilotHistory.lastOrNull;
    // An operator must explicitly identify a previous expired attempt. The
    // very same bridge id is reused, even across UTC months and restarts.
    if (prior?.claimedBlock != null ||
        prior != null && pilot.month > prior.month && pilot.approval == prior.approval ||
        pilot.retryAfter != prior?.deadline ||
        prior != null && (now <= prior.deadline || prior.month == pilot.month && prior.approval != pilot.approval))
      return;
    _pilotNext = now + 120;
    try {
      if (_pilotObligations(pilot, now * 1000) == null) return;
      final attempt = await pilot._proof(config, _scanned, now, prior);
      final ms = _now().millisecondsSinceEpoch;
      final seconds = ms ~/ 1000;
      if ((attempt.time - seconds).abs() > 60 || seconds + 30 >= attempt.deadline || StardustPilot._period(seconds) != pilot.month) return;
      // User jobs might have arrived or matured while waiting on the RPCs.
      final liabilities = _pilotObligations(pilot, max(ms, attempt.time * 1000));
      if (liabilities == null) return;
      attempt.outstanding = liabilities;
      if (!attempt.fits) throw const _PilotWait('supply headroom');
      final voucher = Voucher(to: StardustPilot.safe, amount: StardustPilot.units, id: Eip712.unhex(StardustPilot.id), deadline: attempt.deadline);
      // Only one 50k pilot claim from the existing 500k. While it is in
      // flight the sender leaves at most 450k available to new jobs.
      _pilotHistory.add(attempt);
      try {
        _save();
      } catch (_) {
        _pilotHistory.removeLast();
        rethrow;
      }
      final signature = Secp256k1.signDigest(config.signerKey, StardustV2.voucherDigest(voucher, config.chainId, config.bridge));
      final data = Abi.tupleAndBytes(Abi.claim, [
        Eip712.addressWord(voucher.to),
        Eip712.uintWord(voucher.amount),
        voucher.id,
        Eip712.uintWord(BigInt.from(voucher.deadline)),
      ], signature);
      final tx = await payer.send(config.bridge, data, config.claimGas);
      if (tx != null && StardustPilot._validHash(tx.toLowerCase())) {
        attempt.tx = tx.toLowerCase();
        _save();
      }
      stderr.writeln('Stardust pilot pending reconciliation: id ${StardustPilot.id}, deadline ${attempt.deadline}, tx ${attempt.tx ?? "unknown"}');
    } on _PilotWait catch (e) {
      stderr.writeln('Stardust pilot waiting for ${e.reason}');
    } catch (_) {
      // Fail the inventory job closed without interrupting rewards. Never
      // print RPC bodies, private ledger data or signed voucher material.
      stderr.writeln('Stardust pilot unable to verify or submit. Reconcile the original ID before retry.');
    }
  }

  bool _takePilot(ChainLog log, List<ChainLog> batch) {
    final request = _pilotHistory.lastOrNull;
    final to = StardustPilot._word(BigInt.parse(StardustPilot.safe));
    final amount = StardustPilot._word(StardustPilot.units);
    final tx = log.tx.toLowerCase();
    final matching = batch.where(
      (other) =>
          !other.removed &&
          other.block == log.block &&
          other.tx.toLowerCase() == tx &&
          other.address.toLowerCase() == StardustPilot.token &&
          other.topics.length == 3 &&
          other.topics.first.toLowerCase() == StardustV2.transferTopic &&
          other.topics[1].toLowerCase() == StardustPilot._word(BigInt.zero) &&
          other.topics[2].toLowerCase() == to &&
          other.data.toLowerCase() == amount,
    );
    if (request == null ||
        !StardustPilot._validHash(tx) ||
        log.block <= request.height ||
        log.topics[2].toLowerCase() != to ||
        log.data.toLowerCase() != amount ||
        matching.length != 1 ||
        request.tx != null && request.tx != tx ||
        request.claimedBlock != null && (request.claimedBlock != log.block || request.claimedIndex != log.index)) {
      _stop(log.key, 'Unmatched Stardust inventory claim (tx $tx). Reconcile the Safe allocation and token transfer.');
      return false;
    }
    request
      ..tx = tx
      ..claimedBlock = log.block
      ..claimedIndex = log.index;
    _save();
    return true;
  }
}
