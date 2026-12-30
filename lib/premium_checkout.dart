import 'dart:io';
import 'dart:math';

import 'eip712.dart';
import 'eth_tx.dart';
import 'handles.dart';
import 'keccak.dart';
import 'kept_whole.dart';
import 'premium_names.dart';
import 'secp256k1.dart';
import 'stardust_registrar.dart';
import 'stardust_v2.dart';
import 'username_holds.dart';

part 'premium_sponsor.dart';
part 'premium_stardust.dart';
part 'premium_stardust_market.dart';

/// The issuer may authorize a primary purchase for an authenticated,
/// locked hold. It has no general signing API and never pays network gas.
class PremiumCheckout {
  PremiumCheckout(
    this.directory,
    this.registry,
    List<int> key, {
    DateTime Function()? now,
    this.batch,
  }) : _key = List.unmodifiable(key),
       _now = now ?? DateTime.now,
       address = Secp256k1.addressOfScalar(key);

  _SponsorBook? _sponsor;
  void installSponsor(StardustRegistrar pin) {
    if (_sponsor != null ||
        [batch?.helper, address, registry.deployment.directory, directory.chainLedger?.payer.address,
          StardustRegistrar.treasury].contains(pin.address) ||
        registry.deployment.collection != StardustRegistrar.collection) {
      throw StateError('Inconsistent sponsored registration deployment');
    }
    _sponsor = _SponsorBook(pin, directory.dataDir);
  }

