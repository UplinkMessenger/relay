import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:ghost_relay/eip712.dart';
import 'package:ghost_relay/handles.dart';
import 'package:ghost_relay/hub.dart';
import 'package:ghost_relay/keccak.dart';
import 'package:ghost_relay/p256.dart';
import 'package:ghost_relay/premium_checkout.dart';
import 'package:ghost_relay/premium_names.dart';
import 'package:ghost_relay/secp256k1.dart';
import 'package:test/test.dart';

const _helper = '0x5555555555555555555555555555555555555555';
final _batch = (helper: _helper, codeHash: Eip712.hex0x(keccak256([0x60, 0])));
const _pair = [
  {'name': 'maya', 'recipient': _buyer},
  {'name': 'mira', 'recipient': _other},
];
const _collectibles = '0x1111111111111111111111111111111111111111';
const _directory = '0x2222222222222222222222222222222222222222';
const _buyer = '0x3333333333333333333333333333333333333333';
const _other = '0x4444444444444444444444444444444444444444';
const _usdc = '0x754704bc059f8c67012fed69bc8a327a5aafb603';
const _issuer = '0x7e5f4552091a69125d5dfcb7b8c2659029395bdf';
const _now = 1800000000;
const _duration = 90 * 86400;
const _nameKey =
    'b30b81b0bb3522ee1244ccc04d1181121d5027961ca7c6bc0c72e81856a2c7aa';
const _id = '5baff89de7de5c1d7b6193a1567ceeeb';

// Fixed test vectors from Foundry cast abi-encode + cast keccak, independent
// of the relay implementation. Domain Uplink Collectibles v1, chain 143,
// name maya, native 1 MON, nonce 7, deadline 1800000600. HolderMint adds
// the bytes16 Uplink id above, left-aligned and right-padded.
const _mint =
    'ee0923257edb63676b08a75393a31aada79d086cc664d9f26abb0222f2dd9c74';
const _holderMint =
    'da77d82779ff18ee814b4495948198f897ea2ce91e05146df918c9a81ba806bf';
final _one = [...List.filled(31, 0), 1];
final _key = P256.publicOf(_one);
final _secondKey = P256.publicOf([...List.filled(31, 0), 2]);
String _word(int n) => n.toRadixString(16).padLeft(64, '0');
String _addr(String v) => v.substring(2).padLeft(64, '0');
String _quantity(int value) => '0x${value.toRadixString(16)}';
String _selector(String method) =>
    Eip712.hex0x(keccak256(utf8.encode(method))).substring(0, 10);
String _record(String id, List<int> key) =>
    _word(96) +
    id.padRight(64, '0') +
    _word(1) +
    _word(33) +
    Eip712.hex0x(key).substring(2).padRight(128, '0');

/// Independent RPC responses. No real key material, endpoints or transactions.
/// Record the entire request list for pin and ABI checks outside issue()'s
/// fail-closed exception handler.
class _Fixture {
  _Fixture({
    this.batch = false,
    this.secondary = false,
    this.legacy = false,
    this.duringPriority = false,
    this.fault,
  });
  final bool batch, legacy, duringPriority, secondary;
  final String? fault;
  int time = _now, lag = 0;
  int get end => duringPriority ? _now + 86400 : _now - 86400;
  int get start => end - _duration;
  DateTime now() =>
      DateTime.fromMillisecondsSinceEpoch(time * 1000, isUtc: true);
  late final Handles handles;
  late final PremiumNames registry;
  late final PremiumCheckout checkout;
  late final int expires;
  final calls = <({String node, String to, String data, Object? at})>[];
  Completer<void>? pause;
  final waiting = Completer<void>();
  String? holder;
  String lookup = _word(0) * 8;

