part of 'premium_checkout.dart';

/// Only an authenticated connection to the account directory may request
/// issuance. Recheck the hold and wallet after each round of RPC reads.
extension SponsoredCheckout on PremiumCheckout {
  Future<Map<String, Object?>> sponsored(String id, Map data, bool Function() current) async {
    const off = {'ok': false, 'err': 'off'}, stale = {'ok': false, 'err': 'stale'};
    final ledger = directory.chainLedger, start = directory.config.registrationStart;
    final book = _sponsor, action = data['action'], ask = data['ask'];
    if (ledger == null ||
        book == null ||
        book._failed ||
        action != 'status' && data['expectedHelper'] != book.pin.address ||
        start == null ||
        !current() ||
        ledger.config.token != StardustRegistrar.token ||
        !PremiumCheckout._id.hasMatch(id) ||
        id == '0' * 32)
      return off;
    final pin = book.pin;
    if (action == 'status' || action == 'submit' || action == 'fundApproval') {
      if (ask is! String || !PremiumCheckout._id.hasMatch(ask)) return stale;
      final previous = book.status(id, ask, _seconds);
      if (previous == null) return stale;
      if (action == 'status' || previous['state'] != 'asked') return previous;
    }
    if (action == 'marketStatus') {
      final digest = data['digest'];
      if (digest is! String || !RegExp(r'^0x[0-9a-f]{64}$').hasMatch(digest)) return stale;
      book.expire(_seconds);
      final row = book.sent[digest];
      if (row != null && (row['id'] != id || row['grant'] != false)) return stale;
      return {'ok': true, 'tx': row?['tx']};
    }
    if (action == 'names') {
      book.expire(_seconds);
      return {
        'ok': true,
        'names': [
          for (final offer
              in book.offers.values
                  .toList()
                  .reversed
                  .where((o) => o['target'] == StardustRegistrar.zero && o['name'] != null)
                  .take(128))
            offer['name'],
        ],
      };
    }
    final name = data['name'], buyer = data['buyer'], expires = data['expires'];
    if (name is! String ||
        name.length > 20 ||
        !Handles.goodName(name) ||
        Handles.tidyName(name) != name ||
        buyer is! String ||
        !UsernameHolds.validBuyer(buyer) ||
        [
          pin.address,
          address,
          batch?.helper,
          registry.deployment.collection,
          registry.deployment.directory,
          ledger.config.token,
          ledger.payer.address,
          StardustRegistrar.treasury,
        ].contains(buyer))
      return off;
    bool linked() => current() && ledger.canSponsor(id, buyer);
    if (!linked()) return {'ok': false, 'err': 'no_wallet'};
    final now = _now().millisecondsSinceEpoch;
    final end = start ~/ 1000 + const Duration(days: 90).inSeconds;
    if (_pending.length >= 8 || !_pending.add(id)) return {'ok': false, 'err': 'try_again'};
    try {
      final key = Handles.nameKey(name);
      if (const {'offer', 'fundBuy', 'fundSell', 'list', 'buy', 'cancel'}.contains(action)) {
        return await _market(id, key, buyer, end, data, linked);
      }
      if (!const {'available', 'quote', 'fundApproval', 'submit'}.contains(action) ||
          expires is! int ||
          expires > now + 600000 ||
          expires <= now + 5000)
        return stale;
      ({bool legacy, bool secondary, int expires})? readHold({bool seal = false}) => directory.registrationHold(
        id: id,
        name: name,
        expires: expires,
        buyer: buyer,
        priorityEndsAt: end,
        seal: seal,
      );
      final hold = readHold();
      if (hold == null) return stale;
      final view = await registry.sponsoredState(pin, ledger.payer.address, buyer, key, address, end);
      if (view == null || !linked()) return off;
      final state = view.checkout!;
      if (state.holder != null && (state.holder != id || !hold.legacy) ||
          !hold.legacy && !hold.secondary && state.time < end)
        return stale;
      if (view.balance < StardustRegistrar.amount) return {'ok': false, 'err': 'not_enough'};
      final terms = <String, Object?>{
        'ok': true,
        'name': name,
        'buyer': buyer,
        'helper': pin.address,
        'linkGasCredit': pin.linkGasCredit.toString(),
        'amount': StardustRegistrar.amount.toString(),
      };
      final deadline = action == 'submit' || action == 'fundApproval'
          ? book.quotes[ask]!['deadline'] as int
          : min(expires ~/ 1000, state.time + 600);
      if (deadline > expires ~/ 1000 || deadline > state.time + 600 || deadline <= state.time) return stale;
      bool valid() => linked() && _now().millisecondsSinceEpoch + 5000 < deadline * 1000 && readHold() == hold;
      if (!valid()) return stale;
      if (action == 'available') return terms;
      final mode = state.holder != null
          ? 'upgrade'
          : hold.legacy || hold.secondary
          ? 'holderMint'
          : 'mint';
      final checkout = _voucher(mode == 'holderMint', key, id, pin.address, state.nonce, deadline);
      final digest = pin.registrationDigest(checkout, mode, buyer, view.nonce);
      final purchase = pin.purchase(digest, buyer, view.nonce, deadline);
      final hash = Eip712.hex0x(purchase);
      if (action == 'quote') {
        if (readHold(seal: true) != hold) return stale;
        final keyAsk = book.quote(_seconds, id, buyer, deadline, hash);
        if (keyAsk == null) return {'ok': false, 'err': 'rate_limited'};
        return {
          ...terms,
          'mode': mode,
          'nonce': state.nonce,
          'deadline': deadline,
          'signature': _sign(checkout),
          'delivery': _sign(digest),
          'spendNonce': view.nonce.toString(),
          'purchase': hash,
          'ask': keyAsk,
        };
      }
      if (book.quotes[ask]?['digest'] != hash) return stale;
      if (action == 'fundApproval') {
        if (view.allowance != BigInt.zero) return stale;
        return await _fundApproval(
          id,
          buyer,
          data,
          valid,
          amount: StardustRegistrar.amount,
          nft: false,
          ask: ask as String,
        );
      }
      final signature = data['signature'], proof = data['proof'];
      if (view.allowance != StardustRegistrar.amount ||
          !_Sponsor._signed(buyer, purchase, signature) ||
          proof is! String ||
          (mode == 'upgrade' ? proof.length != 322 || !RegExp(r'^0x[0-9a-f]{320}$').hasMatch(proof) : proof != '0x'))
        return stale;
      final call = StardustRegistrar.encode(
        key: key,
        id: id,
        mode: mode,
        buyer: buyer,
        deadline: deadline,
        nonce: view.nonce,
        voucher: _sign(checkout),
        delivery: _sign(digest),
        signature: signature as String,
        proof: proof,
      );
      return await _submit(id, buyer, hash, call, valid, ask: ask as String);
    } finally {
      _pending.remove(id);
    }
  }
}
