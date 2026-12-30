import 'eip712.dart';
import 'keccak.dart';

/// Trusted deployment inputs only. Merely installing the new relay must not
/// enable sponsorship. The token spender and existing payment paths are unchanged.
class StardustRegistrar {
  const StardustRegistrar({required this.address, required this.codeHash, required this.linkGasCredit});

  final String address, codeHash;
  final BigInt linkGasCredit;
  static const collection = '0x914c2cc6966be297b95217a4eac0799e6896afbf';
  static const token = '0x6dea2dbd05c2d5d535c861decc7d3c13263f93fd';
  static const cost = 5000;
  static final unit = BigInt.from(10).pow(18);
  static final amount = BigInt.from(cost) * unit;
  static const treasury = '0xbeb2836305ef8a5d8968200e344c8cc709252a45';
  static const zero = '0x0000000000000000000000000000000000000000';
  static const selector = 'register((bytes32,bytes16,uint8,address,uint64,uint256),bytes,bytes,bytes,bytes)';
  static const bindGas = 410000;
  static const maxGas = 1300000;
  static const modeIds = {'mint': 0, 'holderMint': 1, 'upgrade': 2};

  static StardustRegistrar? from(Map<String, String> env) {
    const key = 'GHOST_STARDUST_REGISTRAR';
    final address = env[key]?.toLowerCase();
    final hash = env['GHOST_STARDUST_REGISTRAR_CODEHASH']?.toLowerCase();
    final credit = env['GHOST_STARDUST_LINK_CREDIT'];
    if (address == null && hash == null && credit == null) return null;
    if (address == null ||
        !RegExp(r'^0x[0-9a-f]{40}$').hasMatch(address) ||
        [token, collection, '0x${'0' * 40}'].contains(address) ||
        hash == null ||
        !RegExp(r'^0x[0-9a-f]{64}$').hasMatch(hash) ||
        hash == '0x${'0' * 64}' ||
        credit == null ||
        !RegExp(r'^[1-9][0-9]{0,16}$').hasMatch(credit) ||
        BigInt.parse(credit) > unit ~/ BigInt.from(20)) {
      throw const FormatException('Invalid Stardust registrar deployment pins');
    }
    return StardustRegistrar(address: address, codeHash: hash, linkGasCredit: BigInt.parse(credit));
  }

  bool matchesCode(Object? raw) =>
      raw is String &&
      raw.length > 2 &&
      raw.length <= 49154 &&
      RegExp(r'^0x(?:[0-9a-fA-F]{2})+$').hasMatch(raw) &&
      Eip712.hex0x(keccak256(Eip712.unhex(raw))) == codeHash;

  List<int> registrationDigest(List<int> checkout, String mode, String buyer, int nonce) => Eip712.digest(
    Eip712.domainSeparator(name: 'Uplink Stardust Registrar', version: '1', chainId: 143, verifyingContract: address),
    keccak256([
      ...Eip712.typeHash('Registration(bytes32 checkout,uint8 mode,address buyer,uint256 nonce)'),
      ...Eip712.bytes32Word(checkout),
      ..._word(modeIds[mode]!),
      ...Eip712.addressWord(buyer),
      ..._word(nonce),
    ]),
  );

  static List<int> _word(int n) => Eip712.uintWord(BigInt.from(n));

  List<int> digest(String type, List<int> fields) => Eip712.digest(
    Eip712.domainSeparator(name: 'Uplink Stardust Registrar', version: '1', chainId: 143, verifyingContract: address),
    keccak256([...Eip712.typeHash(type), ...fields]),
  );

  List<int> purchase(List<int> registration, String buyer, int nonce, int deadline) => digest(
    'Purchase(bytes32 registration,address token,address treasury,uint256 amount,address buyer,uint256 nonce,uint64 deadline)',
    [
      ...registration,
      ...Eip712.addressWord(token),
      ...Eip712.addressWord(treasury),
      ...Eip712.uintWord(amount),
      ...Eip712.addressWord(buyer),
      ..._word(nonce),
      ..._word(deadline),
    ],
  );

