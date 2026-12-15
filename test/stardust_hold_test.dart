import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:ghost_relay/eip712.dart';
import 'package:ghost_relay/keccak.dart';
import 'package:ghost_relay/private_file.dart';
import 'package:ghost_relay/secp256k1.dart';
import 'package:ghost_relay/stardust_hold.dart';
import 'package:ghost_relay/stardust_hold_store.dart';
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
  int broadcasts = 0;
  Future<void> Function()? beforeBroadcast;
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
    broadcasts++;
    await beforeBroadcast?.call();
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

  StardustHold makeHold({
    Directory? recoveryDir,
    StardustHoldStore? store,
    void Function(String line)? log,
  }) => StardustHold(
    config: StardustHoldConfig(holdKey: holdKey, treasury: treasury, recoveryDir: recoveryDir?.path),
    chain: chain,
    sender: sender,
    paused: () => stopped,
    token: token,
    walletOf: (id) => wallets[id],
    holdsAName: (id) => id != 'f' * 32,
    usernameOf: (id) => id == a ? 'alice' : null,
    dataDir: dir,
    recoveryDir: recoveryDir,
    store: store,
    log: log,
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

  void blockStateFile() {
    final sf = File('${dir.path}/stardust_hold.json');
    if (sf.existsSync()) sf.deleteSync();
    Directory(sf.path).createSync();
  }

  void unblockStateFile() {
    final sd = Directory('${dir.path}/stardust_hold.json');
    if (sd.existsSync()) sd.deleteSync();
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
      blockStateFile();
      hold.settle(b, 'd' * 32, keep: false);
      final unbooked = File('${dir.path}/stardust_hold_unbooked.jsonl').readAsStringSync();
      expect(unbooked, contains('"unsaved":true'));
      expect(unbooked, contains('refund'));
      expect((hold.info()['hold'] as Map)['unsaved'], isTrue);
      await settle();
      expect(sender.signs, 0, reason: 'nothing paid out while it can\'t be written down');
      unblockStateFile();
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

  group('audit item 3: private emergency recovery and log hygiene', () {
    test('sensitive sentinel values never appear in logs across failures, stuck payouts, and half-sent reloads', () async {
      final logs = <String>[];
      const sentinelFrom = '11112222333344445555666677778888';
      const sentinelTo = '9999aaaabbbbccccddddeeeeffff0000';
      const sentinelTipId = 'deadbeefcafebabe1234567890abcdef';
      const sentinelDmId = '0123456789abcdefdeadbeefcafebabe';
      final sentinelMsgHash = 'fedcba9876543210' * 4;
      const sentinelWallet = '0x1234567890abcdef1234567890abcdef12345678';
      const sentinelCorrupt = 'SENTINEL_CORRUPT_PAYLOAD_SECRET';
      wallets[sentinelFrom] = sentinelWallet;
      wallets[sentinelTo] = bob;

      hold = makeHold(log: logs.add);
      hold.setPrice(sentinelTo, 77);
      chain.balances[holdAddress] = whole(777);

      // 1) Save failure on settle: recovery record written privately, never logged.
      hold.done(sentinelFrom, 'dm', 77, {'id': sentinelDmId, 'to': sentinelTo, 'n': 77, 'fromWallet': sentinelWallet}, toWallet: holdAddress);
      blockStateFile();
      hold.settle(sentinelTo, sentinelDmId, keep: false);
      await hold.tick();
      unblockStateFile();

      // 2) Stuck payout: logs payout key/tx/nonce only, never wallet or amount.
      sender.takes = false;
      await hold.tick();
      now = now.add(const Duration(hours: 2));
      await hold.tick();
      expect(hold.stuck, 1);

      // 3) Half-sent reload: logs payout key only, never wallet or amount.
      final sf = File('${dir.path}/stardust_hold.json');
      final j = jsonDecode(sf.readAsStringSync()) as Map;
      ((j['payouts'] as Map).values.first as Map)
        ..['state'] = 'sending'
        ..remove('raw');
      sf.writeAsStringSync(jsonEncode(j));
      hold = makeHold(log: logs.add);
      expect(hold.stuck, 1);

      // 4) Corrupt storage + unbooked payment: neither FormatException snippet nor payload is logged.
      sf.writeAsStringSync('{"broken": "$sentinelCorrupt"');
      hold = makeHold(log: logs.add);
      expect(hold.on, isFalse);
      hold.done(sentinelFrom, 'tip', 777, {'id': sentinelTipId, 'to': sentinelTo, 'n': 777, 'm': sentinelMsgHash, 'fromWallet': sentinelWallet}, toWallet: holdAddress);

      final allLogs = logs.join('\n').toLowerCase();
      for (final sentinel in [
        sentinelFrom,
        sentinelTo,
        sentinelTipId,
        sentinelDmId,
        sentinelMsgHash,
        sentinelWallet,
        sentinelCorrupt.toLowerCase(),
        '777000000000000000000',
        '77000000000000000000',
      ]) {
        expect(allLogs, isNot(contains(sentinel)), reason: 'log leaked sentinel $sentinel');
      }

      // Recovery file retains full reconciliation data with mode 0600 on POSIX.
      final unbookedFile = File('${dir.path}/stardust_hold_unbooked.jsonl');
      expect(unbookedFile.existsSync(), isTrue);
      final unbookedText = unbookedFile.readAsStringSync();
      expect(unbookedText, contains(sentinelDmId));
      expect(unbookedText, contains(sentinelTipId));
      expect(unbookedText, contains(sentinelWallet));
      if (!Platform.isWindows) {
        expect(FileStat.statSync(unbookedFile.path).mode & 0x1ff, 0x180, reason: 'emergency recovery file must be mode 0600');
      }
    });

    test('primary dataDir failure writes durable mode-0600 recovery copy to configured recoveryDir', () {
      final recoveryParent = Directory.systemTemp.createTempSync('stardust_hold_recovery');
      addTearDown(() => recoveryParent.deleteSync(recursive: true));
      final recoveryDir = Directory('${recoveryParent.path}/dedicated');
      final logs = <String>[];
      const sentinelTipId = 'abcdef0123456789abcdef0123456789';

      // Verify env var wiring in StardustHoldConfig.from.
      final keyFile = File('${dir.path}/hold.key')..writeAsStringSync(Eip712.hex0x(holdKey));
      final v2c = StardustV2Config(chainId: 10143, rpc: const ['http://127.0.0.1:1'], token: token, bridge: bridge, signerKey: signerKey, payerKey: payerKey, fromBlock: 1000);
      final cfg = StardustHoldConfig.from({
        'GHOST_STARDUST_HOLD_KEY_FILE': keyFile.path,
        'GHOST_STARDUST_TREASURY': treasury,
        'GHOST_STARDUST_HOLD_RECOVERY_DIR': recoveryDir.path,
      }, v2c);
      expect(cfg?.recoveryDir, recoveryDir.path);

      // Corrupt primary state and block primary unbooked journal so primary dataDir cannot receive recovery writes.
      File('${dir.path}/stardust_hold.json').writeAsStringSync('not json');
      Directory('${dir.path}/stardust_hold_unbooked.jsonl').createSync();

      hold = makeHold(recoveryDir: recoveryDir, log: logs.add);
      expect(hold.on, isFalse);
      hold.done(a, 'tip', 25, {'id': sentinelTipId, 'to': b, 'n': 25, 'm': m1, 'fromWallet': alice}, toWallet: holdAddress);

      final info = hold.info()['hold'] as Map;
      expect(info['unbooked'], 1);
      expect(info['recoveryFailed'], isNull, reason: 'secondary recoveryDir succeeded');
      final secondaryFile = File('${recoveryDir.path}/stardust_hold_unbooked.jsonl');
      expect(secondaryFile.existsSync(), isTrue);
      expect(secondaryFile.readAsStringSync(), contains(sentinelTipId));
      if (!Platform.isWindows) {
        expect(FileStat.statSync(secondaryFile.path).mode & 0x1ff, 0x180);
        expect(FileStat.statSync(recoveryDir.path).mode & 0x1ff, 0x1c0);
      }
      expect(logs.join('\n'), isNot(contains(sentinelTipId)));
      expect(logs.join('\n'), contains(secondaryFile.path));
    });

    test('primary dataDir failure without recoveryDir falls back to private 0700/0600 temp directory', () {
      final logs = <String>[];
      const sentinelTipId = 'fedcba0987654321fedcba0987654321';

      File('${dir.path}/stardust_hold.json').writeAsStringSync('not json');
      Directory('${dir.path}/stardust_hold_unbooked.jsonl').createSync();

      hold = makeHold(log: logs.add);
      addTearDown(() {
        final fb = hold.store.tempFallbackDir;
        if (fb != null && fb.existsSync()) fb.deleteSync(recursive: true);
      });
      hold.done(a, 'tip', 15, {'id': sentinelTipId, 'to': b, 'n': 15, 'm': m1, 'fromWallet': alice}, toWallet: holdAddress);

      final fb = hold.store.tempFallbackDir;
      expect(fb, isNotNull);
      final fallbackFile = File('${fb!.path}/stardust_hold_unbooked.jsonl');
      expect(fallbackFile.existsSync(), isTrue);
      expect(fallbackFile.readAsStringSync(), contains(sentinelTipId));
      if (!Platform.isWindows) {
        expect(FileStat.statSync(fb.path).mode & 0x1ff, 0x1c0);
        expect(FileStat.statSync(fallbackFile.path).mode & 0x1ff, 0x180);
      }
      // Kept, but only where a stop under PrivateTmp wipes it: not durable, so said to be failing (PR #2003's review).
      expect((hold.info()['hold'] as Map)['recoveryFailed'], isTrue);
      expect(logs.join('\n'), contains('not durable'));
      expect(logs.join('\n'), isNot(contains(sentinelTipId)));
      expect(logs.join('\n'), contains(fallbackFile.path));
    });

    test('emergency recovery channel failure is explicitly signaled, refuses non-private writes, and flushes on recovery', () async {
      final recoveryDir = Directory.systemTemp.createTempSync('stardust_hold_rec_fail');
      addTearDown(() => recoveryDir.deleteSync(recursive: true));
      if (!Platform.isWindows) {
        expect(Process.runSync('chmod', ['700', recoveryDir.path]).exitCode, 0);
      }
      final logs = <String>[];
      const sentinelTipId = '00112233445566778899aabbccddeeff';

      // Block BOTH primary and secondary emergency recovery targets.
      File('${dir.path}/stardust_hold.json').writeAsStringSync('not json');
      Directory('${dir.path}/stardust_hold_unbooked.jsonl').createSync();
      Directory('${recoveryDir.path}/stardust_hold_unbooked.jsonl').createSync();

      hold = makeHold(recoveryDir: recoveryDir, log: logs.add);
      hold.done(a, 'tip', 30, {'id': sentinelTipId, 'to': b, 'n': 30, 'm': m1, 'fromWallet': alice}, toWallet: holdAddress);

      final infoFailed = hold.info()['hold'] as Map;
      expect(infoFailed['recoveryFailed'], isTrue);
      expect(infoFailed['recoveryFailures'], 1);
      expect(logs.join('\n'), contains('CRITICAL'));
      expect(logs.join('\n'), isNot(contains(sentinelTipId)));

      // Unblock secondary recoveryDir: next tick flushes the queued record and clears recoveryFailed.
      Directory('${recoveryDir.path}/stardust_hold_unbooked.jsonl').deleteSync();
      await hold.tick();
      final infoRecovered = hold.info()['hold'] as Map;
      expect(infoRecovered['recoveryFailed'], isNull);
      expect(File('${recoveryDir.path}/stardust_hold_unbooked.jsonl').readAsStringSync(), contains(sentinelTipId));

      // Verify refusal to write sensitive recovery payload when chmod 0600 cannot be enforced.
      if (!Platform.isWindows) {
        final chmodDir = Directory.systemTemp.createTempSync('stardust_hold_chmod');
        addTearDown(() => chmodDir.deleteSync(recursive: true));
        final failingPrivate = PrivateFile(
          isWindowsOverride: false,
          restrictPosix: (_) => false,
          verifyPosix: (_) => false,
        );
        final store = StardustHoldStore(dataDir: chmodDir, recoveryDir: chmodDir, privateFile: failingPrivate);
        final res = store.writeRecoveryLine('{"secret":"$sentinelTipId"}');
        expect(res.saved, isFalse);
        expect(File('${chmodDir.path}/stardust_hold_unbooked.jsonl').existsSync(), isFalse);
      }
    });
  });

  group('audit item 6: split storage, indexing, expiry, and no redundant writes', () {
    test('signed transaction is durably persisted to disk BEFORE broadcast, and never broadcast on save failure', () async {
      var verifiedBeforeBroadcast = false;
      sender.beforeBroadcast = () async {
        final onDisk = jsonDecode(File('${dir.path}/stardust_hold.json').readAsStringSync()) as Map;
        final payouts = (onDisk['payouts'] as Map).values.cast<Map>().toList();
        expect(payouts.any((p) => p['state'] == 'sending' && p['tx'] != null && p['raw'] != null && p['nonce'] != null), isTrue);
        verifiedBeforeBroadcast = true;
      };

      await pay(a, aliceKey, {'kind': 'tip', 'to': b, 'n': 40, 'id': 'd' * 32, 'm': m1});
      expect(verifiedBeforeBroadcast, isTrue);

      // Now block state save right before signing a new payout: broadcast must NOT be called.
      sender.beforeBroadcast = null;
      final broadcastsBefore = sender.broadcasts;
      chain.balances[holdAddress] = whole(20);
      hold.done(a, 'tip', 20, {'id': 'e' * 32, 'to': b, 'n': 20, 'm': m1, 'fromWallet': alice}, toWallet: holdAddress);
      // Allow _done's unawaited tick to finish or block before signing: test deterministically by pausing first.
      await settle();

      stopped = true;
      chain.balances[holdAddress] = whole(20);
      hold.done(a, 'tip', 20, {'id': '1' * 32, 'to': b, 'n': 20, 'm': m1, 'fromWallet': alice}, toWallet: holdAddress);
      await hold.tick();
      final broadcastsWhilePaused = sender.broadcasts;
      blockStateFile();
      stopped = false;
      await hold.tick();
      expect(sender.broadcasts, broadcastsWhilePaused, reason: 'must never broadcast when save fails');
      expect((hold.info()['hold'] as Map)['unsaved'], isTrue);

      // Once disk recovers, the already-signed transaction is saved first and then broadcast once.
      unblockStateFile();
      await settle();
      expect(sender.broadcasts, greaterThan(broadcastsBefore));
      expect(alarms, isEmpty);
    });

    test('unchanged receipt polls (sent and sending) perform zero state writes', () async {
      // Create a tip and advance until the first payout is broadcast (state == sent) without mining.
      chain.balances[holdAddress] = whole(100);
      stopped = true;
      hold.done(a, 'tip', 100, {'id': 'd' * 32, 'to': b, 'n': 100, 'm': m1, 'fromWallet': alice}, toWallet: holdAddress);
      stopped = false;
      await hold.tick();
      expect(hold.owed, 2);

      // Block stardust_hold.json: any attempted state write would fail and set unsaved=true!
      final writesBefore = hold.store.stateWrites;
      blockStateFile();
      for (var i = 0; i < 5; i++) {
        await hold.tick();
      }
      expect(hold.store.stateWrites, writesBefore, reason: 'unchanged sent polls must not write state');
      expect((hold.info()['hold'] as Map)['unsaved'], isNull);
      unblockStateFile();

      // Now mine so receipt == 1: real transition writes state cleanly.
      chain.mine();
      await hold.tick();
      expect(hold.store.stateWrites, greaterThan(writesBefore));
      expect(hold.owed, 0);

      // Also verify unchanged sending poll (RPC rejects, not stuck yet) performs zero extra writes.
      sender.takes = false;
      chain.balances[holdAddress] = whole(100);
      stopped = true;
      hold.done(a, 'tip', 100, {'id': 'e' * 32, 'to': b, 'n': 100, 'm': m1, 'fromWallet': alice}, toWallet: holdAddress);
      stopped = false;
      await hold.tick(); // signs and saves once as sending, broadcast returns false
      final sendingWrites = hold.store.stateWrites;
      blockStateFile();
      for (var i = 0; i < 3; i++) {
        await hold.tick();
      }
      expect(hold.store.stateWrites, sendingWrites, reason: 'unchanged sending polls must not write state');
      expect((hold.info()['hold'] as Map)['unsaved'], isNull);
      unblockStateFile();
    });

    test('setPrice writes only prices file, skips no-op writes, and overrides legacy prices cleanly', () {
      // Seed legacy single-file archive with tips and prices.
      File('${dir.path}/stardust_hold.json').writeAsStringSync(jsonEncode({
        'tips': [
          {'id': 'd' * 32, 'from': a, 'to': b, 'n': 10, 'm': m1, 'at': now.millisecondsSinceEpoch},
        ],
        'prices': {b: 50},
      }));
      hold = makeHold();
      expect(hold.priceOf(b), 50);

      final stateBefore = hold.store.stateWrites;
      final tipsBefore = hold.store.tipWrites;
      final pricesBefore = hold.store.priceWrites;

      // No-op price set performs zero writes.
      expect(hold.setPrice(b, 50), isNull);
      expect(hold.store.priceWrites, pricesBefore);
      expect(hold.store.stateWrites, stateBefore);

      // Updating price writes ONLY stardust_hold_prices.json, never stardust_hold.json or tips.
      expect(hold.setPrice(b, 75), isNull);
      expect(hold.store.priceWrites, pricesBefore + 1);
      expect(hold.store.stateWrites, stateBefore);
      expect(hold.store.tipWrites, tipsBefore);

      // Reload picks up updated price and still sees legacy tip.
      hold = makeHold();
      expect(hold.priceOf(b), 75);
      expect(hold.tipsById(['d' * 32]).length, 1);

      // Clearing price back to 0 must NOT be resurrected by stale legacy prices in stardust_hold.json.
      expect(hold.setPrice(b, 0), isNull);
      hold = makeHold();
      expect(hold.priceOf(b), 0);
    });

    test('expiration is filtered on load and durably persisted on tick (tips, ended DMs, done payouts, even when paused)', () async {
      // 1) Legacy expired tip (366 days old) filtered immediately on load and purged from disk on tick.
      final oldTipId = 'c' * 32;
      final freshTipId = 'e' * 32;
      final oldTs = now.subtract(const Duration(days: 366)).millisecondsSinceEpoch;
      File('${dir.path}/stardust_hold.json').writeAsStringSync(jsonEncode({
        'tips': [
          {'id': oldTipId, 'from': a, 'to': b, 'n': 2, 'm': m1, 'at': oldTs},
          {'id': freshTipId, 'from': a, 'to': b, 'n': 5, 'm': m1, 'at': now.millisecondsSinceEpoch},
        ],
      }));
      hold = makeHold();
      v = makeV2();
      expect(hold.tipsById([oldTipId]), isEmpty, reason: 'expired tip filtered on load');
      expect(hold.tipsById([freshTipId]).keys, [freshTipId]);

      stopped = true;
      await hold.tick();
      expect(File('${dir.path}/stardust_hold.json').readAsStringSync(), isNot(contains(oldTipId)));
      expect(File('${dir.path}/stardust_hold_tips.jsonl').readAsStringSync(), isNot(contains(oldTipId)));
      expect(File('${dir.path}/stardust_hold_tips.jsonl').readAsStringSync(), contains(freshTipId));

      // 2) Fresh tip + settled DM + done payout expire after retention windows and stay gone across reload.
      stopped = false;
      hold.setPrice(b, 50);
      await pay(a, aliceKey, {'kind': 'dm', 'to': b, 'n': 50, 'id': '1' * 32});
      hold.settle(b, '1' * 32, keep: false);
      await settle();
      expect(hold.dmOf(a, '1' * 32)!['state'], 'refunded');

      // Advance 31 days: ended DM and done payout expire on tick and stay gone after reload.
      now = now.add(const Duration(days: 31));
      await hold.tick();
      expect(hold.dmOf(a, '1' * 32), isNull);
      final stateAfter31 = jsonDecode(File('${dir.path}/stardust_hold.json').readAsStringSync()) as Map;
      expect((stateAfter31['dms'] as Map), isEmpty);
      expect((stateAfter31['payouts'] as Map), isEmpty);
      hold = makeHold();
      expect(hold.dmOf(a, '1' * 32), isNull);

      // Advance another 336 days (total 367 days): fresh tip expires and is compacted from disk.
      now = now.add(const Duration(days: 336));
      await hold.tick();
      expect(hold.tipsById([freshTipId]), isEmpty);
      expect(File('${dir.path}/stardust_hold_tips.jsonl').readAsStringSync(), isNot(contains(freshTipId)));
      hold = makeHold();
      expect(hold.tipsById([freshTipId]), isEmpty);
    });

    test('crash and restart between every payout transition preserves monetary safety and avoids double pay', () async {
      // Phase 1: tip finalized while paused -> payout waiting on disk.
      stopped = true;
      await pay(a, aliceKey, {'kind': 'tip', 'to': b, 'n': 100, 'id': 'd' * 32, 'm': m1});
      expect(hold.owed, 2);

      // Restart after waiting.
      hold = makeHold();
      v = makeV2();
      expect(hold.owed, 2);
      expect(hold.tipsById(['d' * 32]).length, 1);

      // Phase 2: unpause with RPC rejecting -> signs first payout, saves as sending, does not advance.
      stopped = false;
      sender.takes = false;
      await hold.tick();
      expect(sender.signs, 1);

      // Restart while sending (not yet taken by RPC).
      hold = makeHold();
      v = makeV2();
      sender.takes = true;
      await hold.tick(); // broadcasts same tx -> sent, then signs and broadcasts second payout -> sent
      expect(sender.signs, 2, reason: 'first payout reused signed tx; second signed once');

      // Restart while sent (unmined).
      hold = makeHold();
      v = makeV2();
      await hold.tick(); // receipt still null
      expect(hold.owed, 2);

      // Mine and deepen -> tick marks done, watcher sees both payouts as paid.
      chain.mine();
      chain.deepen();
      await v.tick();
      await hold.tick();
      expect(hold.owed, 0);
      expect(alarms, isEmpty);

      // Restart after done: nothing re-sent, balances exact.
      hold = makeHold();
      v = makeV2();
      await settle();
      expect(sender.signs, 2);
      expect(chain.balances[bob], whole(95));
      expect(chain.balances[treasury], whole(5));
      expect(alarms, isEmpty);
    });
  });

  group('recoverable tip outbox, JSONL tail recovery, and private file hardening', () {
    test('interruption between state save and tip append resumes idempotently on load and drops outbox lazily', () async {
      final tipId = 'd' * 32;
      final logs = <String>[];
      var failTips = true;
      final store = StardustHoldStore(
        dataDir: dir,
        beforeWrite: (op, target) {
          if (failTips && (op == 'appendTip' || op == 'rewriteTips')) {
            throw FileSystemException('Simulated crash before tips append', target.path);
          }
        },
      );

      stopped = true;
      hold = makeHold(store: store, log: logs.add);
      chain.balances[holdAddress] = whole(100);
      hold.done(a, 'tip', 100, {'id': tipId, 'to': b, 'n': 100, 'm': m1, 'fromWallet': alice}, toWallet: holdAddress);

      // State snapshot committed both payouts and the pendingTips outbox; tips log was not written yet.
      final stateOnDisk = jsonDecode(File('${dir.path}/stardust_hold.json').readAsStringSync()) as Map;
      expect((stateOnDisk['payouts'] as Map).length, 2);
      expect((stateOnDisk['pendingTips'] as List).single['id'], tipId);
      expect(File('${dir.path}/stardust_hold_tips.jsonl').existsSync(), isFalse);
      expect(logs.join('\n'), isNot(contains(tipId)));

      // Simulate restart: load() resumes outbox immediately (1 tip append), without eagerly rewriting state.
      failTips = false;
      hold = makeHold(log: logs.add);
      v = makeV2();
      expect(hold.store.tipWrites, 1);
      expect(hold.store.stateWrites, 0, reason: 'pendingTips is dropped lazily on the next snapshot');
      expect(hold.tipsById([tipId]).keys, [tipId]);
      expect(hold.owed, 2);
      final linesAfterFirstLoad = File('${dir.path}/stardust_hold_tips.jsonl').readAsLinesSync();
      expect(linesAfterFirstLoad.length, 1);
      expect(linesAfterFirstLoad.single, contains(tipId));

      // Second restart while stardust_hold.json still carries pendingTips: append is idempotent (zero writes).
      hold = makeHold(log: logs.add);
      v = makeV2();
      expect(hold.store.tipWrites, 0, reason: 'already published in tips log: must not duplicate');
      expect(File('${dir.path}/stardust_hold_tips.jsonl').readAsLinesSync().length, 1);

      // Next natural state snapshot (payouts landing) lazily strips pendingTips from stardust_hold.json.
      stopped = false;
      await settle();
      expect(chain.balances[bob], whole(95));
      expect(chain.balances[treasury], whole(5));
      final stateAfterSettle = jsonDecode(File('${dir.path}/stardust_hold.json').readAsStringSync()) as Map;
      expect(stateAfterSettle.containsKey('pendingTips'), isFalse);
      expect(alarms, isEmpty);
    });

    test('state save failure never publishes orphan tip receipt, preserves payload privately, and recovers on tick', () async {
      const sentinelFrom = '11112222333344445555666677778888';
      const sentinelTo = '9999aaaabbbbccccddddeeeeffff0000';
      const sentinelTipId = 'abcdef0123456789abcdef0123456789';
      final sentinelMsgHash = '0123456789abcdef' * 4;
      wallets[sentinelFrom] = alice;
      wallets[sentinelTo] = bob;

      final logs = <String>[];
      var blockState = true;
      final store = StardustHoldStore(
        dataDir: dir,
        beforeWrite: (op, target) {
          if (blockState && op == 'state') {
            throw FileSystemException('Simulated state write failure', target.path);
          }
        },
      );
      hold = makeHold(store: store, log: logs.add);
      v = makeV2();
      chain.balances[holdAddress] = whole(60);

      hold.done(
        sentinelFrom,
        'tip',
        60,
        {'id': sentinelTipId, 'to': sentinelTo, 'n': 60, 'm': sentinelMsgHash, 'fromWallet': alice},
        toWallet: holdAddress,
      );
      await hold.tick();

      // No receipt may land in stardust_hold_tips.jsonl while state (with payouts) failed to persist.
      expect(File('${dir.path}/stardust_hold_tips.jsonl').existsSync(), isFalse);
      expect((hold.info()['hold'] as Map)['unsaved'], isTrue);
      expect(sender.broadcasts, 0);

      // Emergency recovery journal holds the unsaved state including pendingTips; logs leak zero sentinels.
      final recoveryText = File('${dir.path}/stardust_hold_unbooked.jsonl').readAsStringSync();
      expect(recoveryText, contains(sentinelTipId));
      expect(recoveryText, contains('pendingTips'));
      final logText = logs.join('\n').toLowerCase();
      for (final s in [sentinelFrom, sentinelTo, sentinelTipId, sentinelMsgHash, alice.toLowerCase()]) {
        expect(logText, isNot(contains(s)), reason: 'log leaked $s');
      }

      // Unblock state save: tick commits state first, then publishes tip receipt and completes payouts.
      blockState = false;
      await settle();
      expect((hold.info()['hold'] as Map)['unsaved'], isNull);
      expect(File('${dir.path}/stardust_hold_tips.jsonl').readAsStringSync(), contains(sentinelTipId));
      expect(chain.balances[bob], whole(57));
      expect(chain.balances[treasury], whole(3));
      expect(alarms, isEmpty);
    });

    test('tips append failure keeps outbox durable across payout saves and recovers via tick', () async {
      final tipId = 'e' * 32;
      final logs = <String>[];
      var blockTips = true;
      final store = StardustHoldStore(
        dataDir: dir,
        beforeWrite: (op, target) {
          if (blockTips && (op == 'appendTip' || op == 'rewriteTips')) {
            throw FileSystemException('Simulated tips write failure', target.path);
          }
        },
      );
      hold = makeHold(store: store, log: logs.add);
      v = makeV2();
      chain.balances[holdAddress] = whole(100);

      hold.done(a, 'tip', 100, {'id': tipId, 'to': b, 'n': 100, 'm': m1, 'fromWallet': alice}, toWallet: holdAddress);
      await settle();

      // Payouts landed and saved multiple snapshots, yet pendingTips stays in stardust_hold.json until published.
      expect(chain.balances[bob], whole(95));
      expect(File('${dir.path}/stardust_hold_tips.jsonl').existsSync(), isFalse);
      final stateWhileBlocked = jsonDecode(File('${dir.path}/stardust_hold.json').readAsStringSync()) as Map;
      expect((stateWhileBlocked['pendingTips'] as List).single['id'], tipId);
      expect(logs.join('\n'), isNot(contains(tipId)));

      // Unblock tips file: next tick flushes durably via atomic rewrite; subsequent restart sees zero pending.
      blockTips = false;
      await hold.tick();
      expect(File('${dir.path}/stardust_hold_tips.jsonl').readAsStringSync(), contains(tipId));
      hold = makeHold(log: logs.add);
      expect(hold.store.tipWrites, 0);
      expect(hold.tipsById([tipId]).keys, [tipId]);
    });

    test('legacy single-file archive with new tip never writes orphan receipt when state save fails', () async {
      final legacyTipId = 'c' * 32;
      final newTipId = 'd' * 32;
      File('${dir.path}/stardust_hold.json').writeAsStringSync(jsonEncode({
        'tips': [
          {'id': legacyTipId, 'from': a, 'to': b, 'n': 10, 'm': m1, 'at': now.millisecondsSinceEpoch},
        ],
        'prices': {b: 40},
      }));

      var blockState = true;
      final store = StardustHoldStore(
        dataDir: dir,
        beforeWrite: (op, target) {
          if (blockState && op == 'state') {
            throw FileSystemException('Simulated state write failure', target.path);
          }
        },
      );
      hold = makeHold(store: store);
      v = makeV2();
      chain.balances[holdAddress] = whole(20);
      hold.done(a, 'tip', 20, {'id': newTipId, 'to': b, 'n': 20, 'm': m1, 'fromWallet': alice}, toWallet: holdAddress);
      await hold.tick();
      expect(File('${dir.path}/stardust_hold_tips.jsonl').existsSync(), isFalse);

      blockState = false;
      await settle();
      final tipsText = File('${dir.path}/stardust_hold_tips.jsonl').readAsStringSync();
      expect(tipsText, contains(legacyTipId));
      expect(tipsText, contains(newTipId));
      expect(hold.priceOf(b), 40);
      expect(chain.balances[bob], whole(19));
    });

    test('crash-truncated JSONL tail recovers cleanly while interior or non-prefix corruption fails closed', () {
      final tip1 = {'id': '1' * 32, 'from': a, 'to': b, 'n': 10, 'm': m1, 'at': now.millisecondsSinceEpoch};
      final tip2 = {'id': '2' * 32, 'from': a, 'to': b, 'n': 20, 'm': m1, 'at': now.millisecondsSinceEpoch};

      // 1) Truncated JSON prefix at EOF + matching pendingTip in state: recovers both and repairs tips file.
      File('${dir.path}/stardust_hold.json').writeAsStringSync(jsonEncode({
        'dms': {},
        'payouts': {},
        'pendingTips': [tip2],
      }));
      File('${dir.path}/stardust_hold_tips.jsonl').writeAsStringSync('${jsonEncode(tip1)}\n{"id":"${'2' * 32}","from":"aa');

      hold = makeHold();
      expect(hold.on, isTrue);
      expect(hold.tipsById(['1' * 32, '2' * 32]).keys.toSet(), {'1' * 32, '2' * 32});
      final repaired = File('${dir.path}/stardust_hold_tips.jsonl').readAsStringSync();
      expect(repaired.endsWith('\n'), isTrue);
      expect(repaired.trim().split('\n').length, 2);

      // 2) Truncated UTF-8 / NUL tail at EOF without pendingTip: recovers valid lines and repairs tail.
      final validBytes = utf8.encode('${jsonEncode(tip1)}\n');
      final truncUtf8 = [...validBytes, ...utf8.encode('{"id":"'), 0xe2, 0x82, 0x00, 0x00];
      File('${dir.path}/stardust_hold_tips.jsonl').writeAsBytesSync(truncUtf8);
      File('${dir.path}/stardust_hold.json').writeAsStringSync(jsonEncode({'dms': {}, 'payouts': {}}));
      hold = makeHold();
      expect(hold.on, isTrue);
      expect(hold.tipsById(['1' * 32]).keys, ['1' * 32]);
      expect(File('${dir.path}/stardust_hold_tips.jsonl').readAsStringSync(), '${jsonEncode(tip1)}\n');

      // 3) Interior corruption (newline-terminated corrupt line): MUST fail closed and leak zero sentinel data.
      final logs = <String>[];
      const corruptSentinel = 'INTERIOR_SECRET_PAYLOAD_999';
      File('${dir.path}/stardust_hold_tips.jsonl').writeAsStringSync(
        '${jsonEncode(tip1)}\n{"broken":"$corruptSentinel"\n${jsonEncode(tip2)}\n',
      );
      hold = makeHold(log: logs.add);
      expect(hold.on, isFalse, reason: 'interior JSONL corruption must fail closed');
      expect(logs.join('\n'), isNot(contains(corruptSentinel)));

      // 4) Non-prefix garbage at EOF without newline (e.g. "not json" or syntax error "{bad"): MUST fail closed.
      File('${dir.path}/stardust_hold_tips.jsonl').writeAsStringSync('${jsonEncode(tip1)}\nnot json');
      hold = makeHold(log: logs.add);
      expect(hold.on, isFalse, reason: 'non-prefix trailing garbage must fail closed');

      File('${dir.path}/stardust_hold_tips.jsonl').writeAsStringSync('${jsonEncode(tip1)}\n{"id":@@@');
      hold = makeHold(log: logs.add);
      expect(hold.on, isFalse, reason: 'mid-line syntax corruption at EOF must fail closed');
    });

    test('POSIX exact 0600/0700 checks catch 0610/0710, never chmod pre-existing dirs, and refuse symlinks', () {
      if (Platform.isWindows) return markTestSkipped('POSIX mode bits and symlinks test');

      // 1) Existing file with 0610 (g+x, which buggy 0x77 mask missed!) or 0700 (u+x) must be tightened to 0600,
      //    and refused when restrictPosix fails (zero bytes appended).
      final tipsPath = '${dir.path}/stardust_hold_tips.jsonl';
      File(tipsPath).writeAsStringSync('{"id":"${'1' * 32}","at":1}\n');
      expect(Process.runSync('chmod', ['610', tipsPath]).exitCode, 0);
      expect(FileStat.statSync(tipsPath).mode & 0x1ff, 0x188);

      final denyRestrict = StardustHoldStore(
        dataDir: dir,
        privateFile: PrivateFile(isWindowsOverride: false, restrictPosix: (_) => false),
      );
      expect(
        () => denyRestrict.appendTip({'id': '2' * 32, 'at': 2}),
        throwsA(isA<PrivateFileException>()),
        reason: '0610 (g+x) must NOT pass owner-only check',
      );
      expect(File(tipsPath).readAsLinesSync().length, 1, reason: 'no bytes appended when mode 0600 cannot be enforced');

      // With default PrivateFile.system, 0610 is fixed to exact 0600 before appending.
      final realStore = StardustHoldStore(dataDir: dir);
      realStore.appendTip({'id': '2' * 32, 'at': 2});
      expect(FileStat.statSync(tipsPath).mode & 0x1ff, 0x180);
      expect(File(tipsPath).readAsLinesSync().length, 2);

      // 0700 on a regular file is also non-0600 and gets tightened to exact 0600.
      expect(Process.runSync('chmod', ['700', tipsPath]).exitCode, 0);
      realStore.appendTip({'id': '3' * 32, 'at': 3});
      expect(FileStat.statSync(tipsPath).mode & 0x1ff, 0x180);

      // 2) Pre-existing generic directory (0755 or 0710) MUST NOT be chmod'd and MUST be refused as recoveryDir.
      final preExisting0755 = Directory.systemTemp.createTempSync('stardust_pre_0755_');
      final preExisting0710 = Directory.systemTemp.createTempSync('stardust_pre_0710_');
      addTearDown(() {
        if (preExisting0755.existsSync()) preExisting0755.deleteSync(recursive: true);
        if (preExisting0710.existsSync()) preExisting0710.deleteSync(recursive: true);
      });
      expect(Process.runSync('chmod', ['755', preExisting0755.path]).exitCode, 0);
      expect(Process.runSync('chmod', ['710', preExisting0710.path]).exitCode, 0);

      for (final (recDir, expectedMode) in [(preExisting0755, 0x1ed), (preExisting0710, 0x1c8)]) {
        final s = StardustHoldStore(recoveryDir: recDir);
        final res = s.writeRecoveryLine('{"secret":"nope"}');
        expect(res.saved, isFalse, reason: 'pre-existing non-0700 recoveryDir must be refused');
        expect(FileStat.statSync(recDir.path).mode & 0x1ff, expectedMode, reason: 'must NOT mutate pre-existing dir mode');
        expect(File('${recDir.path}/stardust_hold_unbooked.jsonl').existsSync(), isFalse);
      }

      // 3) Non-existent recoveryDir under a 0755 parent is created as exact 0700 without touching parent mode.
      final newRecoveryDir = Directory('${preExisting0755.path}/dedicated-recovery');
      final newDirStore = StardustHoldStore(recoveryDir: newRecoveryDir);
      final newRes = newDirStore.writeRecoveryLine('{"ok":true}');
      expect(newRes.saved, isTrue);
      expect(FileStat.statSync(newRecoveryDir.path).mode & 0x1ff, 0x1c0);
      expect(FileStat.statSync(preExisting0755.path).mode & 0x1ff, 0x1ed, reason: 'parent dir mode untouched');
      expect(FileStat.statSync('${newRecoveryDir.path}/stardust_hold_unbooked.jsonl').mode & 0x1ff, 0x180);

      // 4) Symlink refusal on atomic write, append, recoveryDir, and load (never follows or modifies target).
      final outside = File('${dir.path}/outside.txt')..writeAsStringSync('untouched');
      final symDir = Directory.systemTemp.createTempSync('stardust_sym_');
      addTearDown(() => symDir.deleteSync(recursive: true));
      Link('${symDir.path}/stardust_hold.json').createSync(outside.path);
      Link('${symDir.path}/stardust_hold_tips.jsonl').createSync(outside.path);
      Link('${symDir.path}/stardust_hold_unbooked.jsonl').createSync(outside.path);
      final symStore = StardustHoldStore(dataDir: symDir, recoveryDir: symDir);
      expect(() => symStore.saveState(dms: const {}, payouts: const {}), throwsA(isA<FileSystemException>()));
      expect(() => symStore.appendTip({'id': '4' * 32, 'at': 4}), throwsA(isA<FileSystemException>()));
      expect(symStore.writeRecoveryLine('{"x":1}').saved, isFalse);
      expect(() => symStore.load(), throwsA(isA<FileSystemException>()));
      expect(outside.readAsStringSync(), 'untouched');

      // A data folder that is itself a link (kept on another volume) is followed once, as 0.13.71 did: tips and paid
      // DMs still work there (PR #2003's review), and the files in it are still refused where they are links (above).
      final realData = Directory('${symDir.path}/real-data')..createSync();
      final symDataLink = Link('${symDir.path}/data-link')..createSync(realData.path);
      final symDataStore = StardustHoldStore(dataDir: Directory(symDataLink.path));
      symDataStore.saveState(dms: const {}, payouts: const {});
      expect(File('${realData.path}/stardust_hold.json').existsSync(), isTrue);
      expect(() => symDataStore.load(), returnsNormally);

      final symRecoveryLink = Link('${symDir.path}/rec-link')..createSync(newRecoveryDir.path);
      final symRecStore = StardustHoldStore(recoveryDir: Directory(symRecoveryLink.path));
      expect(symRecStore.writeRecoveryLine('{"x":2}').saved, isFalse);
    });

    test('Windows ACL protection is enforced on atomic writes, new and existing appends, and dirs with no false success', () {
      final winDir = Directory.systemTemp.createTempSync('stardust_win_');
      addTearDown(() => winDir.deleteSync(recursive: true));

      // 1) Default Windows path without hooks must NEVER return false success when icacls cannot run (e.g. on Linux).
      if (!Platform.isWindows) {
        final noHookWin = StardustHoldStore(
          dataDir: winDir,
          recoveryDir: Directory('${winDir.path}/rec'),
          privateFile: const PrivateFile(isWindowsOverride: true),
        );
        expect(() => noHookWin.saveState(dms: const {}, payouts: const {}), throwsA(isA<PrivateFileException>()));
        expect(() => noHookWin.appendTip({'id': '1' * 32, 'at': 1}), throwsA(isA<PrivateFileException>()));
        expect(noHookWin.writeRecoveryLine('{"k":"v"}').saved, isFalse);
        expect(File('${winDir.path}/stardust_hold.json').existsSync(), isFalse);
        expect(File('${winDir.path}/stardust_hold_tips.jsonl').existsSync(), isFalse);
        expect(Directory('${winDir.path}/rec').existsSync(), isFalse);
      }

      // 2) Simulated Windows ACL hooks: both initial creation and subsequent appends enforce & verify ACLs.
      var restrictCalls = 0;
      var verifyCalls = 0;
      var allowAcl = true;
      final winPrivate = PrivateFile(
        isWindowsOverride: true,
        restrictWindowsAcl: (_) {
          restrictCalls++;
          return allowAcl;
        },
        verifyWindowsAcl: (_) {
          verifyCalls++;
          return allowAcl;
        },
      );
      final winRecDir = Directory('${winDir.path}/win-rec');
      final winStore = StardustHoldStore(dataDir: winDir, recoveryDir: winRecDir, privateFile: winPrivate);

      // Atomic state write + initial tip append + existing-file tip append + recovery dir creation & append.
      winStore.saveState(dms: const {}, payouts: const {});
      winStore.appendTip({'id': '1' * 32, 'at': 1});
      final restrictBeforeSecondAppend = restrictCalls;
      final verifyBeforeSecondAppend = verifyCalls;
      winStore.appendTip({'id': '2' * 32, 'at': 2});
      expect(restrictCalls, greaterThan(restrictBeforeSecondAppend), reason: 'existing-file Windows append must enforce ACL');
      expect(verifyCalls, greaterThan(verifyBeforeSecondAppend), reason: 'existing-file Windows append must verify ACL');
      expect(File('${winDir.path}/stardust_hold_tips.jsonl').readAsLinesSync().length, 2);

      final recOk = winStore.writeRecoveryLine('{"r":1}');
      expect(recOk.saved, isTrue);
      expect(recOk.targets.length, 2);

      // Failing Windows ACL on existing file append must throw and append zero bytes.
      allowAcl = false;
      expect(() => winStore.appendTip({'id': '3' * 32, 'at': 3}), throwsA(isA<PrivateFileException>()));
      expect(File('${winDir.path}/stardust_hold_tips.jsonl').readAsLinesSync().length, 2);
      expect(winStore.writeRecoveryLine('{"r":2}').saved, isFalse);
    });
  });
}
