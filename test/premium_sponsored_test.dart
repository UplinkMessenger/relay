import 'dart:convert';
import 'dart:io';

import 'package:ghost_relay/eip712.dart';
import 'package:ghost_relay/eth_tx.dart';
import 'package:ghost_relay/handles.dart';
import 'package:ghost_relay/keccak.dart';
import 'package:ghost_relay/p256.dart';
import 'package:ghost_relay/premium_checkout.dart';
import 'package:ghost_relay/premium_names.dart';
import 'package:ghost_relay/secp256k1.dart';
import 'package:ghost_relay/stardust_registrar.dart';
import 'package:ghost_relay/stardust_v2.dart';
import 'package:test/test.dart';

import 'stardust_v2_test.dart' show FakeChain, Kinds;

// Synthetic signatures, disconnected RPCs and a local payer only.
const _nodes = ['https://first.invalid', 'https://second.invalid'];
const _id = '5baff89de7de5c1d7b6193a1567ceeeb';
const _buyer = '0x7e5f4552091a69125d5dfcb7b8c2659029395bdf';
const _directory = '0xc7d1a734ebe3dfffa1327dcfaa1df4558a13d8ea';
const _usdc = '0x754704bc059f8c67012fed69bc8a327a5aafb603';
const _collection = StardustRegistrar.collection;
const _token = StardustRegistrar.token;
const _router = '0x2222222222222222222222222222222222222222';
const _deadline = 1767225600;
const _now = _deadline - 600;
const _start = _now - 86400;
const _price = 100000000000;
const _tip = 2000000000;
final _amount = StardustRegistrar.amount;
final _credit = BigInt.from(50000000000000000);
final _mint = jsonDecode(File('test/vectors/sponsored_username_v1.json').readAsStringSync()) as Map;
final _approval = (jsonDecode(File('test/vectors/sponsored_approval_v1.json').readAsStringSync()) as List).first as Map;

List<int> _key(int n) => [...List.filled(31, 0), n];
String _word(Object n) => BigInt.parse(n.toString()).toRadixString(16).padLeft(64, '0');
String _hex(Object n) => '0x${BigInt.parse(n.toString()).toRadixString(16)}';
final _selectors = <String, String>{};
String _selector(String method) =>
    _selectors.putIfAbsent(method, () => Eip712.hex0x(keccak256(utf8.encode(method))).substring(0, 10));

class _Fixture {
  final folder = Directory.systemTemp.createTempSync('username-sponsor-');
  final wallets = <String, String?>{_id: _buyer};
  late final Handles handles;
  late final PremiumNames registry;
  late final StardustV2 ledger;
  late final PayerKey payer;
  late PremiumCheckout checkout;
  late int expires;
  final pin = StardustRegistrar(address: _router, codeHash: Eip712.hex0x(keccak256([0x60, 0])), linkGasCredit: _credit);
  int time = _now;
  int pendingNonce = 0;
  BigInt allowance = BigInt.zero, balance = _amount, native = BigInt.zero;
  String? fault;
  final sent = <String, List<String>>{};
  final simulations = <Map>[];
  final estimates = <Map>[];
  final unexpected = <String>[];
  final reads = <String, Set<String>>{};
  final messages = <Map<String, Object?>>[];

  DateTime now() => DateTime.fromMillisecondsSinceEpoch(time * 1000, isUtc: true);
  void tell(Map<String, Object?> message) => messages.add(message);
  void install() {
    checkout = PremiumCheckout(handles, registry, _key(2), now: now)..installSponsor(pin);
    handles.premiumStardust = checkout.sponsored;
  }

