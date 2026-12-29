import 'dart:io';

import 'eip712.dart';
import 'handles.dart';
import 'keccak.dart';
import 'premium_names.dart';
import 'secp256k1.dart';

/// The issuer may authorize a single primary purchase for an authenticated,
/// locked hold. It has no general signing API and never pays network gas.
class PremiumCheckout {
  PremiumCheckout(
    this.directory,
    this.registry,
    List<int> key, {
    DateTime Function()? now,
  }) : _key = List.unmodifiable(key),
       _now = now ?? DateTime.now,
       address = Secp256k1.addressOfScalar(key);

  final Handles directory;
  final PremiumNames registry;
  final List<int> _key;
  final String address;
  final DateTime Function() _now;
  final _pending = <String>{};
  final _recent = <String, int>{};
  static final _id = RegExp(r'^[0-9a-f]{32}$');
  static final _price = BigInt.from(10).pow(18);
  static const _no = {'ok': false};

  /// systemd injects just this service's credential into a protected runtime
  /// directory. No raw secret or arbitrary file name in the environment.
  static PremiumCheckout? from(
    Handles directory,
    PremiumNames registry,
    Map<String, String> env,
  ) {
    final pin = env['GHOST_COLLECTIBLE_ISSUER']?.toLowerCase();
    final folder = env['CREDENTIALS_DIRECTORY'];
    if (pin == null ||
        folder == null ||
        !folder.startsWith('/') ||
        !Eip712.isAddress(pin))
      return null;
    final file = File('$folder/username-issuer-143');
    if (FileSystemEntity.typeSync(file.path, followLinks: false) !=
            FileSystemEntityType.file ||
        file.lengthSync() != 32)
      return null;
    final bytes = file.readAsBytesSync();
    try {
      final it = PremiumCheckout(directory, registry, bytes);
      return it.address == pin ? it : null;
    } finally {
      bytes.fillRange(0, bytes.length, 0);
    }
  }

  Future<Map<String, Object?>> issue(String id, Map data) async {
    final name = data['name'], buyer = data['buyer'], expires = data['expires'];
    final start = directory.config.registrationStart;
    if (start == null ||
        name is! String ||
        buyer is! String ||
        expires is! int ||
        !_id.hasMatch(id) ||
        id == '0' * 32 ||
        buyer == address ||
        buyer == registry.deployment.collection ||
        buyer == registry.deployment.directory)
      return _no;
    final end = start ~/ 1000 + const Duration(days: 90).inSeconds;
    final now = _now().millisecondsSinceEpoch;
    var deadline = expires ~/ 1000;
    if (expires > now + 600000 ||
        deadline <= now ~/ 1000 + 5 ||
        _pending.length >= 8)
      return _no;
    final hold = directory.registrationHold(
      id: id,
      name: name,
      expires: expires,
      buyer: buyer,
      priorityEndsAt: end,
    );
    if (hold == null || _pending.contains(id)) return _no;
    _recent.removeWhere((_, at) => now >= at + 5000);
    if (_recent.containsKey(id) || _recent.length >= 64) return _no;
    _recent[id] = now;
    _pending.add(id);
    try {
      final key = Handles.nameKey(name);
      final state = await registry.checkoutState(key, address, end);
      if (state == null ||
          deadline <= state.time ||
          state.holder != null && (state.holder != id || !hold.legacy) ||
          !hold.legacy && !hold.secondary && state.time < end)
        return _no;
      if (deadline > state.time + 600) deadline = state.time + 600;
      final mode = state.holder != null
          ? 'upgrade'
          : hold.legacy || hold.secondary
          ? 'holderMint'
          : 'mint';
      final holder = mode == 'holderMint';
      final fields = <int>[
        ...Eip712.typeHash(
          holder
              ? 'HolderMint(bytes32 nameKey,bytes16 holder,address buyer,address currency,uint256 price,uint256 nonce,uint64 deadline)'
              : 'Mint(bytes32 nameKey,address buyer,address currency,uint256 price,uint256 nonce,uint64 deadline)',
        ),
        ...Eip712.bytes32Word(Eip712.unhex(key)),
        if (holder) ...Eip712.unhex(id.padRight(64, '0')),
        ...Eip712.addressWord(buyer),
        ...Eip712.uintWord(BigInt.zero),
        ...Eip712.uintWord(_price),
        ...Eip712.bytes32Word(Eip712.unhex(state.nonce)),
        ...Eip712.uintWord(BigInt.from(deadline)),
      ];
      final digest = Eip712.digest(
        Eip712.domainSeparator(
          name: 'Uplink Collectibles',
          version: '1',
          chainId: 143,
          verifyingContract: registry.deployment.collection,
        ),
        keccak256(fields),
      );
      // No await between final authorization, durable seal and signature.
      if (_now().millisecondsSinceEpoch ~/ 1000 >= deadline ||
          directory.registrationHold(
                id: id,
                name: name,
                expires: expires,
                buyer: buyer,
                priorityEndsAt: end,
                seal: true,
              ) !=
              hold)
        return _no;
      final signature = Secp256k1.signDigest(_key, digest);
      if (Secp256k1.signerOfDigest(digest, signature) != address) return _no;
      return {
        'ok': true,
        'name': name,
        'buyer': buyer,
        'deadline': deadline,
        'mode': mode,
        'nonce': state.nonce,
        'signature': Eip712.hex0x(signature),
      };
    } catch (_) {
      return _no;
    } finally {
      _pending.remove(id);
    }
  }
}
