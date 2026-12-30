part of 'premium_checkout.dart';

/// Only hashes and listing authorizations are retained. Never record a raw
/// funding transaction, user approval, link proof or plaintext reserved name.
class _SponsorBook {
  _SponsorBook(this.pin, Directory? folder)
    : _store = folder == null ? null : KeptWhole(File('${folder.path}/username-sponsor-143.json')) {
    final file = _store?.file;
    if (file == null || !file.existsSync()) return;
    final old = KeptWhole.read(file) as Map;
    if (old['v'] != 1 || old['router'] != pin.address || old['code'] != pin.codeHash) {
      throw const FormatException('Unexpected username sponsor ledger');
    }
    for (final bucket in _tables.entries) {
      for (final item in (old[bucket.key] as Map).entries) {
        bucket.value[item.key as String] = (item.value as Map).cast<String, dynamic>();
      }
    }
  }
  final KeptWhole? _store;
  final StardustRegistrar pin;
  final quotes = <String, Map<String, dynamic>>{};
  final offers = <String, Map<String, dynamic>>{};
  final sent = <String, Map<String, dynamic>>{};
  Map<String, Map<String, Map<String, dynamic>>> get _tables => {'quotes': quotes, 'offers': offers, 'sent': sent};
  final random = Random.secure();
  bool _failed = false;
  bool save() {
    if (_failed) return false;
    final ok = _store?.now({'v': 1, 'router': pin.address, 'code': pin.codeHash, ..._tables}) ?? true;
    if (!ok) _failed = true;
    return ok;
  }

  void expire(int now) {
    quotes.removeWhere((k, v) => (v['deadline'] as int) < now - 86400);
    sent.removeWhere((k, v) => (v['time'] as int) < now - 7 * 86400);
    offers.removeWhere((k, v) => (v['deadline'] as int) < now);
  }

  String? quote(int now, String id, String wallet, int deadline, String digest) {
    expire(now);
    final previous = quotes.entries.where((e) => e.value['id'] == id && e.value['digest'] == digest).firstOrNull;
    if (previous != null) return previous.key;
    if (_failed ||
        quotes.length >= 4096 ||
        quotes.values.where((v) => v['id'] == id && v['deadline'] > now).length >= 8)
      return null;
    final ask = Eip712.hex0x(List.generate(16, (_) => random.nextInt(256))).substring(2);
    quotes[ask] = {'id': id, 'wallet': wallet, 'deadline': deadline, 'digest': digest};
    return save() ? ask : null;
  }

  Map<String, Object?>? status(String id, String ask, int now) {
    final row = quotes[ask];
    if (row == null || row['id'] != id || _failed) return null;
    final tx = sent[row['digest']]?['tx'];
    return {
      'ok': true,
      'ask': ask,
      'state': tx != null
          ? 'sent'
          : row['deadline'] <= now
          ? 'failed'
          : 'asked',
      if (tx != null) 'tx': tx,
    };
  }

  // Enforced inside the shared sponsor's nonce queue as well as before signing.
  // Rolling 24-hour windows, per account OR wallet and across all clients.
  bool permits(int now, String id, String wallet, String digest, bool grant) {
    if (_failed || sent.containsKey(digest)) return false;
    final recent = sent.values.where((r) => r['time'] > now - 86400 && r['grant'] == grant);
    if (recent.length >= (grant ? 150 : 300)) return false;
    return recent.where((r) => r['wallet'] == wallet || r['id'] == id).length < (grant ? 3 : 12);
  }
}

extension _Sponsor on PremiumCheckout {
  static const _decline = {'ok': false, 'err': 'stale'};
  static final _sig = RegExp(r'^0x[0-9a-f]{128}1[bc]$');
  static bool _signed(String buyer, List<int> digest, Object? signature) =>
      signature is String &&
      _sig.hasMatch(signature) &&
      Secp256k1.signerOfDigest(digest, Eip712.unhex(signature)) == buyer;
  int get _seconds => _now().millisecondsSinceEpoch ~/ 1000;

