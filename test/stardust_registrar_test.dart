import 'dart:convert';
import 'dart:io';

import 'package:ghost_relay/eip712.dart';
import 'package:ghost_relay/handles.dart';
import 'package:ghost_relay/keccak.dart';
import 'package:ghost_relay/premium_checkout.dart';
import 'package:ghost_relay/premium_names.dart';
import 'package:ghost_relay/secp256k1.dart';
import 'package:ghost_relay/stardust_registrar.dart';
import 'package:ghost_relay/stardust_v2.dart';
import 'package:test/test.dart';

import 'stardust_v2_test.dart' show FakeChain, Kinds;

dynamic vector(String name) => jsonDecode(File('test/vectors/sponsored_${name}_v1.json').readAsStringSync());
final Map sale = vector('sale');
final pin = StardustRegistrar(
  address: sale['helper'],
  codeHash: Eip712.hex0x(keccak256([96, 0])),
  linkGasCredit: BigInt.from(50000000000000000),
);
final String seller = sale['seller'].toLowerCase(), buyer = sale['buyer'].toLowerCase();
final String key = Handles.nameKey('alice');
final BigInt price = BigInt.parse(sale['price']);
final order = StardustOffer(
  pin,
  key,
  seller,
  sale['target'],
  price,
  BigInt.two,
  BigInt.from(3),
  BigInt.from(4),
  sale['listingDeadline'],
);
const end = 1767225600;
String word(Object n) => BigInt.parse('$n').toRadixString(16).padLeft(64, '0');
final signer = [...List.filled(31, 0), 5];
final payerKey = [...List.filled(31, 0), 4];
final other = [...List.filled(31, 0), 3];
String address(List<int> key) => Secp256k1.addressOfScalar(key);
String named(int n) => n.toString().padLeft(32, '0');

class Market {
  int time = end - 450;
  final dir = Directory.systemTemp.createTempSync('stardust-offer');
  late final Handles handles;
  late final PremiumNames reader;
  late PremiumCheckout service;
  final wallet = {named(1): buyer, named(2): seller, named(3): address(other)};
  final broadcasts = <String>{}, simulations = <String>{};
  String owner = seller, approved = pin.address;
  int epoch = 2, nonce = 4;
  bool paused = false, wrongCode = false, loseReply = false;
  BigInt available = price, allowance = price;
  DateTime now() => DateTime.fromMillisecondsSinceEpoch(time * 1000);
  final directory = '0x1111111111111111111111111111111111111111';
  final payerAddress = address(payerKey);

  void init() {
    final config = StardustV2Config(
      chainId: 143,
      rpc: ['https://a.invalid', 'https://b.invalid'],
      token: StardustRegistrar.token,
      bridge: address(other),
      signerKey: signer,
      payerKey: payerKey,
      fromBlock: 999,
    );
    final chain = FakeChain(token: config.token, bridge: config.bridge, signer: address(signer), address: payerAddress)
      ..network = 143;
    final v = StardustV2(
      config: config,
      chain: chain,
      walletOf: (id) => wallet[id],
      kinds: Kinds(wallet),
      now: now,
      payer: PayerKey(chainId: 143, rpc: config.rpc, key: payerKey, post: post, now: now),
    )..load();
    handles =
        Handles(
            config: HandlesConfig(collectibles: true, taggedNames: true, registrationStart: (end - 90 * 86400) * 1000),
            dataDir: dir,
            now: now,
          )
          ..load()
          ..chainLedger = v;
    reader = PremiumNames(
      PremiumDeployment.from({
        'GHOST_COLLECTIBLE_CONTRACT': StardustRegistrar.collection,
        'GHOST_COLLECTIBLE_DIRECTORY': directory,
        'GHOST_COLLECTIBLE_FROM_BLOCK': '100',
        'GHOST_COLLECTIBLE_RPC': config.rpc.join(','),
      })!,
      now: now,
      post: post,
    );
    restart();
    addTearDown(() async {
      reader.stop();
      handles.save();
      if (dir.existsSync()) dir.deleteSync(recursive: true);
    });
  }

  void restart() => service = PremiumCheckout(handles, reader, signer, now: now)..installSponsor(pin);
  Future<Map> request(int person, String action, [Map extra = const {}]) => service.sponsored(named(person), {
    'name': 'alice',
    'buyer': wallet[named(person)],
    'action': action,
    'expectedHelper': pin.address,
    ...extra,
  }, () => true);
  Future<Map> list() => request(2, 'list', {
    'price': sale['price'],
    'deadline': sale['listingDeadline'],
    'target': sale['target'],
    'signature': sale['sellerSignature'],
  });
  Future<Map> buy() =>
      request(1, 'buy', {'listing': sale['listing'], 'deadline': end, 'signature': sale['buyerSignature']});

