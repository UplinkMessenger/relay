part of 'premium_names.dart';

/// A single finalized block agreed by the same independent nodes that serve
/// directory checkout. No cached profile total or unconfirmed reward is used.
typedef SaleState = ({String owner, String approved, BigInt epoch, BigInt revision, BigInt nonce});
typedef SponsoredState = ({
  CheckoutState? checkout,
  SaleState? sale,
  int time,
  int nonce,
  BigInt balance,
  BigInt allowance,
});

extension SponsoredRegistry on PremiumNames {
  Future<SponsoredState?> sponsoredState(
    StardustRegistrar pin,
    String payer,
    String buyer,
    String key,
    String issuer,
    int end, {
    bool market = false,
    bool cancelling = false,
  }) async {
    if (_stopped || key.length != 64 || !PremiumNames._hex.hasMatch(key)) return null;
    final head = await _head();
    final ref = {'blockHash': '0x${head.hash}', 'requireCanonical': true};
    final bytecode = await _all('eth_getCode', [pin.address, ref]);
    if (!bytecode.every(pin.matchesCode) || !await _checkoutOpen(head, issuer, end)) return null;
    final check = market ? null : await _checkoutAt(head, key);
    if (!market && check == null) return null;
    SaleState? sale;
    if (market) {
      final lookup = await _call(head, 'lookup(bytes32)', key: key);
      final owner = lookup.substring(0, 64);
      if (owner == PremiumNames._zero || !owner.startsWith('0' * 24)) return null;
      final approved = await _call(head, 'getApproved(uint256)', key: key, digits: 64);
      final nonce = await _call(head, 'listingNonces(bytes32)', key: key, to: pin.address, digits: 64);
      if (!approved.startsWith('0' * 24)) return null;
      sale = (
        owner: '0x' + owner.substring(24),
        approved: '0x' + approved.substring(24),
        epoch: BigInt.parse(lookup.substring(128, 192), radix: 16),
        revision: BigInt.parse(lookup.substring(192, 256), radix: 16),
        nonce: BigInt.parse(nonce, radix: 16),
      );
    }
    final buyerWord = PremiumNames._addressWord(buyer);
    Future<String> onRouter(String method) => _call(head, method, to: pin.address);
    Future<String> onToken(String method, {String key = ''}) =>
        _call(head, method, to: StardustRegistrar.token, key: key, digits: 64);
    final values = await Future.wait([
      onRouter('collection()'),
      onRouter('token()'),
      onRouter('payer()'),
      onRouter('PRICE()'),
      onRouter('COST()'),
      onRouter('linkGasCredit()'),
      onRouter('paused()'),
      onRouter('remainingToday()'),
      onRouter('treasury()'),
      onRouter('SALE_FEE_BPS()'),
      onToken('paused()'),
      onToken('balanceOf(address)', key: buyerWord),
      _call(head, 'nonces(address)', key: buyerWord, to: pin.address, digits: 64),
      onToken('allowance(address,address)', key: buyerWord + PremiumNames._addressWord(pin.address)),
    ]);
    final expected = [
      deployment.collection,
      StardustRegistrar.token,
      payer,
      StardustRegistrar.unit,
      StardustRegistrar.amount,
      pin.linkGasCredit,
      cancelling ? null : 0,
      null,
      StardustRegistrar.treasury,
      300,
      cancelling ? null : 0,
    ];
    BigInt word(int index) => BigInt.parse(values[index], radix: 16);
    for (var i = 0; i < expected.length; i++) {
      final want = expected[i];
      if (want != null && word(i) != BigInt.parse(want.toString())) return null;
    }
    final nonce = word(12);
    if (BigInt.parse(await onRouter('MIN_SALE_PRICE()'), radix: 16) != StardustRegistrar.amount) return null;
    if (nonce.bitLength > 53) return null;
    final state = (
      checkout: check,
      sale: sale,
      time: head.time,
      nonce: nonce.toInt(),
      balance: word(11),
      allowance: word(13),
    );
    if (cancelling) return state;
    if (word(7) == BigInt.zero) return null;
    final reserve = await _all('eth_getBalance', [pin.address, ref]);
    if (reserve.any(
      (n) => BigInt.parse(n as String) < (market ? BigInt.zero : StardustRegistrar.unit) + pin.linkGasCredit,
    ))
      return null;
    // Leave enough MON for the owner's separately approved account link.
    final prices = await _all('eth_gasPrice', []);
    for (final value in prices) {
      final price = BigInt.parse(value as String);
      final padded = (price * BigInt.from(11) + BigInt.from(9)) ~/ BigInt.from(10);
      if (price <= BigInt.zero ||
          padded > BigInt.from(250000000000) ||
          padded * BigInt.from(StardustRegistrar.bindGas) > pin.linkGasCredit)
        return null;
    }
    if (_stopped || !_recent(head.time)) return null;
    return state;
  }

  /// Balance, account type and pending nonce on both independent RPCs.
  /// Never fund a contract callback, a replacement transaction or overpay
  /// because one endpoint is behind the other.
  Future<BigInt?> approvalShortfall(String wallet, int nonce, BigInt cost, BigInt fee) async {
    final results = await Future.wait([
      _all('eth_getCode', [wallet, 'latest']),
      _all('eth_getTransactionCount', [wallet, 'pending']),
      _all('eth_getBalance', [wallet, 'latest']),
      _all('eth_gasPrice', []),
    ]);
    if (results[0].any((v) => v != '0x') || results[1].any((v) => PremiumNames._int(v) != nonce)) return null;
    final balances = results[2].map((n) => BigInt.parse(n as String)).toSet();
    if (balances.length != 1) return null;
    for (final v in results[3]) {
      final market = BigInt.parse(v as String);
      if (market <= BigInt.zero || fee < market || fee * BigInt.from(100) > market * BigInt.from(125)) return null;
    }
    final missing = cost - balances.single;
    return missing.isNegative ? BigInt.zero : missing;
  }

  /// Only simulate the exact signed order. Decline reverting or expensive
  /// calls before consuming sponsor gas, including an invalid upgrade proof.
  Future<int?> sponsorGas(StardustRegistrar pin, String payer, List<int> data) async {
    if (_stopped) return null;
    final tx = {'from': payer, 'to': pin.address, 'data': Eip712.hex0x(data), 'value': '0x0'};
    final estimates = await _all('eth_estimateGas', [tx]);
    final limit = (estimates.map(PremiumNames._int).reduce(max) * 115 + 99) ~/ 100;
    if (limit < 21000 || limit > StardustRegistrar.maxGas) return null;
    final answers = await _all('eth_call', [
      {...tx, 'gas': PremiumNames._number(limit)},
      'latest',
    ]);
    return !_stopped && answers.every((v) => v == '0x') ? limit : null;
  }
}
