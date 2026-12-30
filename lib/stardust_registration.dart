part of 'stardust_v2.dart';

/// Preserve the original token spender and nonce queue. A sponsored approval
/// is a small, one-time top-up of the linked EOA. A purchase is a zero-value
/// transaction to the pinned registrar. No client-supplied data is relayed.
extension NameSponsorship on StardustV2 {
  bool canSponsor(String id, String buyer) =>
      _loaded &&
      !_broken &&
      _stopped == null &&
      freezeBlock == null &&
      config.chainId == 143 &&
      walletOf(id)?.toLowerCase() == buyer &&
      _spendingOf(buyer) == 0 &&
      payer is PayerKey;

  Future<String?> sponsorName({
    required String id,
    required String buyer,
    required String helper,
    required BigInt credit,
    required List<int> call,
    required int gas,
    required bool Function() current,
    required bool Function(String hash) retain,
  }) {
    final signer = payer;
    final grant = credit > BigInt.zero;
    if (signer is! PayerKey ||
        credit < BigInt.zero ||
        (grant
            ? call.isNotEmpty || credit > BigInt.from(20000000000000000) || gas != 21000
            : gas < 21000 ||
                  gas > 1300000 ||
                  call.length < 4 ||
                  !const {'0x30f74437', '0x1dfe3551', '0x16e03dfa'}.contains(Eip712.hex0x(call.sublist(0, 4))))) {
      return Future.value(null);
    }
    bool valid() => canSponsor(id, buyer) && current();
    final result = signer._line.then<String?>((_) async {
      if (!valid()) return null;
      final signed = await signer._sign(grant ? buyer : helper, call, gas, value: credit);
      if (signed == null || !valid() || !retain(signed.hash)) return null;
      // After a transport timeout this hash is still the only possible
      // transaction. A retry only checks its receipt, never pays twice.
      await signer._broadcast(signed.raw, signed.nonce);
      return signed.hash;
    });
    signer._line = result.then((_) {}, onError: (_) {});
    return result;
  }
}
