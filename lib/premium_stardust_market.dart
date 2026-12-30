part of 'premium_checkout.dart';

/// Listings are indexed by the existing name key. Only an explicitly public
/// offer includes the spelling. A private offer is visible to the seller and
/// to an account that has proved the specified wallet.
extension _StardustMarket on PremiumCheckout {
  Future<Map<String, Object?>> _market(
    String id,
    String key,
    String wallet,
    int end,
    Map data,
    bool Function() linked,
  ) async {
    const no = _Sponsor._decline;
    final action = data['action'], book = _sponsor!, pin = book.pin;
    final view = await registry.sponsoredState(
      pin,
      directory.chainLedger!.payer.address,
      wallet,
      key,
      address,
      end,
      market: true,
      cancelling: action == 'cancel' || action == 'offer',
    );
    if (view == null || view.sale == null || !linked()) return no;
    final sale = view.sale!;
    final owner = sale.owner == wallet;
    final approved = sale.approved == pin.address;
    final until = data['deadline'], signature = data['signature'];
    final now = _seconds;
    book.expire(now);
    var kept = book.offers[key];
    if (kept != null &&
        (kept['seller'] != sale.owner ||
            kept['epoch'] != sale.epoch.toString() ||
            kept['nonce'] != sale.nonce.toString() ||
            kept['revision'] != sale.revision.toString())) {
      book.offers.remove(key);
      if (!book.save()) return no;
      kept = null;
    }
    if (action == 'fundSell') {
      if (!owner || approved || sale.approved != StardustRegistrar.zero || kept != null) return no;
      return _fundApproval(id, wallet, data, linked, nft: true, amount: BigInt.parse(key, radix: 16));
    }
    if (action == 'list') {
      final target = data['target'], text = data['price'];
      if (!owner ||
          !approved ||
          until is! int ||
          until <= now + 5 ||
          until > now + 30 * 86400 + 60 ||
          target is! String ||
          target != StardustRegistrar.zero && !UsernameHolds.validBuyer(target) ||
          [
            sale.owner,
            pin.address,
            address,
            StardustRegistrar.collection,
            StardustRegistrar.token,
            StardustRegistrar.treasury,
            directory.chainLedger!.payer.address,
          ].contains(target) ||
          text is! String ||
          !RegExp(r'^[1-9][0-9]{0,77}$').hasMatch(text))
        return no;
      final price = BigInt.parse(text);
      if (price < StardustRegistrar.amount || price > BigInt.from(10).pow(27)) return no;
      final offer = StardustOffer(pin, key, sale.owner, target, price, sale.epoch, sale.revision, sale.nonce, until);
      if (!_Sponsor._signed(wallet, offer.digest, signature)) return no;
      final digest = Eip712.hex0x(offer.digest);
      if (kept != null && kept['listing'] != digest || book.offers.length >= 4096) return no;
      book.offers[key] = {
        if (target == StardustRegistrar.zero) 'name': data['name'],
        'seller': wallet,
        'target': target,
        'price': text,
        'epoch': sale.epoch.toString(),
        'revision': sale.revision.toString(),
        'nonce': sale.nonce.toString(),
        'deadline': until,
        'signature': signature,
        'listing': digest,
      };
      if (!book.save()) return no;
      return {'ok': true, 'listing': digest};
    }
    if (action == 'offer') {
      final visible =
          kept != null && (owner || approved && (kept['target'] == wallet || kept['target'] == StardustRegistrar.zero));
      return {'ok': true, 'offer': visible ? kept : null};
    }
    if (kept == null || data['listing'] != kept['listing']) return no;
    final order = StardustOffer(
      pin,
      key,
      sale.owner,
      kept['target'],
      BigInt.parse(kept['price']),
      sale.epoch,
      sale.revision,
      sale.nonce,
      kept['deadline'],
    );
    if (Eip712.hex0x(order.digest) != kept['listing'] || !_Sponsor._signed(sale.owner, order.digest, kept['signature']))
      return no;
    bool valid() => linked() && identical(book.offers[key], kept) && _seconds < order.deadline;
    if (action == 'fundBuy') {
      if (owner ||
          !approved ||
          view.allowance != BigInt.zero ||
          view.balance < order.price ||
          (order.target != wallet && order.target != StardustRegistrar.zero))
        return no;
      return _fundApproval(id, wallet, data, valid, amount: order.price, nft: false);
    }
    if (until is! int || until > view.time + 600 || until <= now + 5) return no;
    bool live() => valid() && _seconds + 5 < until;
    if (action == 'cancel') {
      final digest = order.cancelDigest(until);
      if (!owner || !_Sponsor._signed(wallet, digest, signature)) return no;
      return _submit(id, wallet, Eip712.hex0x(digest), order.cancelData(until, signature), live);
    }
    if (action != 'buy' ||
        owner ||
        !approved ||
        until > order.deadline ||
        view.balance < order.price ||
        view.allowance != order.price ||
        (order.target != wallet && order.target != StardustRegistrar.zero))
      return no;
    final digest = order.buyDigest(wallet, view.nonce, until);
    if (!_Sponsor._signed(wallet, digest, signature)) return no;
    return _submit(
      id,
      wallet,
      Eip712.hex0x(digest),
      order.buyData(wallet, view.nonce, until, kept['signature'], signature),
      live,
    );
  }
}