  Future<void> init() async {
    if (legacy) time = start - 1;
    handles = Handles(
      config: HandlesConfig(
        collectibles: true,
        secondaryClaims: secondary,
        taggedNames: true,
        registrationStart: start * 1000,
      ),
      now: now,
    )..load();
    // Claim at an earlier instant on the fixture clock, then enter the live
    // registration interval before requesting a ten-minute hold.
    addTearDown(handles.save);
    handles.came(_id, (_) {}, key: _key);
    if (legacy) {
      late Map reply;
      await handles.said(_id, {
        'dir': 'claim',
        'name': 'maya',
      }, (answer) => reply = answer);
      expect(reply['ok'], true);
      time = _now;
    }
    registry = PremiumNames(
      PremiumDeployment.from({
        'GHOST_COLLECTIBLE_CONTRACT': _collectibles,
        'GHOST_COLLECTIBLE_DIRECTORY': _directory,
        'GHOST_COLLECTIBLE_FROM_BLOCK': '700',
        'GHOST_COLLECTIBLE_RPC': 'https://a.invalid,https://b.invalid',
      })!,
      now: now,
      post: post,
    );
    addTearDown(registry.stop);
    checkout = PremiumCheckout(
      handles,
      registry,
      _one,
      now: now,
      batch: batch ? _batch : null,
    );
    expect(checkout.address, _issuer);
    handles
      ..premiumNames = registry
      ..premiumCheckout = checkout.issue;
    if (batch) {
      handles.premiumBatch = checkout.issueBatch;
      return;
    }
    final hold = handles.collectible(_id, 'fixture', 'maya', 'reserve');
    expect(hold['status'], 'held');
    expires = hold['expires'] as int;
  }

  Future<Map<String, Object?>> sendBatch({
    String payer = _buyer,
    List items = _pair,
  }) async {
    late Map<String, Object?> answer;
    await handles.said(_id, {
      'dir': 'premiumBatch',
      'expectedHelper': _helper,
      'payer': payer,
      'items': items,
    }, (reply) => answer = reply);
    return answer;
  }

  Map<String, Object> get request => {
    'name': 'maya',
    'buyer': _buyer,
    'expires': expires,
  };
  Future<Map<String, Object?>> issue([Map extra = const {}]) =>
      checkout.issue(_id, {...request, ...extra});
  Future<Map<String, Object?>> send() async {
    late Map<String, Object?> answer;
    await handles.said(_id, {
      'dir': 'premiumCheckout',
      ...request,
    }, (reply) => answer = reply);
    return answer;
  }

  Map<String, String> get answers => {
    'active()': _word(1),
    'directory()': _addr(_directory),
    'registrar()': _addr(_collectibles),
    'usdc()': _addr(_usdc),
    'signer()': _addr(_issuer),
    'priorityEndsAt()': _word(end),
    'priorityStartsAt()': _word(start),
    'MINT_PRICE()': _word(1000000000000000000),
    'protectedName(bytes32)': _word(0),
    'lookup(bytes32)': lookup,
    'mintNonce(bytes32)': _word(7),
    'holderOf(bytes32)': holder ?? _word(96) + _word(0) * 3,
  };
  String dest(String method) =>
      ['registrar()', 'holderOf(bytes32)'].contains(method)
      ? _directory
      : _collectibles;
  String payload(String method) =>
      _selector(method) + (method.endsWith('(bytes32)') ? _nameKey : '');
  Map<String, Object> get pin => {
    'blockHash': '0x${_word(700)}',
    'requireCanonical': true,
  };

