import 'dart:io';
import 'dart:math';

import 'package:ghost_relay/eip712.dart';
import 'package:ghost_relay/secp256k1.dart';
import 'package:ghost_relay/stardust_hold.dart';
import 'package:ghost_relay/stardust_v2.dart';
import 'package:test/test.dart';

import 'stardust_v2_test.dart' show FakeChain;

/// Sends from the hold wallet's own key on the fake chain.
class HoldSender implements StardustSend {
  HoldSender(this.chain, this.address);
  final FakeChain chain;
  @override
  final String address;
  @override
  Future<String?> send(String to, List<int> data, int gas) => chain.sendAs(address, to, data);
}

/// Tips and paid first messages (stardust_hold.dart, GMFB-161) against the fake chain: the signed transfer into the
/// hold wallet through stardust_v2.dart, then the hold wallet paying it on.
void main() {
  final signerKey = List<int>.generate(32, (i) => i + 1);
  final payerKey = List<int>.generate(32, (i) => i + 50);
  final aliceKey = List<int>.generate(32, (i) => i + 100);
  final bobKey = List<int>.generate(32, (i) => i + 150);
  final holdKey = List<int>.generate(32, (i) => i + 200);
  final alice = Secp256k1.addressOfScalar(aliceKey), bob = Secp256k1.addressOfScalar(bobKey);
  final holdAddress = Secp256k1.addressOfScalar(holdKey);
  const treasury = '0x00000000000000000000000000000000000000ee';
  const token = '0x5fbdb2315678afecb367f032d93f642f64180aa3', bridge = '0xe7f1725e7734ce288f8367e1bb143e90bb3f0512';
  final a = 'a' * 32, b = 'b' * 32, c = 'c' * 32;
  final unit = StardustV2.unit;
  BigInt whole(int n) => BigInt.from(n) * unit;

  late Directory dir;
  late FakeChain chain;
  late Map<String, String?> wallets;
  late List<String> alarms;
  late List<(String, Map<String, Object?>)> said;
  late DateTime now;
  late StardustHold hold;
  late StardustV2 v;

  StardustHold makeHold() => StardustHold(
    config: StardustHoldConfig(holdKey: holdKey, treasury: treasury),
    chain: chain,
    sender: HoldSender(chain, holdAddress),
    token: token,
    walletOf: (id) => wallets[id],
    holdsAName: (id) => id != 'f' * 32,
    usernameOf: (id) => id == a ? 'alice' : null,
    dataDir: dir,
    say: (id, m) => said.add((id, m)),
    now: () => now,
    random: Random(3),
  )..load();

  StardustV2 makeV2() => StardustV2(
    config: StardustV2Config(chainId: 10143, rpc: const ['http://127.0.0.1:1'], token: token, bridge: bridge, signerKey: signerKey, payerKey: payerKey, fromBlock: 1000),
    chain: chain,
    payer: chain,
    walletOf: (id) => wallets[id],
    kinds: StardustKindsOf(
      shop: (_, _) => const SpendQuote.refused('item'),
      shopDone: (_, _, _) {},
      send: (_, _) => const SpendQuote.refused('off'),
      sendDone: (_, _, _, _, {toWallet}) {},
      hold: hold,
    ),
    dataDir: dir,
    alarm: alarms.add,
    now: () => now,
    random: Random(7),
  )
    ..holdOut = hold
    ..load();

  Future<void> settle() async {
    for (var i = 0; i < 2; i++) {
      await v.tick();
      await hold.tick();
      chain.mine();
      await v.tick();
      await hold.tick();
      chain.deepen();
      await v.tick();
      await hold.tick();
    }
  }

  List<int> sign(Map<String, Object?> typed, List<int> key) {
    final m = (typed['message'] as Map).cast<String, Object?>();
    expect(typed['primaryType'], 'Transfer');
    return Secp256k1.signDigest(key, StardustV2Typed.transferDigest(10143, token, from: m['from'] as String, to: m['to'] as String, amount: BigInt.parse(m['amount'] as String), nonce: int.parse(m['nonce'] as String), deadline: m['deadline'] as int));
  }

  /// Asks [what] for [who], signs it with [key] and lets it go through: the typed data asked.
  Future<Map<String, Object?>> pay(String who, List<int> key, Map<String, Object?> what) async {
    final asked = await v.ask(who, what);
    expect(asked.error, isNull);
    final typed = (asked.answer!['typed'] as Map).cast<String, Object?>();
    final signed = await v.signed(who, asked.answer!['ask'] as String, sign(typed, key));
    expect(signed.error, isNull);
    await settle();
    return typed;
  }

  setUp(() async {
    dir = Directory.systemTemp.createTempSync('stardust_hold');
    chain = FakeChain(token: token, bridge: bridge, signer: Secp256k1.addressOfScalar(signerKey), address: Secp256k1.addressOfScalar(payerKey));
    wallets = {a: alice, b: bob, c: null};
    alarms = [];
    said = [];
    now = DateTime.utc(2026, 12, 12, 12);
    hold = makeHold();
    v = makeV2();
    chain.balances[alice] = whole(2000);
    await v.refresh(alice);
  });
  tearDown(() => dir.deleteSync(recursive: true));

  final m1 = '1' * 64;

  test('a tip goes to the hold wallet by signed transfer, then 95% to the author and 5% to the treasury', () async {
    final typed = await pay(a, aliceKey, {'kind': 'tip', 'to': b, 'n': 100, 'id': 'd' * 32, 'm': m1});
    expect((typed['message'] as Map)['to'], holdAddress, reason: 'signed to the hold wallet, never straight on');
    expect(chain.balances[alice], whole(1900));
    expect(chain.balances[bob], whole(95));
    expect(chain.balances[treasury], whole(5));
    expect(chain.balances[holdAddress] ?? BigInt.zero, BigInt.zero);
    expect(hold.tipsOn([m1, '2' * 64]), {
      m1: {'n': 100, 'by': {a: 100}},
    });
    expect(said.any((s) => s.$1 == b && s.$2['dir'] == 'stardust-tip' && s.$2['by'] == 'alice'), isTrue);
    final byId = hold.read(['stardust', 'tips'], {'id': '${'d' * 32},${'e' * 32}'})!.$2['byId'] as Map;
    expect(byId.keys, ['d' * 32], reason: 'a tip never paid is not there');
    expect((byId['d' * 32] as Map)['n'], 100);
    expect(alarms, isEmpty, reason: 'the hold wallet\'s own payments are known to the watcher');
  });

  test('a tip\'s limits: amount, yourself, the message hash, the same id, a receiver with no name', () async {
    expect((await v.ask(a, {'kind': 'tip', 'to': b, 'n': 0, 'id': 'd' * 32, 'm': m1})).error, 'amount');
    expect((await v.ask(a, {'kind': 'tip', 'to': b, 'n': 1001, 'id': 'd' * 32, 'm': m1})).error, 'amount');
    expect((await v.ask(a, {'kind': 'tip', 'to': a, 'n': 5, 'id': 'd' * 32, 'm': m1})).error, 'yourself');
    expect((await v.ask(a, {'kind': 'tip', 'to': b, 'n': 5, 'id': 'd' * 32, 'm': 'nope'})).error, 'bad_request');
    expect((await v.ask(a, {'kind': 'tip', 'to': 'f' * 32, 'n': 5, 'id': 'd' * 32, 'm': m1})).error, 'no_receiver');
    await pay(a, aliceKey, {'kind': 'tip', 'to': b, 'n': 5, 'id': 'd' * 32, 'm': m1});
    expect((await v.ask(a, {'kind': 'tip', 'to': b, 'n': 5, 'id': 'd' * 32, 'm': m1})).error, 'id_used');
  });

  test('a tip to someone with no wallet waits, and is paid once they link one', () async {
    await pay(a, aliceKey, {'kind': 'tip', 'to': c, 'n': 40, 'id': 'd' * 32, 'm': m1});
    expect(chain.balances[holdAddress], whole(38), reason: 'the fee went; theirs is held');
    expect(hold.owed, 1);
    const carol = '0x00000000000000000000000000000000000000cc';
    wallets[c] = carol;
    await settle();
    expect(chain.balances[carol], whole(38));
    expect(hold.owed, 0);
  });

  group('paid first messages', () {
    setUp(() => expect(hold.setPrice(b, 50), isNull));

    test('a price is needed, and at least it is paid', () async {
      expect(hold.setPrice(b, 3), 'amount');
      expect(hold.setPrice(b, 1001), 'amount');
      expect((await v.ask(a, {'kind': 'dm', 'to': c, 'n': 50, 'id': 'd' * 32})).error, 'no_price');
      expect((await v.ask(a, {'kind': 'dm', 'to': b, 'n': 49, 'id': 'd' * 32})).error, 'amount');
      expect(hold.read(['stardust', 'dm-price', b], const {})!.$2['n'], 50);
    });

    test('held until answered; answering gives it all back to the wallet that paid', () async {
      final id = 'd' * 32;
      await pay(a, aliceKey, {'kind': 'dm', 'to': b, 'n': 50, 'id': id});
      expect(chain.balances[holdAddress], whole(50));
      expect(hold.dmOf(b, id)!['state'], 'held');
      expect(hold.dmOf(c, id), isNull, reason: 'only its payer and its receiver see it');
      expect((await v.ask(a, {'kind': 'dm', 'to': b, 'n': 50, 'id': 'e' * 32})).error, 'dm_open');
      expect(hold.settle(a, id, keep: false), 'bad_request', reason: 'only the receiver answers it');
      expect(hold.settle(b, id, keep: false), isNull);
      await settle();
      expect(chain.balances[alice], whole(2000));
      expect(chain.balances[treasury] ?? BigInt.zero, BigInt.zero, reason: 'no fee on a refund');
      expect(hold.settle(b, id, keep: true), 'settled');
      expect(alarms, isEmpty);
    });

    test('kept when blocked: the receiver has it, less 5%', () async {
      final id = 'd' * 32;
      await pay(a, aliceKey, {'kind': 'dm', 'to': b, 'n': 60, 'id': id});
      expect(hold.route(b, 'dm', {'op': 'keep', 'id': id}).$1, HttpStatus.ok);
      await settle();
      expect(chain.balances[bob], whole(57));
      expect(chain.balances[treasury], whole(3));
      expect(said.where((s) => s.$2['state'] == 'kept').map((s) => s.$1).toSet(), {a, b});
    });

    test('unanswered for 7 days, back to the payer by itself', () async {
      final id = 'd' * 32;
      await pay(a, aliceKey, {'kind': 'dm', 'to': b, 'n': 50, 'id': id});
      now = now.add(const Duration(days: 6, hours: 23));
      await settle();
      expect(hold.dmOf(a, id)!['state'], 'held');
      now = now.add(const Duration(hours: 2));
      await settle();
      expect(hold.dmOf(a, id)!['state'], 'refunded');
      expect(chain.balances[alice], whole(2000));
    });

    test('kept across a restart, and nothing paid twice', () async {
      final id = 'd' * 32;
      await pay(a, aliceKey, {'kind': 'dm', 'to': b, 'n': 50, 'id': id});
      hold.settle(b, id, keep: false);
      await settle();
      hold = makeHold();
      v = makeV2();
      expect(hold.dmOf(a, id)!['state'], 'refunded');
      await settle();
      expect(chain.balances[alice], whole(2000));
    });
  });

  test('a transfer out of the hold wallet this relay never made sounds the alarm', () async {
    hold.setPrice(b, 50);
    await pay(a, aliceKey, {'kind': 'dm', 'to': b, 'n': 50, 'id': 'd' * 32});
    await chain.sendAs(holdAddress, token, [...StardustHold.transferSelector, ...Eip712.addressWord(bob), ...Eip712.uintWord(whole(50))]);
    await settle();
    expect(alarms.single, contains('left the hold wallet'));
    expect(v.stopped, isNotNull);
  });

  test('GET /stardust says the hold wallet, the fee and the limits', () {
    final info = v.info()['hold'] as Map;
    expect(info['wallet'], holdAddress);
    expect(info['feeBps'], 500);
    expect(info['refundDays'], 7);
    expect(info['tip'], [1, 1000]);
    expect(info['dm'], [5, 1000]);
  });
}