  void init() {
    addTearDown(() => folder.deleteSync(recursive: true));
    handles = Handles(
      dataDir: folder,
      config: const HandlesConfig(
        collectibles: true,
        secondaryClaims: true,
        taggedNames: true,
        registrationStart: _start * 1000,
      ),
      now: now,
    )..load();
    addTearDown(handles.save);
    handles.came(_id, tell, key: P256.publicOf(_key(1)));
    registry = PremiumNames(
      PremiumDeployment.from({
        'GHOST_COLLECTIBLE_CONTRACT': _collection,
        'GHOST_COLLECTIBLE_DIRECTORY': _directory,
        'GHOST_COLLECTIBLE_FROM_BLOCK': '700',
        'GHOST_COLLECTIBLE_RPC': _nodes.join(','),
      })!,
      now: now,
      post: post,
    );
    addTearDown(registry.stop);
    payer = PayerKey(chainId: 143, rpc: _nodes, key: _key(3), now: now, post: post);
    const bridge = '0x4444444444444444444444444444444444444444';
    final chain = FakeChain(
      token: _token,
      bridge: bridge,
      signer: Secp256k1.addressOfScalar(_key(4)),
      address: payer.address,
    )..network = 143;
    ledger = StardustV2(
      config: StardustV2Config(
        chainId: 143,
        rpc: _nodes,
        token: _token,
        bridge: bridge,
        signerKey: _key(4),
        payerKey: _key(3),
        fromBlock: 700,
      ),
      chain: chain,
      payer: payer,
      walletOf: (id) => wallets[id],
      kinds: Kinds(wallets),
      now: now,
      dataDir: folder,
    )..load();
    addTearDown(ledger.stop);
    handles
      ..premiumNames = registry
      ..chainLedger = ledger;
    install();
    final hold = handles.collectible(_id, 'test', 'alice', 'reserve');
    expect(hold['status'], 'held');
    expires = hold['expires'] as int;
    expect(expires, _deadline * 1000);
    addTearDown(() => expect(unexpected, isEmpty));
  }

  Future<Map<String, Object?>> send(String action, [Map extra = const {}]) async {
    messages.clear();
    await handles.said(_id, {
      'dir': 'premiumStardust',
      'action': action,
      'buyer': _buyer,
      'expectedHelper': _router,
      'name': 'alice',
      'expires': expires,
      ...extra,
    }, tell);
    return messages.singleWhere((entry) => entry['dir'] == 'premiumStardust');
  }

  Future<Map<String, Object?>> quote() async {
    final q = await send('quote');
    expect(q['ok'], true, reason: '$q');
    expect(q['mode'], 'holderMint');
    expect(q['deadline'], _deadline);
    expect(q['purchase'], _mint['purchase']);
    expect(q['spendNonce'], '7');
    expect(q['amount'], _amount.toString());
    expect(q['linkGasCredit'], _credit.toString());
    return q;
  }

  Map<String, Object?> funding(Map q) => {
    'ask': q['ask'],
    'nonce': 0,
    'tip': _approval['tip'],
    'gas': int.parse(_approval['gas'] as String),
    'maxFee': _approval['most'],
    'signature': _approval['signature'],
  };
  Map<String, Object?> purchase(Map q) => {'ask': q['ask'], 'signature': _mint['signature'], 'proof': '0x'};

  Future<Map<String, Object?>> requestGrant(Map quote, int nonce) {
    pendingNonce = nonce;
    final tx = Eip1559Tx(
      chainId: 143,
      nonce: nonce,
      gas: int.parse(_approval['gas']),
      maxFee: BigInt.parse(_approval['most']),
      maxPriorityFee: BigInt.parse(_approval['tip']),
      to: _token,
      data: Eip712.unhex(_approval['data']),
    );
    return send('fundApproval', {
      ...funding(quote),
      'nonce': nonce,
      'signature': Eip712.hex0x(Secp256k1.signDigest(_key(1), tx.signingHash())),
    });
  }

  // Restore a sponsor ledger after a restart. The oldest record will leave
  // the rolling window in one second, the others remain for another hour.
  void restoreHistory({required bool grants, required int count, required String scope}) {
    final file = File('${folder.path}/username-sponsor-143.json');
    final book = jsonDecode(file.readAsStringSync()) as Map;
    final records = book['sent'] as Map;
    for (var i = 1; i <= count; i++) {
      final wallet = scope == 'wallet' ? _buyer : '0x${_word(i).substring(24)}';
      final id = scope == 'account' ? _id : _word(i).substring(32);
      records[grants ? 'approval/$wallet/${i - 1}' : '0x${_word(i)}'] = {
        'id': id,
        'wallet': wallet,
        'time': time - 86400 + (i == 1 ? 1 : 3600),
        'tx': '0x${_word(i + count)}',
        'grant': grants,
      };
    }
    file.writeAsStringSync(jsonEncode(book));
    install();
  }