  Future<Map<String, Object?>> _broadcast(
    String id,
    String wallet,
    String digest,
    bool Function() valid, {
    required BigInt credit,
    required List<int> call,
    required int gas,
    String? ask,
  }) async {
    final book = _sponsor!, ledger = directory.chainLedger!;
    final grant = credit > BigInt.zero;
    Map<String, Object?> success(String tx) => {'ok': true, if (ask != null) 'ask': ask, 'tx': tx, 'state': 'sent'};
    final already = book.sent[digest];
    if (already != null) return already['id'] == id && already['wallet'] == wallet ? success(already['tx']) : _decline;
    final tx = await ledger.sponsorName(
      id: id,
      buyer: wallet,
      helper: book.pin.address,
      credit: credit,
      call: call,
      gas: gas,
      current: () => valid() && book.permits(_seconds, id, wallet, digest, grant),
      retain: (hash) {
        book.sent[digest] = {'time': _seconds, 'id': id, 'wallet': wallet, 'tx': hash, 'grant': grant};
        return book.save();
      },
    );
    return tx == null ? {'ok': false, 'err': 'try_again'} : success(tx);
  }

  Future<Map<String, Object?>> _fundApproval(
    String id,
    String wallet,
    Map data,
    bool Function() valid, {
    required BigInt amount,
    required bool nft,
    String? ask,
  }) async {
    final pin = _sponsor!.pin;
    final nonce = data['nonce'], gas = data['gas'], tipText = data['tip'], maxText = data['maxFee'];
    if (nonce is! int ||
        nonce < 0 ||
        nonce > 9007199254740991 ||
        gas is! int ||
        gas < 45000 ||
        gas > 90000 ||
        tipText is! String ||
        maxText is! String ||
        !RegExp(r'^\d{1,12}$').hasMatch(tipText) ||
        !RegExp(r'^\d{1,12}$').hasMatch(maxText))
      return _decline;
    final tip = BigInt.parse(tipText), fee = BigInt.parse(maxText);
    if (fee <= BigInt.zero || tip > fee || tip > BigInt.from(5000000000) || fee > BigInt.from(200000000000))
      return _decline;
    final approval = Eip1559Tx(
      chainId: 143,
      nonce: nonce,
      gas: gas,
      maxPriorityFee: tip,
      maxFee: fee,
      to: nft ? StardustRegistrar.collection : StardustRegistrar.token,
      data: [
        ...Abi.selector('approve(address,uint256)'),
        ...Eip712.addressWord(pin.address),
        ...Eip712.uintWord(amount),
      ],
    );
    if (!_signed(wallet, approval.signingHash(), data['signature'])) return _decline;
    final key = 'approval/$wallet/$nonce';
    final previous = _sponsor!.sent[key];
    if (previous != null)
      return previous['id'] == id
          ? {'ok': true, if (ask != null) 'ask': ask, 'tx': previous['tx'], 'state': 'sent'}
          : _decline;
    final missing = await registry.approvalShortfall(wallet, nonce, fee * BigInt.from(gas), fee);
    if (missing == null || !valid()) return _decline;
    if (missing == BigInt.zero) return {'ok': true, if (ask != null) 'ask': ask};
    return _broadcast(id, wallet, key, valid, credit: missing, call: const [], gas: 21000, ask: ask);
  }

  Future<Map<String, Object?>> _submit(
    String id,
    String wallet,
    String digest,
    List<int> call,
    bool Function() valid, {
    String? ask,
  }) async {
    final ledger = directory.chainLedger!;
    final gas = await registry.sponsorGas(_sponsor!.pin, ledger.payer.address, call);
    if (gas == null || !valid()) return _decline;
    return _broadcast(id, wallet, digest, valid, credit: BigInt.zero, call: call, gas: gas, ask: ask);
  }
}
