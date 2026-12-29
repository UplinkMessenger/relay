import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'eip712.dart';
import 'keccak.dart';
import 'secp256k1.dart';

/// Wallet login authorizes one hold operation. Never accept text to sign or a
/// domain, chain, wallet identity, deadline or price supplied at redemption.
class UsernamePortal {
  UsernamePortal(this.now);
  final DateTime Function() now;
  final _random = Random.secure();
  final _issued = <String, CheckoutProof>{};
  static const network = 10143;
  static const origin = 'https://uplinkmessenger.com';

  CheckoutProof? issue(String name, String wallet, String action) {
    if (!Eip712.isAddress(wallet) ||
        !const {'reserve', 'cancel'}.contains(action))
      return null;
    final time = now().millisecondsSinceEpoch ~/ 1000;
    _issued.removeWhere((_, p) => time >= p.deadline);
    if (_issued.length >= 2048) return null;
    final nonce = Eip712.hex0x(List.generate(32, (_) => _random.nextInt(256)));
    return _issued[nonce] = CheckoutProof(
      name,
      wallet.toLowerCase(),
      action,
      nonce,
      time + 90,
    );
  }

  CheckoutProof? verify(String nonce, String signature) {
    if (!RegExp(r'^0x[0-9a-fA-F]{130}$').hasMatch(signature)) return null;
    final proof = _issued.remove(nonce);
    if (proof == null || now().millisecondsSinceEpoch ~/ 1000 >= proof.deadline)
      return null;
    if (Secp256k1.signerOfDigest(proof.digest, Eip712.unhex(signature)) !=
        proof.wallet)
      return null;
    return proof;
  }

  static Future<Map?> read(HttpRequest request) async {
    if (request.headers.contentType?.mimeType != 'application/json' ||
        request.contentLength > 2048)
      return null;
    final bytes = <int>[];
    await for (final chunk in request) {
      if (chunk.length + bytes.length > 2048) return null;
      bytes.addAll(chunk);
    }
    final data = jsonDecode(utf8.decode(bytes));
    return data is Map ? data : null;
  }
}

class CheckoutProof {
  const CheckoutProof(
    this.name,
    this.wallet,
    this.action,
    this.nonce,
    this.deadline,
  );
  final String name, wallet, action, nonce;
  final int deadline;

  List<int> get digest => Eip712.digest(
    keccak256([
      ...Eip712.typeHash(
        'EIP712Domain(string name,string version,uint256 chainId)',
      ),
      ...Eip712.stringWord('Uplink username checkout'),
      ...Eip712.stringWord('1'),
      ...Eip712.uintWord(BigInt.from(UsernamePortal.network)),
    ]),
    keccak256([
      ...Eip712.typeHash(
        'Reservation(string site,string action,string username,address wallet,bytes32 nonce,uint64 deadline)',
      ),
      ...Eip712.stringWord(UsernamePortal.origin),
      ...Eip712.stringWord(action),
      ...Eip712.stringWord('@$name'),
      ...Eip712.addressWord(wallet),
      ...Eip712.unhex(nonce),
      ...Eip712.uintWord(BigInt.from(deadline)),
    ]),
  );
}