  String expected({
    required int nonce,
    required String to,
    required int gas,
    required BigInt value,
    String data = '0x',
  }) => Eip712.hex0x(
    Eip1559Tx(
      chainId: 143,
      nonce: nonce,
      gas: gas,
      maxPriorityFee: BigInt.from(_tip),
      maxFee: BigInt.from(2 * _price + _tip),
      to: to,
      value: value,
      data: Eip712.unhex(data),
    ).signed(_key(3)),
  );

  Map<String, String> get _calls => {
    'active()': _word(1),
    'directory()': _word(_directory),
    'registrar()': _word(_collection),
    'usdc()': _word(_usdc),
    'signer()': _word(checkout.address),
    'priorityStartsAt()': _word(_start),
    'priorityEndsAt()': _word(_start + 90 * 86400),
    'MINT_PRICE()': _word(StardustRegistrar.unit),
    'protectedName(bytes32)': _word(0),
    'lookup(bytes32)': _word(0) * 8,
    'holderOf(bytes32)': _word(96) + _word(0) * 3,
    'mintNonce(bytes32)': _word(0),
    'collection()': _word(_collection),
    'token()': _word(_token),
    'payer()': _word(payer.address),
    'PRICE()': _word(StardustRegistrar.unit),
    'COST()': _word(_amount),
    'linkGasCredit()': _word(_credit),
    'paused()': _word(0),
    'remainingToday()': _word(10),
    'treasury()': _word(StardustRegistrar.treasury),
    'SALE_FEE_BPS()': _word(300),
    'MIN_SALE_PRICE()': _word(_amount),
    'balanceOf(address)': _word(balance),
    'nonces(address)': _word(7),
    'allowance(address,address)': _word(allowance),
  };

  Future<Object?> post(String url, Map<String, Object?> body) async {
    final args = body['params'] as List;
    final second = url == _nodes.last;
    final method = body['method'];
    if (!_nodes.contains(url)) unexpected.add(url);
    switch (method) {
      case 'eth_chainId':
        return '0x8f';
      case 'eth_getBlockByNumber':
        return {'number': _hex(700), 'hash': '0x${_word(700)}', 'timestamp': _hex(time)};
      case 'eth_getCode':
        if (args.first == _buyer) return fault == 'contract' ? '0x1234' : '0x';
        if (args.first == _router) return fault == 'code' && second ? '0x60fe' : '0x6000';
      case 'eth_getBalance':
        if (args.first == _router) return fault == 'reserve' ? '0x0' : _hex(StardustRegistrar.unit + _credit);
        if (args.first == _buyer) return _hex(fault == 'fork' && second ? native + BigInt.one : native);
      case 'eth_getTransactionCount':
        if (args.last == 'pending' && args.first == _buyer) return fault == 'used' ? '0x1' : _hex(pendingNonce);
        if (args.last == 'pending' && args.first == payer.address) return _hex(sent.length);
      case 'eth_gasPrice':
        return _hex(fault == 'gas' ? 250000000000 : _price);
      case 'eth_maxPriorityFeePerGas':
        return _hex(_tip);
      case 'eth_estimateGas':
        estimates.add(args.first as Map);
        return _hex(
          fault == 'expensive' && second
              ? 1300001
              : second
              ? 500000
              : 450000,
        );
      case 'eth_sendRawTransaction':
        final raw = args.single as String;
        sent.putIfAbsent(raw, () => []).add(url);
        return fault == 'timeout' ? null : Eip712.hex0x(keccak256(Eip712.unhex(raw)));
      case 'eth_call':
        final call = args.first as Map;
        if (args.last == 'latest') {
          simulations.add(call);
          if (fault == 'unlink' && second) wallets.remove(_id);
          if (fault == 'expire' && second) time = _deadline;
          return fault == 'revert' && second ? '0xdead' : '0x';
        }
        final at = args.last as Map;
        if (at['blockHash'] != '0x${_word(700)}' || at['requireCanonical'] != true) unexpected.add('unpinned block');
        for (final entry in _calls.entries) {
          final name = entry.key;
          final target = switch (name) {
            'registrar()' || 'holderOf(bytes32)' => _directory,
            'active()' ||
            'directory()' ||
            'usdc()' ||
            'signer()' ||
            'priorityStartsAt()' ||
            'priorityEndsAt()' ||
            'MINT_PRICE()' ||
            'protectedName(bytes32)' ||
            'lookup(bytes32)' ||
            'mintNonce(bytes32)' => _collection,
            'balanceOf(address)' || 'allowance(address,address)' => _token,
            'paused()' when call['to'] == _token => _token,
            _ => _router,
          };
          final suffix = name.endsWith('(bytes32)')
              ? (_mint['nameKey'] as String).substring(2)
              : name.endsWith('(address)')
              ? _word(_buyer)
              : name.endsWith('(address,address)')
              ? _word(_buyer) + _word(_router)
              : '';
          if (call['data'] != _selector(name) + suffix || call['to'] != target) continue;
          reads.putIfAbsent(name, () => {}).add(url);
          final bad = fault == name || fault == 'token-paused' && target == _token && name == 'paused()';
          return '0x${bad ? _word(name == 'remainingToday()' ? 0 : 2) : entry.value}';
        }
    }
    unexpected.add('$method $args');
    return null;
  }
}

