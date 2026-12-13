import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:ghost_relay/eip712.dart';
import 'package:ghost_relay/keccak.dart';
import 'package:ghost_relay/secp256k1.dart';
import 'package:ghost_relay/stardust_hold.dart';
import 'package:ghost_relay/stardust_v2.dart';
import 'package:test/test.dart';

import 'stardust_v2_test.dart' show FakeChain;

/// Signs and sends from the hold wallet's own key on the fake chain: one transaction a nonce, as a chain takes them.
class HoldSender implements HoldSend {
  HoldSender(this.chain, this.address);
  final FakeChain chain;
  @override
  final String address;
  int _next = 0, signs = 0;

  /// Whether an RPC takes what is sent ([takes]), and says so ([echo]); and what happens as it is sent (a block mined
  /// before the answer comes, say).
  bool takes = true, echo = true;
  Future<void> Function()? onBroadcast;
  final Map<int, String> _byNonce = {};

  @override
  Future<({String hash, int nonce, String raw})?> sign(String to, List<int> data, int gas) async {
    signs++;
    final raw = Eip712.hex0x(utf8.encode(jsonEncode({'n': _next, 'to': to, 'd': Eip712.hex0x(data)})));
    return (hash: Eip712.hex0x(keccak256(Eip712.unhex(raw))), nonce: _next, raw: raw);
  }

  @override
  Future<bool> broadcast(String raw, int nonce) async {
    if (!takes) return false;
    final j = jsonDecode(utf8.decode(Eip712.unhex(raw))) as Map;
    if (!_byNonce.containsKey(nonce)) {
      final hash = Eip712.hex0x(keccak256(Eip712.unhex(raw)));
      _byNonce[nonce] = hash;
      await chain.sendAs(address, j['to'] as String, Eip712.unhex(j['d'] as String), hash: hash);
      if (nonce + 1 > _next) _next = nonce + 1;
    }
    await onBroadcast?.call();
    return echo;
  }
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
  late HoldSender sender;
  bool stopped = false;

