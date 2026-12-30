import 'dart:convert';
import 'dart:io';

import 'package:ghost_relay/handles.dart';
import 'package:ghost_relay/premium_names.dart';
import 'package:ghost_relay/tagged_names.dart';
import 'package:test/test.dart';

import 'fed_support.dart';

class _Finalized implements PremiumNames {
  final bindings = <String, String>{};
  final minted = <String>{};
  @override
  bool issued(String nameKey) => minted.contains(nameKey);
  @override
  String? holder(String nameKey) => bindings[nameKey];
  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw UnsupportedError('No chain access from the directory');
}

void main() {
  final launch = DateTime.utc(2027, 1, 1);
  final boundary = launch.add(const Duration(days: 90));
  final ends = boundary.millisecondsSinceEpoch ~/ 1000;
  final config = HandlesConfig(
    taggedNames: true,
    collectibles: true,
    registrationStart: launch.millisecondsSinceEpoch,
    adminNames: const ['ops'],
    trustedNames: const ['teamdev'],
  );
  const buyer = '0x1111111111111111111111111111111111111111';
  const other = '0x2222222222222222222222222222222222222222';
  late DateTime now;
  late Handles h;
  late Directory data;
  late Install alice, bob, carol;
  late _Finalized chain;

  void open({bool secondary = false}) {
    final enabled = HandlesConfig(
      taggedNames: true,
      collectibles: true,
      secondaryClaims: true,
      registrationStart: launch.millisecondsSinceEpoch,
      adminNames: config.adminNames,
      trustedNames: config.trustedNames,
    );
    h =
        Handles(
            now: () => now,
            dataDir: data,
            config: secondary ? enabled : config,
          )
          ..premiumNames = chain
          ..load();
    for (final who in [alice, bob, carol]) {
      h.came(who.id, (_) {}, key: who.key);
    }
  }

  setUp(() {
    data = Directory.systemTemp.createTempSync('uplink-names-');
    now = launch.subtract(const Duration(days: 1));
    alice = Install();
    bob = Install();
    carol = Install();
    chain = _Finalized();
    open();
  });

  tearDown(() {
    h.save();
    data.deleteSync(recursive: true);
  });

  Future<Map> ask(Install who, String dir, {String? name, String? op}) async {
    late Map reply;
    await h.said(who.id, {
      'dir': dir,
      'name': ?name,
      'op': ?op,
    }, (m) => reply = m);
    return reply;
  }

  test(
    'only finalized, sealed checkouts let a signed-in account advance, up to twelve an hour',
    () {
      now = launch;
      open(secondary: true);
      for (var i = 0; i < 12; i++) {
        final name = 'paid$i';
        final expires =
            h.collectible(alice.id, '', name, 'reserve')['expires'] as int;
        expect(
          h.collectible(alice.id, '', 'next', 'reserve')['err'],
          'conflict',
        );
        expect(
          h.registrationHold(
            id: alice.id,
            name: name,
            buyer: buyer,
            expires: expires,
            priorityEndsAt: ends,
            seal: true,
          ),
          isNotNull,
        );
        expect(
          h.collectible(alice.id, '', 'next', 'reserve')['err'],
          'conflict',
        );
        chain.minted.add(Handles.nameKey(name));
        expect(h.collectible(alice.id, '', name, 'lookup')['status'], 'taken');
        now = now.add(const Duration(seconds: 5));
      }
      expect(h.collectible(alice.id, '', 'next', 'reserve')['err'], 'limit');
      expect(h.collectible(bob.id, '', 'other', 'reserve')['status'], 'held');
      now = now.add(const Duration(hours: 1));
      expect(h.collectible(alice.id, '', 'next', 'reserve')['status'], 'held');
    },
  );

  test(
    'neither a reported mint nor an unrelated finalized token releases an unsealed hold',
    () {
      now = launch;
      open(secondary: true);
      expect(h.collectible(alice.id, '', 'maya', 'reserve')['status'], 'held');
      chain.minted.add(Handles.nameKey('maya'));
      expect(
        h.collectible(alice.id, '', 'sunrise', 'reserve')['err'],
        'conflict',
      );
    },
  );

  test(
    'an older phone keeps its proof after another device disconnects and a hold expires',
    () async {
      now = launch;
      open(secondary: true);
      final phone = Install();
      late Map reply;
      void mobile(Map<String, Object?> answer) => reply = answer;
      void desktop(Map<String, Object?> answer) {}
      h.came(phone.id, mobile, key: phone.key);
      final name = 'secondary';
      final initial = h.collectible(phone.id, '', name, 'reserve');
      h.came(phone.id, desktop, key: phone.key);
      h.went(phone.id, desktop);
      now = DateTime.fromMillisecondsSinceEpoch(
        initial['expires'] as int,
        isUtc: true,
      );
      await h.said(phone.id, {
        'dir': 'collectible',
        'op': 'lookup',
        'name': name,
      }, mobile);
      expect(reply['status'], 'available');
      expect(h.collectible(null, '', name, 'lookup')['status'], 'priority');
      final renewed = h.collectible(phone.id, '', name, 'reserve');
      expect(renewed['status'], 'held');
      await h.said(phone.id, {
        'dir': 'displayAs',
        'op': 'list',
        'displayId': 2,
      }, mobile);
      expect(reply['ok'], true);
      var calls = 0;
      h.premiumCheckout = (id, data) async {
        calls++;
        return {'ok': true};
      };
      final frame = {
        'dir': 'premiumCheckout',
        'name': name,
        'buyer': buyer,
        'expires': renewed['expires'],
      };
      await h.said(phone.id, frame, mobile);
      expect(reply['ok'], true);
      h.went(phone.id, mobile);
      await h.said(phone.id, frame, mobile);
      expect(reply['ok'], false);
      expect(calls, 1);
      await h.said(phone.id, {
        'dir': 'displayAs',
        'op': 'list',
        'displayId': 3,
      }, mobile);
      expect(reply['ok'], false);
    },
  );

  test(
    'early secondary claims belong to signed-in users and preserve original names',
    () async {
      expect((await ask(alice, 'claim', name: 'maya'))['ok'], true);
      final age = h.nameHeldSince(alice.id);
      h.save();
      now = launch;
      open(secondary: true);
      for (final name in ['matt', 'ops', 'admin', 'teamdev', 'maya']) {
        expect(
          h.collectible(bob.id, '', name, 'reserve')['ok'],
          false,
          reason: name,
        );
      }
      const name = 'sunrise';
      expect(h.collectible(null, '', name, 'lookup')['status'], 'priority');
      expect(h.collectible('wallet:$buyer', '', name, 'reserve')['ok'], false);
      expect(
        h.usernameRequest('challenge', '', {
          'name': name,
          'action': 'reserve',
          'wallet': buyer,
        })['ok'],
        false,
      );
      expect(h.collectible(Install().id, '', name, 'reserve')['ok'], false);
      expect(
        h.collectible(
          alice.id,
          '',
          name,
          'reserve',
          forwardedKey: base64Encode(bob.key),
        )['ok'],
        false,
      );
      expect(
        h.collectible(alice.id, '', name, 'lookup')['status'],
        'available',
      );
      final expires =
          h.collectible(alice.id, '', name, 'reserve')['expires'] as int;
      expect(expires, now.millisecondsSinceEpoch + 600000);
      expect(h.collectible(bob.id, '', name, 'reserve')['ok'], false);
      expect(h.collectible(bob.id, '', name, 'cancel')['ok'], false);
      expect(
        h.collectible(alice.id, '', 'moonrise', 'reserve')['err'],
        'conflict',
      );
      expect(h.holderOf(name), isNull);
      expect(h.holderOf('maya'), alice.id);
      expect(h.nameHeldSince(alice.id), age);
      h.save();
      now = launch.add(const Duration(minutes: 1));
      open(secondary: true);
      expect(h.collectible(alice.id, '', name, 'reserve')['expires'], expires);
      expect(
        h.registrationHold(
          id: alice.id,
          name: name,
          buyer: buyer,
          expires: expires,
          priorityEndsAt: ends,
        ),
        (legacy: false, secondary: true, expires: expires),
      );
      h.save();
      open();
      expect(
        h.registrationHold(
          id: alice.id,
          name: name,
          buyer: buyer,
          expires: expires,
          priorityEndsAt: ends,
        ),
        isNull,
      );
      h.save();
      now = launch.add(const Duration(minutes: 10));
      open(secondary: true);
      expect(h.collectible(bob.id, '', name, 'reserve')['status'], 'held');
      expect(h.collectible(bob.id, '', name, 'cancel')['ok'], true);
      now = boundary;
      expect(
        h.collectible('wallet:$buyer', '', name, 'reserve')['status'],
        'held',
      );
    },
  );

  test(
    'display preference is private, rechecked and independent of the original identity',
    () async {
      await ask(alice, 'claim', name: 'maya');
      final age = h.nameHeldSince(alice.id);
      now = launch;
      Future<Map> display(Install who, String op, [String? name]) async {
        late Map result;
        await h.said(who.id, {
          'dir': 'displayAs',
          'op': op,
          'name': ?name,
          'displayId': 7,
          'id': alice.id,
        }, (r) => result = r);
        return result;
      }

      const name = 'mayaday';
      final hash = Handles.nameKey(name);
      expect((await display(alice, 'set', name))['ok'], false);
      chain.minted.add(hash);
      expect((await display(alice, 'set', name))['ok'], false);
      chain.bindings[hash] = alice.id;
      chain.bindings[Handles.nameKey('matt')] = alice.id;
      expect((await display(alice, 'set', 'matt'))['ok'], false);
      expect((await display(bob, 'set', name))['ok'], false);
      expect((await display(alice, 'add', name))['selected'], '');
      expect((await display(alice, 'set', name))['selected'], name);
      Future<Map> publicNames() async {
        late Map result;
        await h.said(bob.id, {
          'dir': 'badges',
          'ids': [alice.id],
          'names': [],
          'displayId': 91,
        }, (reply) => result = reply);
        expect(result['displayId'], 91);
        return result['display'] as Map? ?? {};
      }

      chain.bindings[Handles.nameKey('another')] = alice.id;
      await display(alice, 'add', 'another');
      expect(await publicNames(), {alice.id: name});
      chain.bindings.remove(Handles.nameKey('another'));
      expect((await display(bob, 'list'))['names'], isEmpty);
      h.save();
      open();
      expect((await display(alice, 'list'))['selected'], name);
      expect(h.holderOf('maya'), alice.id);
      expect(h.holderOf(name), alice.id);
      expect(h.nameHeldSince(alice.id), age);
      expect((await display(alice, 'set', ''))['selected'], '');
      expect((await display(alice, 'set', name))['selected'], name);
      chain.bindings[hash] = bob.id;
      expect(await publicNames(), isEmpty);
      expect((await display(alice, 'list'))['selected'], '');
      expect((await display(alice, 'list'))['names'], isEmpty);
      expect((await display(alice, 'set', name))['ok'], false);
      expect(h.holderOf('maya'), alice.id);
      expect(h.holderOf(name), bob.id);
    },
  );

  test(
    'day 90 changes public presentation, never the original account, age or upgrade right',
    () async {
      expect((await ask(alice, 'claim', name: 'Maya'))['ok'], true);
      final since = h.nameHeldSince(alice.id);
      final hash = Handles.nameKey('maya');
      h.save();
      now = launch;
      final newTag = (await ask(
        bob,
        'tagged',
        op: 'claim',
        name: 'maya',
      ))['name'];
      expect(h.holderOf(newTag), bob.id);
      now = boundary.subtract(const Duration(milliseconds: 1));
      open();
      expect((await ask(alice, 'tagged', op: 'mine'))['err'], 'none');
      expect(
        (await ask(alice, 'tagged', op: 'claim', name: 'maya'))['ok'],
        false,
      );
      expect(h.usernameOf(alice.id), 'maya');
      expect(h.holderOf('maya'), alice.id);
      expect((await ask(alice, 'name')).containsKey('tagged'), false);
      expect((await ask(bob, 'whois', name: 'maya'))['id'], alice.id);
      now = boundary;
      expect((await ask(bob, 'whois', name: 'maya'))['none'], true);
      final alias = h.usernameOf(alice.id)!;
      expect(TaggedNames.baseOf(alias), 'maya');
      expect(alias, isNot(newTag));
      expect(h.holderOf('@$alias'), alice.id);
      expect(h.holderOf('maya'), isNull);
      expect(h.holder('maya'), isNull);
      expect((await ask(alice, 'name')), {
        'dir': 'name',
        'k': hash,
        'n': 'maya',
        'tagged': true,
        'alias': alias,
      });
      expect((await ask(alice, 'claim', name: 'maya'))['err'], 'tagged');
      expect(h.ownsName(alice.id, 'maya'), true);
      expect(h.nameHeldSince(alice.id), since);
      expect(
        h.collectible(bob.id, '', 'maya', 'reserve')['err'],
        'unavailable',
      );
      expect(h.collectible(alice.id, '', 'maya', 'lookup')['status'], 'owned');
      expect(
        h.collectible(bob.id, '', 'newname', 'lookup')['status'],
        'available',
      );
      // No handles save. The committed cutover and every suffix must already be durable.
      now = launch;
      open();
      expect(h.usernameOf(alice.id), alias);
      expect(h.holderOf('maya'), isNull);
      expect(h.holderOf(newTag), bob.id);
      expect(h.holderOf(alias), alice.id);
    },
  );

  test(
    'an early transfer cuts over just that name and preserves a stable free route',
    () async {
      await ask(alice, 'claim', name: 'maya');
      await ask(bob, 'claim', name: 'bobby');
      final hash = Handles.nameKey('maya');
      final since = h.nameHeldSince(alice.id);
      h.save();
      now = launch.add(const Duration(days: 1));
      final expires =
          h.collectible(alice.id, '', 'maya', 'reserve')['expires'] as int;
      chain.minted.add(hash);
      chain.bindings[hash] = alice.id;
      expect(h.holderOf('maya'), alice.id);
      expect((await ask(alice, 'name'))['tagged'], false);
      chain.bindings.clear();
      expect(h.holderOf('maya'), isNull);
      expect(h.holder('maya'), isNull);
      expect((await ask(carol, 'whois', name: 'maya'))['none'], true);
      expect(h.collectible(null, '', 'maya', 'lookup')['status'], 'taken');
      expect(
        h.collectible(alice.id, '', 'maya', 'reserve')['err'],
        'unavailable',
      );
      expect(
        h.registrationHold(
          id: alice.id,
          name: 'maya',
          buyer: buyer,
          expires: expires,
          priorityEndsAt: ends,
          seal: true,
        ),
        isNull,
      );
      final alias = (await ask(alice, 'name'))['alias'] as String;
      expect(TaggedNames.baseOf(alias), 'maya');
      expect((await ask(alice, 'name'))['tagged'], true);
      expect(h.holderOf(alias), alice.id);
      expect((await ask(alice, 'tagged', op: 'mine'))['name'], alias);
      expect(
        (await ask(carol, 'tagged', op: 'lookup', name: alias))['id'],
        alice.id,
      );
      expect((await ask(alice, 'claim', name: 'maya'))['err'], 'tagged');
      expect(h.nameHeldSince(alice.id), since);
      expect(h.ownsName(alice.id, 'maya'), true);
      expect(h.usernameOf(bob.id), 'bobby');
      expect((await ask(bob, 'name')).containsKey('tagged'), false);
      expect(h.holderOf('bobby'), bob.id);
      open();
      expect(h.holderOf('maya'), isNull);
      expect(h.usernameOf(alice.id), alias);
      chain.bindings[hash] = bob.id;
      final found = await ask(carol, 'whois', name: 'maya');
      expect(found['id'], bob.id);
      expect(found['key'], base64Encode(bob.key));
      expect(h.holder('maya')?.id, bob.id);
      expect(h.ownsName(bob.id, 'maya'), false);
      late Map badges;
      await h.said(carol.id, {
        'dir': 'badges',
        'ids': [alice.id, bob.id],
        'names': ['maya'],
      }, (m) => badges = m);
      expect(badges['premium'], {
        bob.id: [hash],
      });
      chain.bindings.clear();
      expect(h.holderOf('maya'), isNull);
      now = boundary;
      expect(h.usernameOf(alice.id), alias);
      expect(TaggedNames.baseOf(h.usernameOf(bob.id)!), 'bobby');
      expect(
        h.collectible(alice.id, '', 'maya', 'reserve')['err'],
        'unavailable',
      );
    },
  );

  test(
    'a fresh transfer overrides legacy routing before the issuance marker is read, except for protected names',
    () async {
      await ask(alice, 'claim', name: 'maya');
      await ask(bob, 'claim', name: 'ops');
      await ask(carol, 'claim', name: 'teamdev');
      now = launch;
      chain.bindings[Handles.nameKey('maya')] = carol.id;
      for (final name in ['ops', 'teamdev', 'matt', 'admin']) {
        chain.minted.add(Handles.nameKey(name));
        chain.bindings[Handles.nameKey(name)] = alice.id;
      }
      expect(h.holderOf('maya'), carol.id);
      expect(h.holderOf('ops'), bob.id);
      expect(h.holderOf('teamdev'), carol.id);
      expect(h.holderOf('admin'), isNull);
      expect(h.holderOf('matt'), isNull);
      expect(h.usernameOf(bob.id), 'ops');
      expect(h.usernameOf(carol.id), 'teamdev');
      final alias = (await ask(alice, 'tagged', op: 'mine'))['name'] as String;
      expect(h.holderOf(alias), alice.id);
      expect(
        h.collectible(alice.id, '', 'maya', 'reserve')['err'],
        'unavailable',
      );
    },
  );

  test(
    'hash-only early upgrades need the original holder to supply the base',
    () async {
      await ask(alice, 'claim', name: 'maya');
      h.forgetShownForTest(alice.id);
      now = launch;
      chain.minted.add(Handles.nameKey('maya'));
      h.learnName('maya');
      expect(h.usernameOf(alice.id), isNull);
      expect((await ask(alice, 'name'))['tagged'], true);
      expect(
        (await ask(alice, 'tagged', op: 'claim', name: 'other'))['ok'],
        false,
      );
      final alias =
          (await ask(alice, 'tagged', op: 'claim', name: 'maya'))['name']
              as String;
      expect(h.usernameOf(alice.id), alias);
      expect(h.holderOf(alias), alice.id);
      expect(h.holderOf('maya'), isNull);
    },
  );

  test(
    'a verified binding is primary, and a transfer never moves the original identity',
    () async {
      await ask(alice, 'claim', name: 'maya');
      await ask(bob, 'claim', name: 'bobby');
      final hash = Handles.nameKey('maya');
      chain.bindings[hash] = alice.id;
      now = boundary;
      expect(h.usernameOf(alice.id), 'maya');
      expect(h.holder('maya')?.id, alice.id);
      expect((await ask(alice, 'name'))['tagged'], false);
      expect(
        h.collectible(alice.id, '', 'maya', 'reserve')['err'],
        'unavailable',
      );
      chain.bindings[hash] = bob.id;
      final recipient = await ask(carol, 'whois', name: 'Maya');
      expect(recipient['id'], bob.id);
      expect(recipient['key'], base64Encode(bob.key));
      final free = h.usernameOf(alice.id)!;
      expect(h.holderOf(free), alice.id);
      expect(h.holderOf('maya'), bob.id);
      expect(h.ownsName(alice.id, 'maya'), true);
      expect(h.ownsName(bob.id, 'maya'), false);
      expect(h.ownsName(bob.id, 'bobby'), true);
      late Map badges;
      await h.said(carol.id, {
        'dir': 'badges',
        'ids': [alice.id, bob.id],
        'names': ['maya'],
      }, (m) => badges = m);
      expect(badges['premium'], {
        bob.id: [hash],
      });
      chain.bindings[hash] = Install().id;
      expect(
        h.holder('maya'),
        isNull,
        reason: 'cannot pair a new owner with a previous public key',
      );
      chain.bindings.clear();
      expect(
        h.holderOf('maya'),
        isNull,
        reason: 'stale index must not restore a prior holder',
      );
      expect(h.usernameOf(alice.id), free);
    },
  );

  test(
    'protected accounts remain intact and a hash-only identity needs a matching spelling',
    () async {
      await ask(alice, 'claim', name: 'Maya');
      await ask(bob, 'claim', name: 'ops');
      await ask(carol, 'claim', name: 'teamdev');
      h.forgetShownForTest(alice.id);
      h.forgetShownForTest(bob.id);
      h.save();
      now = boundary;
      open();
      expect(h.holderOf('ops'), bob.id);
      expect(h.holderOf('teamdev'), carol.id);
      expect(h.ownsName(bob.id, 'ops'), true);
      expect((await ask(bob, 'tagged', op: 'mine'))['err'], 'none');
      expect(h.usernameOf(alice.id), isNull);
      expect((await ask(alice, 'name'))['tagged'], true);
      expect(h.holderOf('maya'), isNull);
      h.learnName('maya');
      await ask(bob, 'hello', name: 'maya');
      await ask(alice, 'hello', name: 'other');
      expect(h.usernameOf(alice.id), isNull);
      await ask(alice, 'hello', name: '@Maya');
      final free = h.usernameOf(alice.id)!;
      expect(TaggedNames.baseOf(free), 'maya');
      expect(h.holderOf(free), alice.id);
      expect(h.ownsName(alice.id, 'maya'), true);
    },
  );

  test(
    'sealed voucher survives restart and cannot be redirected, cancelled, released or extended',
    () async {
      await ask(alice, 'claim', name: 'maya');
      now = launch;
      final deadline =
          h.collectible(alice.id, '', 'maya', 'reserve')['expires'] as int;
      ({bool legacy, bool secondary, int expires})? read({
        String? account,
        String? name,
        int? expires,
        String? wallet,
        int? until,
        bool seal = false,
      }) => h.registrationHold(
        id: account ?? alice.id,
        name: name ?? 'maya',
        buyer: wallet ?? buyer,
        expires: expires ?? deadline,
        priorityEndsAt: until ?? ends,
        seal: seal,
      );
      expect(read(account: bob.id), isNull);
      expect(read(name: 'Maya'), isNull);
      expect(read(name: 'maya#1023'), isNull);
      expect(read(expires: deadline + 1), isNull);
      expect(read(until: ends + 1), isNull);
      expect(read(wallet: '0x${'0' * 40}'), isNull);
      expect(read(wallet: buyer.toUpperCase()), isNull);
      expect(read(), (legacy: true, secondary: false, expires: deadline));
      expect(read(seal: true), read());
      expect(read(wallet: other), isNull);
      h.save();
      open();
      expect(read(wallet: other, seal: true), isNull);
      expect(read(seal: true), (
        legacy: true,
        secondary: false,
        expires: deadline,
      ));
      expect(h.collectible(alice.id, '', 'maya', 'cancel')['ok'], false);
      expect(
        h.collectible(alice.id, '', 'maya', 'reserve')['expires'],
        deadline,
      );
      expect((await ask(alice, 'release'))['ok'], false);
      expect(h.ownsName(alice.id, 'maya'), true);
      now = DateTime.fromMillisecondsSinceEpoch(deadline);
      expect(read(), isNull);
      final next =
          h.collectible(alice.id, '', 'maya', 'reserve')['expires'] as int;
      expect(next, greaterThan(deadline));
      expect(read(expires: next, wallet: other, seal: true), (
        legacy: true,
        secondary: false,
        expires: next,
      ));
    },
  );

  test(
    'wallet checkout requires the very wallet that proved its matching fresh hold',
    () {
      now = boundary;
      const owner = 'wallet:$buyer';
      final expires =
          h.collectible(owner, '', 'maya', 'reserve')['expires'] as int;
      expect(
        h.registrationHold(
          id: owner,
          name: 'maya',
          buyer: other,
          expires: expires,
          priorityEndsAt: ends,
          seal: true,
        ),
        isNull,
      );
      expect(
        h.registrationHold(
          id: owner,
          name: 'maya',
          buyer: buyer,
          expires: expires,
          priorityEndsAt: ends,
          seal: true,
        ),
        (legacy: false, secondary: false, expires: expires),
      );
      expect(h.collectible(owner, '', 'maya', 'cancel')['ok'], false);
    },
  );

  test(
    'issuer receives only the authenticated identity and canonical checkout fields',
    () async {
      now = boundary;
      final expires =
          h.collectible(alice.id, '', 'alice', 'reserve')['expires'] as int;
      final frame = {
        'dir': 'premiumCheckout',
        'name': 'alice',
        'buyer': buyer,
        'expires': expires,
        'id': bob.id,
        'other': true,
      };
      const no = {'dir': 'premiumCheckout', 'ok': false};
      Future<Map> send(String id, [String? key]) async {
        late Map answer;
        await h.said(id, frame, (m) => answer = m, key);
        return answer;
      }

      expect(await send(alice.id), no);
      h.premiumCheckout = (_, _) async => throw StateError('private');
      expect(await send(alice.id), no);
      var calls = 0;
      h.premiumCheckout = (id, data) async {
        calls++;
        expect(id, alice.id);
        expect(data, {'name': 'alice', 'buyer': buyer, 'expires': expires});
        return {'ok': true, 'dir': 'different', 'voucher': 'test'};
      };
      expect(await send(bob.id), no);
      expect(await send(alice.id, base64Encode(alice.key)), no);
      expect(calls, 0);
      expect(await send(alice.id), {
        'dir': 'premiumCheckout',
        'ok': true,
        'voucher': 'test',
      });
      expect(calls, 1);
    },
  );
}