  Future<Object?> post(String url, Map<String, Object?> body) async {
    final args = body['params'] as List;
    switch (body['method']) {
      case 'eth_chainId':
        return '0x8f';
      case 'eth_getBlockByNumber':
        return {'number': '0x64', 'timestamp': '0x${time.toRadixString(16)}', 'hash': '0x${word(100)}'};
      case 'eth_getBalance':
        return args.first == pin.address ? '0x1bc16d674ec80000' : '0x0';
      case 'eth_getCode':
        return args.first == pin.address ? (wrongCode ? '0x6001' : '0x6000') : '0x';
      case 'eth_gasPrice':
        return '0x199c82cc00'; // 110 gwei
      case 'eth_getTransactionCount':
        return '0x0';
      case 'eth_maxPriorityFeePerGas':
        return '0x77359400';
      case 'eth_estimateGas':
        return '0x70000';
      case 'eth_sendRawTransaction':
        broadcasts.add(args.first);
        if (loseReply) return null;
        return Eip712.hex0x(keccak256(Eip712.unhex(args.first)));
      case 'eth_call':
        final req = args.first as Map;
        final String data = req['data'];
        if (req['from'] == payerAddress) {
          if (req['to'] != pin.address) return null;
          simulations.add(data);
          return '0x';
        }
        final words = {
          'active()': 1,
          'directory()': directory,
          'registrar()': StardustRegistrar.collection,
          'usdc()': PremiumNames.monadUsdc,
          'signer()': address(signer),
          'priorityEndsAt()': end,
          'priorityStartsAt()': end - 90 * 86400,
          'MINT_PRICE()': StardustRegistrar.unit,
          'collection()': StardustRegistrar.collection,
          'token()': StardustRegistrar.token,
          'payer()': payerAddress,
          'PRICE()': StardustRegistrar.unit,
          'COST()': StardustRegistrar.amount,
          'MIN_SALE_PRICE()': StardustRegistrar.amount,
          'linkGasCredit()': pin.linkGasCredit,
          'paused()': paused ? 1 : 0,
          'remainingToday()': 2,
          'treasury()': StardustRegistrar.treasury,
          'SALE_FEE_BPS()': 300,
          'balanceOf(address)': available,
          'nonces(address)': 7,
          'allowance(address,address)': allowance,
          'listingNonces(bytes32)': nonce,
          'getApproved(uint256)': approved,
        };
        if (data == Eip712.hex0x(Abi.selector('lookup(bytes32)')) + key)
          return '0x' + [owner, 0, epoch, 3, 0, 0, 0, 0].map(word).join();
        for (final e in words.entries) {
          if (data.startsWith(Eip712.hex0x(Abi.selector(e.key)))) return '0x' + word(e.value);
        }
    }
    return null;
  }
}