void main() {
  late _Fixture f;
  setUp(() {
    f = _Fixture()..init();
  });

  test('signed-in hold, sponsored approval and checkout from a zero MON wallet', () async {
    final terms = await f.send('available');
    expect(terms['ok'], true, reason: '$terms');
    final q = await f.quote();
    expect((await f.quote())['ask'], q['ask']);
    expect((await f.send('submit', f.purchase(q)))['ok'], false);
    expect(f.sent, isEmpty);
    final funded = await f.send('fundApproval', f.funding(q));
    expect(funded['ok'], true, reason: '$funded');
    final grant = f.expected(nonce: 0, to: _buyer, gas: 21000, value: BigInt.from(90000) * BigInt.from(120000000000));
    expect(f.sent, {grant: _nodes});
    expect((await f.send('fundApproval', f.funding(q)))['tx'], funded['tx']);
    expect(f.sent, {grant: _nodes});
    f.allowance = _amount;
    final result = await f.send('submit', f.purchase(q));
    expect(result['ok'], true, reason: '$result');
    expect(result['state'], 'sent');
    final data = (_mint['data'] as String)
        .replaceFirst((_mint['voucher'] as String).substring(2), (q['signature'] as String).substring(2))
        .replaceFirst((_mint['delivery'] as String).substring(2), (q['delivery'] as String).substring(2));
    final tx = f.expected(nonce: 1, to: _router, gas: 575000, value: BigInt.zero, data: data);
    expect(f.sent, {grant: _nodes, tx: _nodes});
    expect(result['tx'], Eip712.hex0x(keccak256(Eip712.unhex(tx))));
    final call = {'from': f.payer.address, 'to': _router, 'value': '0x0', 'data': data};
    expect(f.estimates, [call, call]);
    final simulation = {...call, 'gas': _hex(575000)};
    expect(f.simulations, [simulation, simulation]);
    expect((await f.send('submit', f.purchase(q)))['tx'], result['tx']);
    f.install();
    final status = await f.send('status', {'ask': q['ask']});
    expect(status['tx'], result['tx']);
    expect(status['state'], 'sent');
    expect(f.sent, {grant: _nodes, tx: _nodes});
    expect(f.reads.values.every((nodes) => nodes.length == 2), isTrue);
    final kept = File('${f.folder.path}/username-sponsor-143.json').readAsStringSync();
    for (final private in [
      'alice',
      _approval['signature'],
      _mint['signature'],
      q['signature'],
      q['delivery'],
      grant,
      tx,
    ]) {
      expect(kept, isNot(contains(private)));
    }
  });
  test('three distinct approvals consume the rolling budget and the fourth waits for the oldest grant', () async {
    final q = await f.quote();
    final sent = <String, List<String>>{};
    for (var nonce = 0; nonce < 3; nonce++) {
      f.time = _now + nonce * 60;
      final result = await f.requestGrant(q, nonce);
      expect(result['ok'], true, reason: '$result');
      sent[f.expected(nonce: nonce, to: _buyer, gas: 21000, value: BigInt.from(10800000000000000))] = _nodes;
      expect(f.sent, sent);
    }
    f.install();
    final retry = await f.requestGrant(q, 2);
    expect(retry['tx'], Eip712.hex0x(keccak256(Eip712.unhex(sent.keys.last))));
    expect((await f.requestGrant(q, 3))['err'], 'try_again');
    expect(f.sent, sent);

    f.time = _now + 86400 - 1;
    final hold = f.handles.collectible(_id, 'test', 'alice', 'reserve');
    expect(hold['status'], 'held');
    f.expires = hold['expires'] as int;
    final fresh = await f.send('quote');
    expect(fresh['ok'], true, reason: '$fresh');
    expect((await f.requestGrant(fresh, 3))['err'], 'try_again');
    expect(f.sent, sent);
    f.time++;
    expect((await f.requestGrant(fresh, 3))['ok'], true);
    sent[f.expected(nonce: 3, to: _buyer, gas: 21000, value: BigInt.from(10800000000000000))] = _nodes;
    expect((await f.requestGrant(fresh, 4))['err'], 'try_again');
    expect(f.sent, sent);
  });

  for (final scope in ['account', 'wallet', 'global']) {
    for (final grants in [true, false]) {
      final count = scope == 'global' ? (grants ? 150 : 300) : (grants ? 3 : 12);
      final kind = grants ? 'approval grants' : 'registrations';
      test('rolling $scope limit of $count $kind survives restart', () async {
        final q = await f.quote();
        f.restoreHistory(grants: grants, count: count, scope: scope);
        // For the wallet-only case the historical grants were to different
        // accounts using the same wallet. Always use an unused buyer nonce.
        if (!grants) f.allowance = _amount;
        Future<Map<String, Object?>> attempt() => grants ? f.requestGrant(q, count) : f.send('submit', f.purchase(q));
        final denied = await attempt();
        expect(denied['err'], 'try_again', reason: '$denied');
        expect(f.sent, isEmpty);
        f.time++;
        final accepted = await attempt();
        expect(accepted['ok'], true, reason: '$accepted');
        expect(f.sent.values.single, _nodes);
      });
    }
  }

  test('registration sponsorship remains available after the last approval grant', () async {
    final q = await f.quote();
    f.restoreHistory(grants: true, count: 3, scope: 'wallet');
    f.allowance = _amount;
    final result = await f.send('submit', f.purchase(q));
    expect(result['ok'], true, reason: '$result');
    expect(f.sent.values.single, _nodes);
  });

  test('only top up the shortfall for the signed approval fee', () async {
    f.native = BigInt.from(9000000000000000);
    final q = await f.quote();
    final result = await f.send('fundApproval', f.funding(q));
    expect(result['ok'], true);
    final grant = f.expected(nonce: 0, to: _buyer, gas: 21000, value: BigInt.from(1800000000000000));
    expect(f.sent, {grant: _nodes});
    f.install();
    final retry = await f.send('fundApproval', f.funding(q));
    expect(retry['tx'], result['tx']);
    expect(f.sent, {grant: _nodes});
  });

  test('a wallet that can already afford approval receives no grant', () async {
    f.native = BigInt.from(10800000000000000);
    final q = await f.quote();
    final result = await f.send('fundApproval', f.funding(q));
    expect(result['ok'], true);
    expect(result.containsKey('tx'), isFalse);
    expect(f.sent, isEmpty);
  });

  test('require the signed-in account, linked wallet, pinned helper and current hold', () async {
    expect((await f.send('quote', {'expectedHelper': _buyer}))['ok'], false);
    expect((await f.send('quote', {'expires': f.expires - 1}))['ok'], false);
    expect((await f.send('quote', {'name': 'maya'}))['ok'], false);
    f.wallets.remove(_id);
    expect((await f.send('quote'))['err'], 'no_wallet');
    f.wallets[_id] = _buyer;
    f.handles.went(_id, f.tell);
    expect((await f.send('quote'))['ok'], false);
    expect(f.reads, isEmpty);
    expect(f.sent, isEmpty);
  });

  test('quote and purchase require at least 5,000 on-chain SDUST', () async {
    final q = await f.quote();
    f.balance -= BigInt.one;
    f.allowance = _amount;
    expect((await f.send('quote'))['err'], 'not_enough');
    expect((await f.send('submit', f.purchase(q)))['err'], 'not_enough');
    expect(f.estimates, isEmpty);
    expect(f.sent, isEmpty);
  });

  test('reject a different signature, proof, fee, or non-exact allowance', () async {
    final q = await f.quote();
    final funding = f.funding(q);
    expect((await f.send('fundApproval', {...funding, 'maxFee': '120000000001'}))['ok'], false);
    expect((await f.send('fundApproval', {...funding, 'signature': _mint['signature']}))['ok'], false);
    for (final amount in [_amount - BigInt.one, _amount + BigInt.one]) {
      f.allowance = amount;
      expect((await f.send('fundApproval', funding))['ok'], false);
      expect((await f.send('submit', f.purchase(q)))['ok'], false);
    }
    f.allowance = _amount;
    expect((await f.send('submit', {...f.purchase(q), 'proof': '0x01'}))['ok'], false);
    expect((await f.send('submit', {...f.purchase(q), 'signature': _approval['signature']}))['ok'], false);
    expect(f.estimates, isEmpty);
    expect(f.sent, isEmpty);
  });

  for (final fault in [
    'code',
    'collection()',
    'token()',
    'payer()',
    'PRICE()',
    'COST()',
    'linkGasCredit()',
    'paused()',
    'remainingToday()',
    'treasury()',
    'SALE_FEE_BPS()',
    'MIN_SALE_PRICE()',
    'token-paused',
    'reserve',
    'gas',
  ]) {
    test('decline sponsorship on unsafe registrar state ($fault)', () async {
      f.fault = fault;
      expect((await f.send('available'))['ok'], false);
      expect(f.sent, isEmpty);
    });
  }

  for (final fault in ['contract', 'used', 'fork']) {
    test('decline approval funding on unsafe buyer state ($fault)', () async {
      final q = await f.quote();
      f.fault = fault;
      expect((await f.send('fundApproval', f.funding(q)))['ok'], false);
      expect(f.sent, isEmpty);
    });
  }

  for (final fault in ['expensive', 'revert', 'unlink', 'expire']) {
    test('fail closed before broadcasting registration ($fault)', () async {
      final q = await f.quote();
      f.allowance = _amount;
      f.fault = fault;
      expect((await f.send('submit', f.purchase(q)))['ok'], false);
      expect(f.estimates, hasLength(2));
      expect(f.simulations, hasLength(fault == 'expensive' ? 0 : 2));
      expect(f.sent, isEmpty);
    });
  }

  test('a transport timeout leaves one durable transaction hash and no duplicate payment', () async {
    final q = await f.quote();
    f.allowance = _amount;
    f.fault = 'timeout';
    final result = await f.send('submit', f.purchase(q));
    final raw = f.sent.keys.single;
    final hash = Eip712.hex0x(keccak256(Eip712.unhex(raw)));
    expect(result['tx'], hash);
    f.install();
    f.time = _deadline + 1;
    expect((await f.send('status', {'ask': q['ask']}))['tx'], hash);
    expect((await f.send('submit', f.purchase(q)))['tx'], hash);
    expect(f.sent, {raw: _nodes});
  });
}