  final BatchPin? batch;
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
    Map<String, String> env, {
    DateTime Function()? now,
  }) {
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
      final helper = env['GHOST_COLLECTIBLE_BATCH']?.toLowerCase();
      final hash = env['GHOST_COLLECTIBLE_BATCH_CODEHASH']?.toLowerCase();
      BatchPin? batch;
      // A partial companion rollout must not stop the unrelated directory
      // or single-name checkout. Leave only batch issuance unavailable.
      if (helper != null &&
          UsernameHolds.validBuyer(helper) &&
          ![
            registry.deployment.collection,
            registry.deployment.directory,
            pin,
            PremiumNames.monadUsdc,
          ].contains(helper) &&
          hash != null &&
          RegExp(r'^0x[0-9a-f]{64}$').hasMatch(hash) &&
          hash != '0x${'0' * 64}') {
        batch = (helper: helper, codeHash: hash);
      }
      final it = PremiumCheckout(
        directory,
        registry,
        bytes,
        batch: batch,
        now: now,
      );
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
        buyer == batch?.helper ||
        buyer == _sponsor?.pin.address ||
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
    if (!_begin(id, now)) return _no;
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
      final digest = _voucher(holder, key, id, buyer, state.nonce, deadline);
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
      return {
        'ok': true,
        'name': name,
        'buyer': buyer,
        'deadline': deadline,
        'mode': mode,
        'nonce': state.nonce,
        'signature': _sign(digest),
      };
    } catch (_) {
      return _no;
    } finally {
      _pending.remove(id);
    }
  }

  bool _begin(String id, int now) {
    if (_pending.length >= 8 || _pending.contains(id)) return false;
    _recent.removeWhere((_, at) => now >= at + 5000);
    if (_recent.containsKey(id) || _recent.length >= 64) return false;
    _recent[id] = now;
    _pending.add(id);

    return true;
  }

  List<int> _voucher(
    bool holder,
    String key,
    String id,
    String buyer,
    String nonce,
    int deadline,
  ) {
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
      ...Eip712.bytes32Word(Eip712.unhex(nonce)),
      ...Eip712.uintWord(BigInt.from(deadline)),
    ];
    return Eip712.digest(
      Eip712.domainSeparator(
        name: 'Uplink Collectibles',
        version: '1',
        chainId: 143,
        verifyingContract: registry.deployment.collection,
      ),
      keccak256(fields),
    );
  }

  String _sign(List<int> digest) {
    final signature = Secp256k1.signDigest(_key, digest);
    if (Secp256k1.signerOfDigest(digest, signature) != address)
      throw StateError('Issuer mismatch');
    return Eip712.hex0x(signature);
  }

  /// Bind each underlying voucher to one payer and one recipient. Only the
  /// operator-pinned helper can redeem it, after verifying the second signature.
  Future<Map<String, Object?>> issueBatch(
    String id,
    String place,
    Map data,
    bool Function() current,
  ) async {
    final pin = batch, start = directory.config.registrationStart;
    final payer = data['payer'], input = data['items'];
    if (pin == null ||
        start == null ||
        data['expectedHelper'] != pin.helper ||
        !current() ||
        !_id.hasMatch(id) ||
        id == '0' * 32 ||
        payer is! String ||
        input is! List ||
        input.isEmpty ||
        input.length > UsernameHolds.batchLimit)
      return _no;
    bool allowed(String a) =>
        UsernameHolds.validBuyer(a) &&
        ![
          address,
          pin.helper,
          _sponsor?.pin.address,
          registry.deployment.collection,
          registry.deployment.directory,
          PremiumNames.monadUsdc,
        ].contains(a);
    if (!allowed(payer)) return _no;
    final names = <String>[], recipients = <String>[];
    for (final row in input) {
      if (row is! Map || row.length != 2) return _no;
      final name = row['name'], recipient = row['recipient'];
      if (name is! String || recipient is! String || !allowed(recipient))
        return _no;
      names.add(name);
      recipients.add(recipient);
    }
    final now = _now().millisecondsSinceEpoch;
    final end = start ~/ 1000 + const Duration(days: 90).inSeconds;
    final secondary = now ~/ 1000 < end;
    if (!directory.batchEligible(id, names, secondary: secondary) ||
        !_begin(id, now))
      return _no;
    try {
      final states = await registry.batchState(
        pin,
        names.map(Handles.nameKey).toList(),
        address,
        end,
      );
      if (states == null || states.length != names.length || !current())
        return _no;
      final seals = <String, BatchSeal>{};
      for (var i = 0; i < names.length; i++) {
        final state = states[i];
        if (state.holder != null || !secondary && state.time < end) return _no;
        final deadline =
            directory.batchSeal(id, names[i])?.deadline ??
            (state.time < now ~/ 1000 ? state.time : now ~/ 1000) + 600;
        if (deadline <= _now().millisecondsSinceEpoch ~/ 1000 + 5 ||
            deadline <= state.time ||
            deadline > state.time + 600)
          return _no;
        seals[names[i]] = (
          payer: payer,
          recipient: recipients[i],
          nonce: state.nonce,
          deadline: deadline,
        );
      }
      if (!current() ||
          !directory.sealBatch(
            id,
            place,
            pin.helper,
            seals,
            secondary: secondary,
          ))
        return _no;
      final domain = Eip712.domainSeparator(
        name: 'Uplink Batch Registrar',
        version: '1',
        chainId: 143,
        verifyingContract: pin.helper,
      );
      final items = <Map<String, Object>>[];
      for (final name in names) {
        final row = seals[name]!;
        final digest = _voucher(
          secondary,
          Handles.nameKey(name),
          id,
          pin.helper,
          row.nonce,
          row.deadline,
        );
        final delivery = Eip712.digest(
          domain,
          keccak256([
            ...Eip712.typeHash(
              'Delivery(bytes32 checkout,address payer,address recipient)',
            ),
            ...Eip712.bytes32Word(digest),
            ...Eip712.addressWord(payer),
            ...Eip712.addressWord(row.recipient),
          ]),
        );
        items.add({
          'name': name,
          'recipient': row.recipient,
          'mode': secondary ? 'holderMint' : 'mint',
          'nonce': row.nonce,
          'deadline': row.deadline,
          'signature': _sign(digest),
          'delivery': _sign(delivery),
        });
      }
      return {'ok': true, 'helper': pin.helper, 'payer': payer, 'items': items};
    } catch (_) {
      return _no;
    } finally {
      _pending.remove(id);
    }
  }
}