void main() {
  test('no registrar by default; malformed pins fail closed', () {
    expect(StardustRegistrar.from({}), isNull);
    final config = {
      'GHOST_STARDUST_REGISTRAR': pin.address,
      'GHOST_STARDUST_REGISTRAR_CODEHASH': pin.codeHash,
      'GHOST_STARDUST_LINK_CREDIT': pin.linkGasCredit.toString(),
    };
    expect(StardustRegistrar.from(config)!.address, pin.address);
    for (final key in config.keys) {
      expect(() => StardustRegistrar.from({...config}..remove(key)), throwsFormatException);
    }
    expect(
      () => StardustRegistrar.from({...config, 'GHOST_STARDUST_LINK_CREDIT': '50000000000000001'}),
      throwsFormatException,
    );
  });
  test('same signatures and calldata as the Rust and Solidity registration fixture', () {
    final Map v = vector('username');
    final digest = pin.registrationDigest(Eip712.unhex(v['checkout']), v['mode'], buyer, 7);
    expect(Eip712.hex0x(digest), v['registration']);
    final purchase = pin.purchase(digest, buyer, 7, end);
    expect(Eip712.hex0x(purchase), v['purchase']);
    expect(Secp256k1.signerOfDigest(purchase, Eip712.unhex(v['signature'])), buyer);
    final data = StardustRegistrar.encode(
      key: key,
      id: v['holder'].substring(2),
      mode: v['mode'],
      buyer: buyer,
      deadline: end,
      nonce: 7,
      voucher: v['voucher'],
      delivery: v['delivery'],
      signature: v['signature'],
      proof: v['proof'],
    );
    expect(Eip712.hex0x(data), v['data']);
  });
  test('resale and cancellation encoding agree with both other implementations', () {
    expect(Eip712.hex0x(order.digest), sale['listing']);
    expect(Eip712.hex0x(order.buyDigest(buyer, 7, end)), sale['buy']);
    expect(Eip712.hex0x(order.cancelDigest(end)), sale['cancel']);
    expect(
      Eip712.hex0x(order.buyData(buyer, 7, end, sale['sellerSignature'], sale['buyerSignature'])),
      sale['buyData'],
    );
    expect(Eip712.hex0x(order.cancelData(end, sale['cancelSignature'])), sale['cancelData']);
  });
  test('sponsored sale forwards exact calldata once across retries, timeout and restart', () async {
    final m = Market()..init();
    expect((await m.list())['ok'], true);
    expect((await m.request(3, 'names'))['names'], ['alice']);
    expect((await m.request(1, 'offer'))['offer']['listing'], sale['listing']);
    m.loseReply = true;
    final first = await m.buy();
    expect(first['tx'], isNotNull);
    expect(m.simulations.single, sale['buyData']);
    expect(m.broadcasts, hasLength(1));
    m.restart();
    final status = {'digest': sale['buy']};
    expect((await m.request(1, 'marketStatus', status))['tx'], first['tx']);
    expect((await m.request(2, 'marketStatus', status))['ok'], false);
    expect((await m.request(1, 'marketStatus', {'digest': 'approval/$buyer/0'}))['ok'], false);
    expect((await m.request(1, 'marketStatus', {'digest': sale['cancel']}))['tx'], isNull);
    expect(await m.buy(), first);
    expect(m.broadcasts, hasLength(1));
    m.epoch++;
    expect((await m.buy())['ok'], false);
    expect((await m.request(1, 'offer'))['offer'], isNull);
  });
  test('only the exact targeted wallet sees a private offer; no public spelling is saved', () async {
    final m = Market()..init();
    final target = StardustOffer(
      pin,
      key,
      seller,
      buyer,
      price,
      BigInt.two,
      BigInt.from(3),
      BigInt.from(4),
      sale['listingDeadline'],
    );
    final sig = Eip712.hex0x(Secp256k1.signDigest([...List.filled(31, 0), 2], target.digest));
    final result = await m.request(2, 'list', {
      'target': buyer,
      'price': sale['price'],
      'deadline': target.deadline,
      'signature': sig,
    });
    expect(result['ok'], true);
    expect((await m.request(1, 'offer'))['offer']['target'], buyer);
    expect((await m.request(3, 'offer'))['offer'], isNull);
    expect((await m.request(3, 'names'))['names'], isEmpty);
    expect(File('${m.dir.path}/username-sponsor-143.json').readAsStringSync(), isNot(contains('alice')));
    expect((await m.buy())['ok'], false);
    expect(m.broadcasts, isEmpty);
  });
  test('approval funding is purpose-bound and follows an active listing', () async {
    final m = Market()..init();
    expect((await m.list())['ok'], true);
    m.allowance = BigInt.zero;
    final tx = (vector('approval') as List).singleWhere((r) => r['purpose'] == 'buy');
    final approval = {
      'listing': sale['listing'],
      'nonce': 0,
      'gas': 90000,
      'tip': tx['tip'],
      'maxFee': tx['most'],
      'signature': tx['signature'],
    };
    for (final changes in [
      {'gas': 91000},
      {'nonce': 1},
      {'signature': sale['buyerSignature']},
      {'maxFee': '900000000000'},
    ]) {
      expect((await m.request(1, 'fundBuy', {...approval, ...changes}))['ok'], false);
    }
    m.available = price - BigInt.one;
    expect((await m.request(1, 'fundBuy', approval))['ok'], false);
    m.available = price;
    expect((await m.buy())['ok'], false);
    expect(m.broadcasts, isEmpty);
    final approvalTx = await m.request(1, 'fundBuy', approval);
    expect(approvalTx['tx'], isNotNull);
    expect(await m.request(1, 'fundBuy', approval), approvalTx);
    expect(m.broadcasts, hasLength(1));
    expect(m.broadcasts.single, contains(buyer.substring(2)));
    expect(m.broadcasts.single, contains((BigInt.from(90000) * BigInt.parse(tx['most'])).toRadixString(16)));
  });
  test('cancellation works even with the registrar paused, delivery and stale orders do not', () async {
    final m = Market()..init();
    expect((await m.list())['ok'], true);
    m.paused = true;
    expect((await m.buy())['ok'], false);
    final c = await m.request(2, 'cancel', {
      'deadline': end,
      'signature': sale['cancelSignature'],
      'listing': sale['listing'],
    });
    expect(c['ok'], true);
    expect(m.simulations.single, sale['cancelData']);
    m.paused = false;
    m.nonce++;
    expect((await m.buy())['ok'], false);
    expect((await m.list())['ok'], false);
    expect(m.broadcasts, hasLength(1));
  });
  test('a different deployment or an unsigned change never reaches the sponsor', () async {
    final m = Market()..init();
    m.wrongCode = true;
    expect((await m.list())['ok'], false);
    m.wrongCode = false;
    for (final p in [price + BigInt.one, StardustRegistrar.amount - BigInt.one]) {
      expect(
        (await m.request(2, 'list', {
          'target': sale['target'],
          'deadline': sale['listingDeadline'],
          'price': '$p',
          'signature': sale['sellerSignature'],
        }))['ok'],
        false,
      );
    }
    expect(m.broadcasts, isEmpty);
  });
}