  StardustHold makeHold() => StardustHold(
    config: StardustHoldConfig(holdKey: holdKey, treasury: treasury),
    chain: chain,
    sender: sender,
    paused: () => stopped,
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
    sender = HoldSender(chain, holdAddress);
    stopped = false;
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
    expect(hold.read(['stardust', 'tips'], {'m': m1})!.$1, HttpStatus.badRequest, reason: 'who tipped a message isn\'t for anyone to list');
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

  // The security review of 2026-12-13.
  group('paying out safely', () {
    test('H1: a payout mined before the RPC answers is known to the watcher, so no alarm', () async {
      sender.onBroadcast = () async {
        chain.mine();
        chain.deepen();
        await v.tick();
      };
      await pay(a, aliceKey, {'kind': 'tip', 'to': b, 'n': 100, 'id': 'd' * 32, 'm': m1});
      expect(alarms, isEmpty);
      expect(v.stopped, isNull);
      expect(chain.balances[bob], whole(95));
    });

    test('M1: taken without saying so, the same transaction is sent again and nothing is paid twice', () async {
      sender.echo = false;
      await pay(a, aliceKey, {'kind': 'tip', 'to': b, 'n': 100, 'id': 'd' * 32, 'm': m1});
      await settle();
      expect(chain.balances[bob], whole(95));
      expect(chain.balances[treasury], whole(5));
      expect(sender.signs, 2, reason: 'one for the author, one for the fee, each once');
      expect(hold.owed, 0);
      expect(alarms, isEmpty);
    });

    test('M1: never taken, it waits on its one transaction and nothing else is signed, then is left for a person', () async {
      sender.takes = false;
      await pay(a, aliceKey, {'kind': 'tip', 'to': b, 'n': 100, 'id': 'd' * 32, 'm': m1});
      expect(sender.signs, 1, reason: 'the fee waits behind the open one');
      now = now.add(const Duration(hours: 2));
      await settle();
      expect(hold.stuck, 1);
      expect(chain.balances[bob] ?? BigInt.zero, BigInt.zero);
    });

    test('M2: nothing is paid out while Stardust is stopped', () async {
      stopped = true;
      await pay(a, aliceKey, {'kind': 'tip', 'to': b, 'n': 100, 'id': 'd' * 32, 'm': m1});
      expect(sender.signs, 0);
      expect(chain.balances[holdAddress], whole(100));
      stopped = false;
      await settle();
      expect(chain.balances[bob], whole(95));
    });

    test('L1: a reverted payout is tried again later each time, then left for a person', () async {
      await pay(a, aliceKey, {'kind': 'tip', 'to': c, 'n': 40, 'id': 'd' * 32, 'm': m1});
      // The hold wallet short of what it owes carol (taken from it on the side).
      chain.balances[holdAddress] = whole(1);
      wallets[c] = '0x00000000000000000000000000000000000000cc';
      await settle();
      expect(sender.signs, 2, reason: 'the fee, then carol\'s once: the retry waits a minute');
      for (final wait in [1, 10, 10]) {
        now = now.add(Duration(minutes: wait, seconds: 1));
        await settle();
      }
      expect(sender.signs, 4, reason: 'three tries at most');
      expect(hold.stuck, 1);
      expect(alarms, isEmpty);
    });

    test('L2: a payout written down and sent before a stop goes on after it; one half made is left for a person', () async {
      sender.echo = false;
      sender.takes = false;
      await pay(a, aliceKey, {'kind': 'tip', 'to': b, 'n': 100, 'id': 'd' * 32, 'm': m1});
      sender.takes = true;
      sender.echo = true;
      hold = makeHold();
      v = makeV2();
      await settle();
      expect(chain.balances[bob], whole(95));
      expect(chain.balances[treasury], whole(5));
      final f = File('${dir.path}/stardust_hold.json');
      final j = jsonDecode(f.readAsStringSync()) as Map;
      ((j['payouts'] as Map).values.first as Map)
        ..['state'] = 'sending'
        ..remove('raw');
      f.writeAsStringSync(jsonEncode(j));
      hold = makeHold();
      expect(hold.stuck, 1);
    });

    test('L3: a tip id paid twice is paid on twice and counted once; a payment the hold can\'t book is written down apart', () async {
      final keep = {'id': 'd' * 32, 'to': b, 'n': 10, 'm': m1, 'fromWallet': alice};
      chain.balances[holdAddress] = whole(20);
      hold.done(a, 'tip', 10, keep, toWallet: holdAddress);
      hold.done(a, 'tip', 10, keep, toWallet: holdAddress);
      await settle();
      expect(chain.balances[bob], whole(19), reason: '9.5 each, whole Stardust rounded at the fee');
      expect((hold.read(['stardust', 'tips'], {'id': 'd' * 32})!.$2['byId'] as Map).length, 1);
      File('${dir.path}/stardust_hold.json').writeAsStringSync('not json');
      hold = makeHold();
      hold.done(a, 'tip', 10, {...keep, 'id': 'e' * 32}, toWallet: holdAddress);
      expect(File('${dir.path}/stardust_hold_unbooked.jsonl').readAsStringSync(), contains('e' * 32));
      expect((hold.info()['hold'] as Map)['unbooked'], 1);
    });
  });

  // The second review, 2026-12-13.
  group('kept and told', () {
    test('N1: a payout that waited a month for a wallet lands without an alarm', () async {
      await pay(a, aliceKey, {'kind': 'tip', 'to': c, 'n': 40, 'id': 'd' * 32, 'm': m1});
      now = now.add(const Duration(days: 31));
      await settle();
      wallets[c] = '0x00000000000000000000000000000000000000cc';
      await settle();
      expect(chain.balances['0x00000000000000000000000000000000000000cc'], whole(38));
      expect(alarms, isEmpty);
      expect(v.stopped, isNull);
    });

    test('a save that fails writes what a stop would lose apart at once', () async {
      hold.setPrice(b, 50);
      await pay(a, aliceKey, {'kind': 'dm', 'to': b, 'n': 50, 'id': 'd' * 32});
      Directory('${dir.path}/stardust_hold.json.tmp').createSync();
      hold.settle(b, 'd' * 32, keep: false);
      final unbooked = File('${dir.path}/stardust_hold_unbooked.jsonl').readAsStringSync();
      expect(unbooked, contains('"unsaved":true'));
      expect(unbooked, contains('refund'));
      expect((hold.info()['hold'] as Map)['unsaved'], isTrue);
      await settle();
      expect(sender.signs, 0, reason: 'nothing paid out while it can\'t be written down');
      Directory('${dir.path}/stardust_hold.json.tmp').deleteSync();
      await settle();
      expect(chain.balances[alice], whole(2000));
    });

    test('the hold key can\'t be any other key the relay is given', () {
      final f = File('${dir.path}/hold.key')..writeAsStringSync(Eip712.hex0x(holdKey));
      final other = File('${dir.path}/other.key')..writeAsStringSync(Eip712.hex0x(List<int>.generate(32, (i) => i + 9)));
      final v2c = StardustV2Config(chainId: 10143, rpc: const ['http://127.0.0.1:1'], token: token, bridge: bridge, signerKey: signerKey, payerKey: payerKey, fromBlock: 1000);
      final env = {'GHOST_STARDUST_HOLD_KEY_FILE': f.path, 'GHOST_STARDUST_TREASURY': treasury, 'GHOST_APNS_KEY_FILE': '/nowhere'};
      expect(StardustHoldConfig.from({...env, 'GHOST_NAMES_REGISTRAR_KEY_FILE': other.path}, v2c), isNotNull);
      for (final name in ['GHOST_NAMES_REGISTRAR_KEY_FILE', 'GHOST_STARDUST_GUARDIAN_KEY_FILE', 'GHOST_RELAY_PROOFS_WATCHER_KEY_FILE']) {
        expect(StardustHoldConfig.from({...env, name: f.path}, v2c), isNull, reason: name);
      }
    });

    test('a payout left for a person: told it landed only where it did, told to retry it is sent afresh by the relay', () async {
      await pay(a, aliceKey, {'kind': 'tip', 'to': c, 'n': 40, 'id': 'd' * 32, 'm': m1});
      chain.balances[holdAddress] = whole(1);
      wallets[c] = '0x00000000000000000000000000000000000000cc';
      for (final wait in [0, 1, 10, 10]) {
        now = now.add(Duration(minutes: wait, seconds: 1));
        await settle();
      }
      expect(hold.stuck, 1);
      final key = (jsonDecode(File('${dir.path}/stardust_hold.json').readAsStringSync())['payouts'] as Map).values.firstWhere((p) => (p as Map)['state'] == 'stuck')['key'] as String;
      File('${dir.path}/stardust-hold-landed').writeAsStringSync('$key\n');
      await settle();
      expect(hold.stuck, 1, reason: 'the chain says it never landed');
      chain.balances[holdAddress] = whole(38);
      File('${dir.path}/stardust-hold-retry').writeAsStringSync('$key\n');
      await settle();
      expect(hold.stuck, 0);
      expect(chain.balances['0x00000000000000000000000000000000000000cc'], whole(38));
      expect(alarms, isEmpty);
      expect(File('${dir.path}/stardust-hold-retry').existsSync(), isFalse, reason: 'taken once');
    });
  });
}