  Future<Object?> post(String url, Map<String, Object?> body) async {
    final args = body['params'] as List;
    final second = url == 'https://b.invalid';
    switch (body['method']) {
      case 'eth_chainId':
        return fault == 'testnet' ? '0x279f' : '0x8f';
      case 'eth_getBlockByNumber':
        final height = args.first == 'finalized' && !second ? 702 : 700;
        return {
          'number': _quantity(height),
          'timestamp': _quantity(time - lag),
          'hash': '0x${_word(fault == "fork" && second ? 799 : height)}',
        };
      case 'eth_getCode':
        if (!batch ||
            args.first != _helper ||
            (args.last as Map)['blockHash'] != pin['blockHash'])
          return null;
        return second && fault == 'code' ? '0x6011' : '0x6000';
      case 'eth_call':
        final call = args.first as Map;
        final to = call['to'] as String, data = call['data'] as String;
        if (batch && to == _helper) {
          if (data == _selector('collection()'))
            return '0x' + _addr(fault == 'helper' ? _other : _collectibles);
          if (data == _selector('PRICE()'))
            return '0x' + _word(1000000000000000000);
          return null;
        }
        calls.add((node: url, to: to, data: data, at: args.last));
        for (final entry in answers.entries) {
          final method = entry.key;
          final another =
              batch &&
              method.endsWith('(bytes32)') &&
              data == _selector(method) + Handles.nameKey('mira');
          if (!another && data != payload(method) || to != dest(method))
            continue;
          if (method == 'mintNonce(bytes32)' && pause != null) {
            if (!waiting.isCompleted) waiting.complete();
            await pause!.future;
          }
          if (fault == 'disagree' && second && method == 'mintNonce(bytes32)')
            return '0x${_word(8)}';
          if (fault == 'nonce-short' && method == 'mintNonce(bytes32)')
            return '0x07';
          if (fault == 'nonce-malformed' && method == 'mintNonce(bytes32)')
            return '0x${'z' * 64}';
          if (fault == method) return '0x${_word(2)}';
          return '0x${entry.value}';
        }
    }
    return null;
  }
}

