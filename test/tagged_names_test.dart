import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:ghost_relay/handles.dart';
import 'package:ghost_relay/move.dart';
import 'package:ghost_relay/tagged_names.dart';
import 'package:test/test.dart';

import 'fed_support.dart';

/// Force suffix collisions right at the wrap from 9999 to 0001.
class _Last implements Random {
  @override
  bool nextBool() => true;
  @override
  double nextDouble() => 0.999;
  @override
  int nextInt(int max) => max - 1;
}

void main() {
  const enabled = HandlesConfig(
    taggedNames: true,
    adminNames: ['ops'],
    trustedNames: ['Publisher'],
  );
  const afterDeadline = HandlesConfig(
    taggedNames: true,
    registrationStart: 1000,
    adminNames: ['ops'],
    trustedNames: ['Publisher'],
  );
  late Install alice, bob;
  late Handles h;
  setUp(() {
    alice = Install();
    bob = Install();
    h = Handles(config: enabled, random: _Last())..load();
    h.came(alice.id, (_) {}, key: alice.key);
    h.came(bob.id, (_) {}, key: bob.key);
  });
  tearDown(() => h.save());

  Future<Map> ask(Install who, String op, [Object? name]) async {
    late Map result;
    await h.said(who.id, {
      'dir': 'tagged',
      'op': op,
      'name': ?name,
    }, (m) => result = m);
    return result;
  }

  Directory temp() {
    final dir = Directory.systemTemp.createTempSync();
    addTearDown(() => dir.deleteSync(recursive: true));
    return dir;
  }

  void reopen(Directory directory, {HandlesConfig config = enabled}) {
    h.save();
    h = Handles(dataDir: directory, config: config, random: _Last())..load();
    h.came(alice.id, (_) {}, key: alice.key);
    h.came(bob.id, (_) {}, key: bob.key);
  }

  test('disabled by default and a satellite never allocates locally', () async {
    expect(HandlesConfig.fromEnvironment({}).taggedNames, false);
    expect(
      HandlesConfig.fromEnvironment({
        'GHOST_TAGGED_NAMES': '1',
        'GHOST_DIR_VIA': 'box.test',
      }).taggedNames,
      false,
    );
    expect(
      HandlesConfig.fromEnvironment({'GHOST_TAGGED_NAMES': '1'}).taggedNames,
      true,
    );
    final sat = TestRelay(FakeNet(), 'sat.test', dirVia: 'wss://box.test/hub');
    expect(sat.fed.passes({'dir': 'tagged', 'op': 'claim'}), false);
    expect(sat.fed.passes({'dir': 'forget'}), false);
    expect(sat.fed.passes({'dir': 'name'}), true);
    h = Handles()..load();
    expect(await ask(alice, 'claim', 'maya'), containsPair('err', 'disabled'));
  });

  test(
    'distinct suffixes, independent bases, idempotent per identity, exact lookup only',
    () async {
      expect((await ask(alice, 'mine', ''))['err'], 'none');
      final results = await Future.wait([
        ask(alice, 'claim', ' @MaYa '),
        ask(bob, 'claim', 'maya'),
      ]);
      expect(results.first, {
        'dir': 'tagged',
        'op': 'claim',
        'ok': true,
        'name': 'maya#9999',
      });
      expect(results.last['name'], 'maya#0001');
      expect((await ask(alice, 'mine'))['name'], 'maya#9999');
      expect((await ask(alice, 'claim', 'MAYA'))['name'], 'maya#9999');
      expect((await ask(alice, 'claim', 'sam'))['err'], 'conflict');
      expect(await ask(alice, 'lookup', '@Maya#0001'), {
        'dir': 'tagged',
        'op': 'lookup',
        'ok': true,
        'name': 'maya#0001',
        'id': bob.id,
        'key': base64Encode(bob.key),
      });
      expect((await ask(alice, 'lookup', 'maya#0123'))['err'], 'none');
      for (final name in [
        'maya',
        'maya#0000',
        'maya#001',
        'maya#00001',
        'maya#12a3',
        'maya##0001',
        'maya#0001.x',
      ]) {
        expect((await ask(alice, 'lookup', name))['ok'], false, reason: name);
      }
      expect(h.names, 0);
      expect(h.holder('maya'), isNull);
      expect(h.ownsName(alice.id, 'maya'), false);
      expect(h.holdsAName(alice.id), false);
      expect(h.usernameOf(alice.id), isNull);
    },
  );

  test(
    'no custom suffix, reserved, privileged, malformed or unfit spelling',
    () async {
      for (final name in [
        'maya#0123',
        'matt',
        'admin',
        'support',
        'OPS',
        '@Publisher',
        'n1gg3r',
        'a..b',
        'xx',
        '😀',
        'a' * 21,
        10,
      ]) {
        expect((await ask(alice, 'claim', name))['ok'], false, reason: '$name');
      }
      expect((await ask(alice, 'mine'))['err'], 'none');
      expect(h.adminSignedIn(alice.id), false);
    },
  );

  test(
    'requires a proved key matching the hub id and ignores user-supplied identity fields',
    () async {
      late Map result;
      await h.said(alice.id, {
        'dir': 'tagged',
        'op': 'claim',
        'name': 'maya',
        'id': bob.id,
        'key': base64Encode(bob.key),
      }, (m) => result = m);
      expect(result['ok'], true);
      expect((await ask(bob, 'lookup', result['name']))['id'], alice.id);
      final c = Install();
      expect((await ask(c, 'claim', 'sam'))['ok'], false);
      h.came(c.id, (_) {}, key: alice.key);
      expect((await ask(c, 'claim', 'sam'))['ok'], false);
      for (final key in [
        'bad',
        base64Encode(List.filled(33, 0)),
        base64Encode(bob.key),
      ]) {
        expect(TaggedNames.validProof(alice.id, key), false);
      }
    },
  );

  test(
    'first migration preserves old records, rights and claim dates; restart and forget are stable',
    () async {
      final directory = temp();
      reopen(directory, config: const HandlesConfig());
      await h.said(alice.id, {'dir': 'claim', 'name': 'Maya'});
      await h.said(bob.id, {'dir': 'claim', 'name': 'Publisher'});
      final since = h.nameHeldSince(alice.id);
      reopen(directory);
      // Enabling free names alone must never rename existing accounts.
      expect((await ask(alice, 'mine'))['err'], 'none');
      expect(h.holder('Maya')?.id, alice.id);
      reopen(directory, config: afterDeadline);
      expect((await ask(alice, 'mine'))['name'], 'maya#9999');
      expect((await ask(bob, 'mine'))['err'], 'none');
      expect((await ask(bob, 'lookup', 'maya#9999'))['id'], alice.id);
      expect(h.holder('Maya'), isNull);
      expect(h.holderOf('maya#9999'), alice.id);
      expect(h.ownsName(alice.id, 'maya'), true);
      expect(h.holder('publisher')?.id, bob.id);
      expect(h.nameHeldSince(alice.id), since);
      expect(h.names, 2);
      await h.said(alice.id, {'dir': 'release'});
      expect((await ask(alice, 'mine'))['name'], 'maya#9999');
      Map? reclaimed;
      await h.said(alice.id, {'dir': 'claim', 'name': 'Maya'}, (m) => reclaimed = m);
      expect(reclaimed?['err'], 'tagged');
      reopen(directory);
      expect((await ask(alice, 'mine'))['name'], 'maya#9999');
      await h.said(alice.id, {'dir': 'forget'});
      reopen(directory);
      expect((await ask(alice, 'mine'))['err'], 'none');
      expect((await ask(bob, 'lookup', 'maya#9999'))['err'], 'none');
      expect(h.holder('maya'), isNull);
      expect(h.holderOf('maya#9999'), isNull);
    },
  );

  test(
    'older hash-only records are preserved until their owner supplies a spelling',
    () async {
      final directory = temp();
      reopen(directory, config: const HandlesConfig());
      await h.said(alice.id, {'dir': 'claim', 'name': 'Maya'});
      h.forgetShownForTest(alice.id);
      reopen(directory, config: afterDeadline);
      expect((await ask(alice, 'mine'))['err'], 'none');
      expect((await ask(alice, 'claim', 'other'))['err'], 'unavailable');
      expect((await ask(alice, 'claim', 'Maya'))['name'], 'maya#9999');
      expect(h.holder('maya'), isNull);
      expect(h.ownsName(alice.id, 'maya'), true);
      expect(h.holderOf('maya#9999'), alice.id);
      expect((await ask(bob, 'claim', 'Maya'))['name'], 'maya#0001');
      expect(h.ownsName(bob.id, 'maya'), false);
    },
  );

  test(
    'tags survive an immediate restart without a handles save, torn log stays untouched',
    () async {
      final directory = temp();
      reopen(directory);
      final tag = (await ask(alice, 'claim', 'maya'))['name'];
      h = Handles(dataDir: directory, config: enabled)..load();
      h.came(bob.id, (_) {}, key: bob.key);
      expect((await ask(bob, 'lookup', tag))['id'], alice.id);
      final file = File('${directory.path}/tagged-names.log');
      file.writeAsStringSync('{"s":', mode: FileMode.append);
      final torn = file.readAsStringSync();
      reopen(directory);
      expect((await ask(bob, 'claim', 'maya'))['err'], 'down');
      expect((await ask(bob, 'lookup', tag))['err'], 'down');
      expect(file.readAsStringSync(), torn);
    },
  );

  test(
    'forget removes the owner from disk without recycling their tag',
    () async {
      final directory = temp();
      reopen(directory);
      final tag = (await ask(alice, 'claim', 'maya'))['name'];
      await h.said(alice.id, {'dir': 'forget'});
      final contents = File(
        '${directory.path}/tagged-names.log',
      ).readAsStringSync();
      expect(contents, isNot(contains(alice.id)));
      expect(contents, isNot(contains(base64Encode(alice.key))));
      reopen(directory);
      expect((await ask(bob, 'claim', 'maya'))['name'], 'maya#0001');
      expect((await ask(bob, 'lookup', tag))['err'], 'none');
    },
  );

  test(
    'a newly protected trusted name no longer resolves and cannot be claimed',
    () async {
      final directory = temp();
      reopen(directory);
      final tag = (await ask(alice, 'claim', 'maya'))['name'];
      reopen(
        directory,
        config: HandlesConfig.fromEnvironment({
          'GHOST_TAGGED_NAMES': '1',
          'GHOST_TRUSTED_NAMES': '@MAYA, studio',
        }),
      );
      expect((await ask(alice, 'mine'))['err'], 'unavailable');
      expect((await ask(bob, 'lookup', tag))['err'], 'unavailable');
      expect((await ask(bob, 'claim', 'studio'))['err'], 'unavailable');
    },
  );

  test('a duplicate saved identity or a mismatched key fails closed', () async {
    for (final bad in [false, true]) {
      final directory = temp();
      reopen(directory);
      await ask(alice, 'claim', 'maya');
      final log = File('${directory.path}/tagged-names.log');
      log.writeAsStringSync(
        '${jsonEncode({
          's': 'neo#0002',
          'x': {'id': alice.id, 'key': base64Encode(bad ? bob.key : alice.key)},
        })}\n',
        mode: FileMode.append,
      );
      reopen(directory);
      expect((await ask(bob, 'lookup', 'maya#9999'))['err'], 'down');
    }
  });

  test('exact lookups share the existing anti-enumeration budget', () async {
    await ask(alice, 'claim', 'maya');
    for (var i = 0; i < Handles.lookupsAnHour; i++) {
      expect(h.mayLookUp(bob.id), true);
    }
    expect((await ask(bob, 'lookup', 'maya#9999'))['err'], 'limit');
  });

  test(
    'signed identity move rebinds the key; a contest freezes resolution until release',
    () async {
      final net = FakeNet();
      final relay = TestRelay(net, 'box.test', taggedNames: true);
      final second = Install(), rival = Install();
      await alice.signIn(relay);
      await bob.signIn(relay);
      await second.signIn(relay);
      await rival.signIn(relay);
      h = relay.handles;
      final tag = (await ask(alice, 'claim', 'maya'))['name'];
      final other = (await ask(second, 'claim', 'other'))['name'];
      Map move(Install to) => MoveStatement.make(
        alice.scalar,
        to.scalar,
        t: net.clock.millisecondsSinceEpoch,
        nonce: () => someBytes(32),
      );
      relay.moves.take(move(second));
      final found = await ask(bob, 'lookup', tag);
      expect(found['id'], second.id);
      expect(found['key'], base64Encode(second.key));
      expect((await ask(bob, 'lookup', other))['err'], 'none');
      relay.moves.take(move(rival));
      final frozen = await ask(bob, 'lookup', tag);
      expect(frozen['err'], 'frozen');
      expect(frozen.containsKey('key'), false);
      expect((await ask(rival, 'claim', 'other'))['err'], 'frozen');
      relay.moves.release(rival.id);
      expect((await ask(bob, 'lookup', tag))['id'], second.id);
    },
  );

  test(
    'shared room home and local sign-in resolve the same tag and forget together',
    () async {
      final net = FakeNet();
      const home = 'wss://home.test/hub', edge = 'wss://edge.test/hub';
      final box = TestRelay(
        net,
        'home.test',
        keep: [home, edge],
        dirFor: [edge],
        taggedNames: true,
      );
      final near = TestRelay(
        net,
        'edge.test',
        seed: 2,
        keep: [home, edge],
        roomHome: home,
        dirVia: home,
        taggedNames: true,
      );
      await net.pass(const Duration(seconds: 1));
      await net.settle();
      expect(near.fed.roomsAway, true);
      await alice.signIn(near);
      await bob.signIn(box);
      h = box.handles;
      alice.say({'dir': 'tagged', 'op': 'claim', 'name': 'maya'});
      await net.settle();
      final tag = alice.said.last['name'] as String;
      expect((await ask(bob, 'lookup', tag))['id'], alice.id);
      expect((await ask(alice, 'mine'))['name'], tag);
      alice.say({'dir': 'forget'});
      await net.settle();
      expect(alice.said.last['dir'], 'forgotten');
      expect((await ask(bob, 'lookup', tag))['err'], 'none');
    },
  );

  test(
    'satellite queries and mutations reach just the authoritative directory',
    () async {
      final net = FakeNet();
      const boxUrl = 'wss://box.test/hub', satUrl = 'wss://sat.test/hub';
      final box = TestRelay(
        net,
        'box.test',
        seed: 1,
        keep: [boxUrl, satUrl],
        dirFor: [satUrl],
        taggedNames: true,
      );
      final sat = TestRelay(
        net,
        'sat.test',
        seed: 2,
        keep: [boxUrl, satUrl],
        dirVia: boxUrl,
        taggedNames: true,
      );
      await net.pass(const Duration(seconds: 1));
      await net.settle();
      await alice.signIn(sat);
      await bob.signIn(box);
      Future<Map> remote(String op, [String? name]) async {
        final n = alice.said.length;
        alice.say(
          op == 'forget'
              ? {'dir': 'forget'}
              : {'dir': 'tagged', 'op': op, 'name': ?name},
        );
        for (var i = 0; i < 6 && alice.said.length == n; i++) {
          await net.settle();
        }
        expect(alice.said.length, greaterThan(n));
        return alice.said.last;
      }

      expect(
        (await remote('claim', 'maya'))['err'],
        startsWith('Your relay does not speak'),
      );
      await alice.giveHome(sat);
      final tag = (await remote('claim', 'maya'))['name'] as String;
      expect((await remote('mine'))['name'], tag);
      h = box.handles;
      expect((await ask(bob, 'lookup', tag))['id'], alice.id);
      final second = (await ask(bob, 'claim', 'maya'))['name'] as String;
      expect((await remote('lookup', second))['key'], base64Encode(bob.key));
      expect((await remote('lookup', 'maya'))['ok'], false);
      expect(sat.handles.names, 0);
      expect((await remote('forget'))['dir'], 'forgotten');
      expect((await ask(bob, 'lookup', tag))['err'], 'none');
      expect((await remote('mine'))['err'], 'none');
    },
  );
}