  /// Encode only the fixed registrar call. No target, value, calldata or fee
  /// supplied by the device is forwarded to the payer.
  static List<int> encode({
    required String key,
    required String id,
    required String mode,
    required String buyer,
    required int deadline,
    required int nonce,
    required String voucher,
    required String delivery,
    required String signature,
    required String proof,
  }) {
    final parts = [voucher, delivery, signature, proof].map(Eip712.unhex).toList();
    if (parts.take(3).any((part) => part.length != 65) || parts.last.length != (mode == 'upgrade' ? 160 : 0))
      throw const FormatException('Registration approvals');
    final head = <int>[
      ...Eip712.bytes32Word(Eip712.unhex(key)),
      if (mode == 'holderMint') ...Eip712.unhex(id.padRight(64, '0')) else ..._word(0),
      ..._word(modeIds[mode]!),
      ...Eip712.addressWord(buyer),
      ..._word(deadline),
      ..._word(nonce),
    ];
    if (head.length != 192) throw const FormatException('Invalid order length');
    final tail = <int>[];
    for (final part in parts) {
      head.addAll(_word(320 + tail.length));
      tail
        ..addAll(_word(part.length))
        ..addAll(part)
        ..addAll(List.filled((32 - part.length % 32) % 32, 0));
    }
    return [...Eip712.typeHash(selector).take(4), ...head, ...tail];
  }
}

class StardustOffer {
  StardustOffer(
    this.pin,
    this.key,
    this.seller,
    this.target,
    this.price,
    this.epoch,
    this.revision,
    this.nonce,
    this.deadline,
  );
  final StardustRegistrar pin;
  final String key, seller, target;
  final BigInt price, epoch, revision, nonce;
  final int deadline;

  static List<int> _uint(int x) => Eip712.uintWord(BigInt.from(x));
  List<int> get _fields => [
    ...Eip712.bytes32Word(Eip712.unhex(key)),
    ...Eip712.addressWord(seller),
    ...Eip712.addressWord(target),
    ...Eip712.uintWord(price),
    ...Eip712.uintWord(epoch),
    ...Eip712.uintWord(revision),
    ...Eip712.uintWord(nonce),
    ..._uint(deadline),
  ];

  List<int> get digest => pin.digest(
    'Listing(bytes32 nameKey,address seller,address buyer,uint256 price,uint256 epoch,uint256 revision,uint256 nonce,uint64 deadline)',
    _fields,
  );
  List<int> buyDigest(String buyer, int sequence, int until) => pin.digest(
    'Buy(bytes32 listing,address buyer,uint256 nonce,uint64 deadline)',
    [...digest, ...Eip712.addressWord(buyer), ..._uint(sequence), ..._uint(until)],
  );
  List<int> _cancel(int until) => [
    ...Eip712.unhex(key),
    ...Eip712.addressWord(seller),
    ...Eip712.uintWord(epoch),
    ...Eip712.uintWord(nonce),
    ..._uint(until),
  ];
  List<int> cancelDigest(int until) =>
      pin.digest('Cancel(bytes32 nameKey,address seller,uint256 epoch,uint256 nonce,uint64 deadline)', _cancel(until));

  static List<int> _signature(String signature) {
    final bytes = Eip712.unhex(signature);
    if (bytes.length != 65) throw const FormatException('Invalid signature');
    return [..._uint(65), ...bytes, ...List.filled(31, 0)];
  }

  List<int> buyData(String buyer, int sequence, int until, String ownerApproval, String signature) => [
    ...Eip712.unhex('1dfe3551'),
    ..._fields,
    ...Eip712.addressWord(buyer),
    ..._uint(sequence),
    ..._uint(until),
    ..._uint(13 * 32),
    ..._uint(13 * 32 + 128),
    ..._signature(ownerApproval),
    ..._signature(signature),
  ];
  List<int> cancelData(int until, String signature) => [
    ...Eip712.unhex('16e03dfa'),
    ..._cancel(until),
    ..._uint(6 * 32),
    ..._signature(signature),
  ];
}