void main() {
  test(
    'invalid optional deployment pins disable only batch issuance',
    () async {
      final f = _Fixture();
      await f.init();
      final dir = Directory.systemTemp.createTempSync('checkout-test-');
      addTearDown(() => dir.deleteSync(recursive: true));
      File('${dir.path}/username-issuer-143').writeAsBytesSync(_one);
      PremiumCheckout open(String? helper, String? hash) =>
          PremiumCheckout.from(f.handles, f.registry, {
            'GHOST_COLLECTIBLE_ISSUER': _issuer,
            'CREDENTIALS_DIRECTORY': dir.path,
            if (helper != null) 'GHOST_COLLECTIBLE_BATCH': helper,
            if (hash != null) 'GHOST_COLLECTIBLE_BATCH_CODEHASH': hash,
          }, now: f.now)!;
      for (final pair in [
        (null, null),
        (_helper, null),
        (null, _batch.codeHash),
        (_issuer, _batch.codeHash),
        (_directory, _batch.codeHash),
        (_collectibles, _batch.codeHash),
        (_helper, '0x0'),
      ]) {
        final issuer = open(pair.$1, pair.$2);
        expect(issuer.address, _issuer);
        expect(issuer.batch, isNull);
      }
      expect(open(_helper, _batch.codeHash).batch, _batch);
      expect((await open(_helper, null).issue(_id, f.request))['ok'], true);
    },
  );

  test(
    'a single lookup reports 32 rows without locking or contacting the issuer',
    () async {
      final f = _Fixture(batch: true);
      await f.init();
      Future<Map> lookup(List names) async {
        late Map answer;
        await f.handles.said(_id, {
          'dir': 'premiumBatchLookup',
          'names': names,
        }, (reply) => answer = reply);
        return answer;
      }

      final names = [
        'maya',
        'matt',
        'a',
        for (var i = 0; i < 29; i++) 'user$i',
      ];
      expect((await lookup([...names, 'oneextra']))['ok'], false);
      final result = await lookup(names);
      expect(result['limit'], 3);
      expect((result['rows'] as List).map((r) => r['status']).take(3), [
        'available',
        'protected',
        'invalid',
      ]);
      expect(f.calls, isEmpty);
      expect(f.handles.batchSeal(_id, 'maya'), isNull);
      expect((await f.sendBatch())['ok'], true);
      expect((await lookup(['maya']))['rows'], [
        {'name': 'maya', 'status': 'retry'},
      ]);
    },
  );

  test(
    'batch holds are opt-in and require explicit secondary eligibility during priority',
    () async {
      for (final f in [
        _Fixture(),
        _Fixture(batch: true, duringPriority: true),
        _Fixture(batch: true, legacy: true),
      ]) {
        await f.init();
        expect((await f.sendBatch())['ok'], false);
        expect(f.calls, isEmpty);
      }
    },
  );
  test(
    'verified day-one batch holds bind payer, gift and the original expiry on retry',
    () async {
      final f = _Fixture(batch: true, secondary: true, duringPriority: true);
      await f.init();
      final ok = await f.sendBatch();
      expect(ok['ok'], true);
      expect(ok['helper'], _helper);
      expect(ok['payer'], _buyer);
      final rows = (ok['items'] as List).cast<Map>();

      expect(rows.map((r) => r['recipient']), [_buyer, _other]);
      for (final row in rows) {
        expect(row['mode'], 'holderMint');
        expect(row['deadline'], _now + 600);
        expect(row['nonce'], '0x' + _word(7));
        expect(row['signature'], hasLength(132));
        expect(row['delivery'], hasLength(132));
      }
      f.time += 8;
      expect((await f.sendBatch(payer: _other))['ok'], false);
      f.time += 8;
      expect(
        (await f.sendBatch(
          items: [
            _pair.first,
            {'name': 'mira', 'recipient': _buyer},
          ],
        ))['ok'],
        false,
      );
      f.time += 8;
      final retry = await f.sendBatch();
      expect(retry['ok'], true);
      expect((retry['items'] as List).first['deadline'], _now + 600);
      expect(f.handles.batchSeal(_id, 'mira')!.recipient, _other);
      expect(
        (await f.checkout.issue(_id, {
          'name': 'maya',
          'buyer': _helper,
          'expires': (_now + 600) * 1000,
        }))['ok'],
        false,
      );
    },
  );
  test(
    'post-priority public vouchers still require a fresh authorized session',
    () async {
      final f = _Fixture(batch: true);
      await f.init();
      final wrong = await f.checkout.issueBatch(_id, 'fixture', {
        'items': _pair,
        'payer': _buyer,
        'expectedHelper': _other,
      }, () => true);
      expect(wrong['ok'], false);
      expect(f.calls, isEmpty);
      f.pause = Completer();
      var current = true;
      final waiting = f.checkout.issueBatch(_id, 'fixture', {
        'expectedHelper': _helper,
        'items': _pair,
        'payer': _buyer,
      }, () => current);
      await f.waiting.future;
      current = false;
      f.pause!.complete();
      expect((await waiting)['ok'], false);
      expect(f.handles.batchSeal(_id, 'maya'), isNull);
      f.time += 6;
      final retry = await f.sendBatch();
      expect((retry['items'] as List).map((r) => r['mode']), ['mint', 'mint']);
    },
  );
  test(
    'wrong bytecode, collection, a holder or RPC disagreement cannot seal any row',
    () async {
      for (final fault in [
        'code',
        'helper',
        'holder',
        'disagree',
        'protectedName(bytes32)',
        'testnet',
        'fork',
      ]) {
        final f = _Fixture(batch: true, fault: fault);
        await f.init();
        if (fault == 'holder') f.holder = _record(_id, _key);
        expect((await f.sendBatch())['ok'], false, reason: fault);
        expect(f.handles.batchSeal(_id, 'maya'), isNull);
      }
    },
  );
  test(
    'no duplicate, malformed, reserved, oversized or redirected batches',
    () async {
      for (final rows in [
        [],
        [..._pair, ..._pair],
        [_pair.first, _pair.first],
        for (final r in ['admin', '  maya', 'MaYa', 'a'])
          [
            {'name': r, 'recipient': _buyer},
          ],
        for (final a in [
          _helper,
          _issuer,
          _usdc,
          _collectibles,
          _directory,
          '0x0',
        ])
          [
            {'name': 'maya', 'recipient': a},
          ],
      ]) {
        final f = _Fixture(batch: true);
        await f.init();
        expect(
          (await f.sendBatch(items: rows))['ok'],
          false,
          reason: rows.toString(),
        );
        expect(f.calls, isEmpty);
      }
    },
  );

  test(
    'finalized calls use both nodes, EIP-1898 and the exact 32-byte ABI key',
    () async {
      final f = _Fixture();
      await f.init();
      expect(Handles.nameKey('maya'), _nameKey);
      expect(Hub.nameOf(_key), _id);
      final state = await f.registry.checkoutState(_nameKey, _issuer, f.end);
      expect(state, (time: _now, nonce: '0x${_word(7)}', holder: null));
      expect(f.calls, hasLength(f.answers.length * 2));
      for (final rpc in ['https://a.invalid', 'https://b.invalid']) {
        final calls = f.calls.where((c) => c.node == rpc);
        expect(
          calls.map((c) => (c.to, c.data)),
          unorderedEquals(f.answers.keys.map((k) => (f.dest(k), f.payload(k)))),
        );
        for (final call in calls) {
          expect(call.at, f.pin);
        }
      }
      expect(
        await f.registry.checkoutState('0x$_nameKey', _issuer, f.end),
        isNull,
      );
      expect(await f.registry.checkoutState(_nameKey, _other, f.end), isNull);
      expect(
        await f.registry.checkoutState(_nameKey, _issuer, f.end + 1),
        isNull,
      );
    },
  );

  test(
    'day one secondary is an account-bound 1 MON voucher, never a public mint',
    () async {
      final f = _Fixture(secondary: true, duringPriority: true);
      await f.init();
      expect(f.handles.nameHeldSince(_id), isNull);
      final result = await f.send();
      expect(result['mode'], 'holderMint');
      final signature = Eip712.unhex(result['signature'] as String);
      expect(
        Secp256k1.signerOfDigest(Eip712.unhex(_holderMint), signature),
        _issuer,
      );
      expect(
        Secp256k1.signerOfDigest(Eip712.unhex(_mint), signature),
        isNot(_issuer),
      );
      expect(result['deadline'], _now + 600);
      expect(f.handles.holderOf('maya'), isNull);
      f.time += 7;
      expect(await f.issue({'buyer': _other}), {'ok': false});
      expect(f.handles.collectible(_id, '', 'maya', 'cancel')['ok'], false);
      f.time = _now + 600;
      expect(await f.issue(), {'ok': false});
    },
  );

  test(
    'secondary approvals cannot replace even the same account’s on-chain claim',
    () async {
      final f = _Fixture(secondary: true, duringPriority: true);
      await f.init();
      f.holder = _record(_id, _key);
      expect(await f.issue(), {'ok': false});
      f.time += 7;
      f.holder = _record(Hub.nameOf(_secondKey), _secondKey);
      expect(await f.issue(), {'ok': false});
    },
  );

  test(
    'secondary reservation cancelled while reading the chain cannot be signed',
    () async {
      final f = _Fixture(secondary: true, duringPriority: true)
        ..pause = Completer<void>();
      await f.init();
      final result = f.issue();
      await f.waiting.future.timeout(const Duration(seconds: 3));
      expect(f.handles.collectible(_id, '', 'maya', 'cancel')['ok'], true);
      f.pause!.complete();
      expect(await result, {'ok': false});
    },
  );

  for (final mode in ['mint', 'holderMint', 'upgrade']) {
    test(
      'authenticated $mode signs the exact pinned digest and cannot be redirected',
      () async {
        final f = _Fixture(
          legacy: mode != 'mint',
          duringPriority: mode != 'mint',
        );
        await f.init();
        if (mode == 'upgrade') f.holder = _record(_id, _key);
        final result = await f.send();
        expect(result['dir'], 'premiumCheckout');
        expect(result['ok'], true);
        expect(result['mode'], mode);
        expect(result['name'], 'maya');
        expect(result['buyer'], _buyer);
        expect(result['nonce'], '0x${_word(7)}');
        expect(result['deadline'], _now + 600);
        final sig = Eip712.unhex(result['signature'] as String);
        final digest = mode == 'holderMint' ? _holderMint : _mint;
        expect(Secp256k1.signerOfDigest(Eip712.unhex(digest), sig), _issuer);
        expect(
          Secp256k1.signerOfDigest(
            Eip712.unhex(mode == 'holderMint' ? _mint : _holderMint),
            sig,
          ),
          isNot(_issuer),
        );
        f.time += 6;
        expect(await f.issue({'buyer': _other}), {'ok': false});
        expect(await f.issue({'expires': f.expires + 1}), {'ok': false});
        final retry = await f.issue();
        expect(retry['ok'], true);
        expect(retry['deadline'], result['deadline']);
        expect(retry['nonce'], result['nonce']);
      },
    );
  }
  test(
    'normal finality lag shortens voucher life without moving the actual hold',
    () async {
      final f = _Fixture()..lag = 3;
      await f.init();
      final result = await f.issue();
      expect(result['ok'], true);
      expect(result['deadline'], _now + 597);
      expect(
        f.handles.collectible(_id, 'fixture', 'maya', 'lookup')['expires'],
        f.expires,
      );
    },
  );
  for (final fault in [
    'testnet',
    'fork',
    'disagree',
    'nonce-short',
    'nonce-malformed',
    'active()',
    'directory()',
    'registrar()',
    'usdc()',
    'signer()',
    'priorityStartsAt()',
    'priorityEndsAt()',
    'MINT_PRICE()',
    'protectedName(bytes32)',
  ]) {
    test('no authorization for $fault', () async {
      final f = _Fixture(fault: fault);
      await f.init();
      expect(await f.issue(), {'ok': false});
      expect(f.handles.collectible(_id, '', 'maya', 'cancel')['ok'], true);
    });
  }
  test(
    'an unbound paid token remains taken even without a cached username binding',
    () async {
      final f = _Fixture()
        ..lookup = _addr(_other) + _word(0) + _word(1) * 2 + _word(0) * 4;
      await f.init();
      expect(f.registry.holder(_nameKey), isNull);
      expect(await f.registry.checkoutState(_nameKey, _issuer, f.end), isNull);
      expect(await f.issue(), {'ok': false});
    },
  );
  for (final wrong in [
    'different-owner',
    'inconsistent-key',
    'bad-padding',
    'short',
  ]) {
    test('upgrade rejects $wrong directory record', () async {
      final f = _Fixture(legacy: true, duringPriority: true);
      await f.init();
      final valid = _record(_id, _key);
      f.holder = switch (wrong) {
        'different-owner' => _record(Hub.nameOf(_secondKey), _secondKey),
        'inconsistent-key' => _record(_id, _secondKey),
        'bad-padding' => '${valid.substring(0, valid.length - 1)}1',
        _ => _word(0),
      };
      expect(await f.issue(), {'ok': false});
    });
  }
  test(
    'stale heads, expired holds, unproved IDs and malformed requests never get a signature',
    () async {
      final f = _Fixture()..lag = 31;
      await f.init();
      for (final bad in [
        {'expires': f.expires.toString()},
        {'name': 'maya#1234'},
        {'buyer': _issuer},
        {'buyer': _directory},
        {'buyer': _collectibles},
        {'buyer': '0xdead'},
      ]) {
        expect(await f.issue(bad), {'ok': false});
      }
      expect(await f.checkout.issue(Hub.nameOf(_secondKey), f.request), {
        'ok': false,
      });
      expect(f.calls, isEmpty);
      expect(await f.issue(), {'ok': false});
      f
        ..lag = 0
        ..time += 600;
      expect(await f.issue(), {'ok': false});
      expect(f.calls, isEmpty);
    },
  );
  test(
    'a cancelled hold and a new owner during the RPC cannot authorize an earlier buyer',
    () async {
      final f = _Fixture()..pause = Completer<void>();
      await f.init();
      final pending = f.issue();
      await f.waiting.future.timeout(const Duration(seconds: 2));
      expect(await f.issue({'buyer': _other}), {'ok': false});
      expect(f.handles.collectible(_id, '', 'maya', 'cancel')['ok'], true);
      expect(
        f.handles.collectible(
          Hub.nameOf(_secondKey),
          '',
          'maya',
          'reserve',
        )['status'],
        'held',
      );
      f.pause!.complete();
      expect(await pending, {'ok': false});
      expect(
        f.handles.collectible(_id, '', 'maya', 'lookup')['status'],
        'busy',
      );
    },
  );
}
