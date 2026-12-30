import 'dart:convert';
import 'dart:io';

import 'package:ghost_relay/eip712.dart';
import 'package:ghost_relay/handles.dart';
import 'package:ghost_relay/keccak.dart';
import 'package:ghost_relay/move.dart';
import 'package:ghost_relay/moves.dart';
import 'package:ghost_relay/premium_names.dart';
import 'package:test/test.dart';

import 'fed_support.dart';

const _collection = '0x1111111111111111111111111111111111111111';
const _directory = '0x2222222222222222222222222222222222222222';
const _usdc = '0x754704bc059f8c67012fed69bc8a327a5aafb603';
const _config = {
  'GHOST_COLLECTIBLE_CONTRACT': _collection,
  'GHOST_COLLECTIBLE_DIRECTORY': _directory,
  'GHOST_COLLECTIBLE_FROM_BLOCK': '700',
  'GHOST_COLLECTIBLE_RPC': 'https://a.invalid,https://b.invalid',
};

String _digest(String abi) => Eip712.hex0x(keccak256(utf8.encode(abi)));
String _selector(String abi) => _digest(abi).substring(0, 10);
String _num(int n) => '0x${n.toRadixString(16)}';
String _word(int n) => n.toRadixString(16).padLeft(64, '0');
String _address(String a) => a.substring(2).padLeft(64, '0');

/// Only an in-memory fake. A poll must present both nodes with the same
/// canonical block hash even when their finalized heights differ.
class _Chain {
  int head = 700, lag = 0, calls = 0, lookups = 0, time = 1800000000;
  String? fault;
  final records = <String, String>{};
  final logs = <Map<String, Object?>>[];
  final windows = <(int, int)>{};
  final pinned = <Object?>[];
  DateTime now() => DateTime.fromMillisecondsSinceEpoch(time * 1000);
  String hash(int h) => '0x${_word(h)}';
  PremiumNames reader([Directory? dir]) => PremiumNames(
    PremiumDeployment.from(_config)!,
    post: post,
    dataDir: dir,
    now: now,
  );

  void bind(String name, String? id, {bool transfer = false}) {
    final key = Handles.nameKey(name);
    records[key] = [
      '3' * 40,
      (id ?? '').padRight(64, '0'),
      _word(1),
      _word(1),
      _word(0),
      _word(0),
      _word(0),
      _word(0),
    ].join().padLeft(512, '0');
    event(
      _collection,
      transfer
          ? [
              _digest('Transfer(address,address,uint256)'),
              hash(1),
              hash(2),
              '0x$key',
            ]
          : [
              _digest('BindingChanged(bytes32,bytes16,uint256)'),
              '0x$key',
              '0x${(id ?? '').padRight(64, '0')}',
            ],
      transfer ? '0x' : hash(1),
    );
  }

  void event(String contract, List<String> topics, String data) {
    logs.add({
      'transactionHash': hash(8000 + logs.length),
      'blockNumber': _num(head),
      'blockHash': hash(head),
      'logIndex': _num(logs.length),
      'topics': topics,
      'address': contract,
      'data': data,
    });
  }

  Future<Object?> post(String url, Map<String, Object?> body) async {
    calls++;
    final second = url == 'https://b.invalid';
    final bad = second ? fault : null;
    final params = body['params'] as List;
    switch (body['method']) {
      case 'eth_chainId':
        return bad == 'chain' ? '0x279f' : '0x8f';
      case 'eth_getBlockByNumber':
        final n = params.first == 'finalized'
            ? (second ? head - lag : head)
            : int.parse(params.first as String);
        if (bad == 'offline') return null;
        return {
          'number': _num(n),
          'timestamp': _num(1800000000),
          'hash': hash(bad == 'fork' ? n + 2 : n),
        };
      case 'eth_getLogs':
        final filter = params.first as Map;
        final a = int.parse(filter['fromBlock'] as String),
            b = int.parse(filter['toBlock'] as String);
        windows.add((a, b));
        if (bad == 'missing') return [];
        return [
          for (final log in logs)
            if (int.parse(log['blockNumber'] as String) >= a &&
                int.parse(log['blockNumber'] as String) <= b)
              {...log, if (bad == 'removed') 'removed': true},
        ];
      case 'eth_call':
        final tx = params.first as Map;
        final data = tx['data'] as String;
        pinned.add(params.last);
        if (data == _selector('registrar()') && tx['to'] == _directory)
          return '0x${_address(bad == 'registrar' ? _directory : _collection)}';
        if (tx['to'] != _collection) return null;
        if (data == _selector('active()'))
          return '0x${_word(fault == 'paused' ? 0 : 1)}';
        if (data == _selector('directory()'))
          return '0x${_address(bad == 'directory' ? _collection : _directory)}';
        if (data == _selector('usdc()'))
          return '0x${_address(bad == 'usdc' ? _directory : _usdc)}';
        if (data.startsWith(_selector('lookup(bytes32)'))) {
          lookups++;
          return '0x${bad == 'disagree' ? '0' * 512 : records[data.substring(10)] ?? '0' * 512}';
        }
    }
    return null;
  }
}

void main() {
  late _Chain chain;
  late PremiumNames premium;
  late Handles h;
  late Install alice, bob, reader;
  final maya = Handles.nameKey('maya'), ada = Handles.nameKey('ada');
  setUp(() {
    chain = _Chain();
    premium = chain.reader();
    h = Handles(now: chain.now)
      ..load()
      ..premiumNames = premium;
    alice = Install();
    bob = Install();
    reader = Install();
    h.came(reader.id, (_) {}, key: reader.key);
  });
  tearDown(() {
    premium.stop();
    h.save();
  });

  Future<Map> badges(
    List ids,
    List names, {
    Object? badgeId = 43,
    Install? asUser,
  }) async {
    late Map result;
    await h.said((asUser ?? reader).id, {
      'dir': 'badges',
      'ids': ids,
      'names': names,
      'badgeId': badgeId,
      'premium': {
        alice.id: [maya],
      },
      'key': base64Encode(reader.key),
    }, (m) => result = m);
    return result;
  }

  group('public collectible marketplace', _premiumMarketTests);

  test(
    'only the live bound account can publish or withdraw a spelling, without exposing identities',
    () async {
      final archive = _Chain()..mintToken(maya);
      final book = PremiumMarket(archive.reader());
      addTearDown(book.stop);
      await book.tick();
      chain.bind('maya', alice.id);
      await premium.tick();
      h =
          Handles(
              now: chain.now,
              config: const HandlesConfig(collectibles: true),
            )
            ..load()
            ..premiumNames = premium
            ..premiumMarket = book;
      for (final user in [alice, bob, reader]) {
        h.came(user.id, (_) {}, key: user.key);
      }
      Future<Map> send(Install user, Map<String, Object?> frame) async {
        late Map reply;
        await h.said(user.id, frame, (response) => reply = response);
        return reply;
      }

      Future<bool> publish(Install user, bool show) async =>
          (await send(user, {
            'dir': 'premiumMarketPublish',
            'name': 'maya',
            'publish': show,
          }))['ok'] ==
          true;
      Future<Map> event() async {
        final page = await send(reader, {
          'dir': 'premiumMarket',
          'kind': 'events',
          'limit': 10,
        });
        expect(page['ok'], true);
        expect(jsonEncode(page), isNot(contains(alice.id)));
        expect(jsonEncode(page), isNot(contains(reader.id)));
        return (page['items'] as List).single as Map;
      }

      expect((await event())['key'], maya);
      expect(await publish(bob, true), false);
      expect((await event()).containsKey('name'), false);
      expect(await publish(alice, true), true);
      expect((await event())['name'], 'maya');
      expect(await publish(bob, false), false);
      expect(await publish(alice, false), true);
      expect((await event()).containsKey('name'), false);
      expect(await publish(alice, true), true);
      chain.head++;
      chain.bind('maya', bob.id, transfer: true);
      await premium.tick();
      expect((await event()).containsKey('name'), false);
      expect(await publish(alice, true), false);
      expect(await publish(bob, true), true);
      expect((await event())['name'], 'maya');
      chain.time += 31;
      expect((await event()).containsKey('name'), false);
      expect(await publish(bob, true), false);
    },
  );

  test(
    'reader requires two distinct HTTPS nodes and explicit deployment pins',
    () {
      expect(PremiumDeployment.from({}), isNull);
      for (final key in _config.keys) {
        expect(PremiumDeployment.from({..._config}..remove(key)), isNull);
      }
      for (final rpc in [
        'https://a.invalid',
        'https://a.invalid,https://A.invalid/test',
        'http://a.invalid,https://b.invalid',
        'https://abc@a.invalid,https://b.invalid',
      ]) {
        expect(
          PremiumDeployment.from({..._config, 'GHOST_COLLECTIBLE_RPC': rpc}),
          isNull,
        );
      }
      for (final address in ['0x${'0' * 40}', _directory, 'wrong']) {
        expect(
          PremiumDeployment.from({
            ..._config,
            'GHOST_COLLECTIBLE_CONTRACT': address,
          }),
          isNull,
        );
      }
    },
  );

  test(
    'only requested authenticated pairs, separate from phone and other privileges, no request-time RPC',
    () async {
      chain
        ..bind('maya', alice.id)
        ..bind('ada', alice.id)
        ..bind('sam', bob.id);
      expect(
        (await badges([alice.id], ['maya'])).containsKey('premium'),
        false,
      );
      await premium.tick();
      final before = chain.calls;
      final one = await badges([alice.id], ['@Maya', 'maya', 'Sam']);
      expect(one, {
        'dir': 'badges',
        'ids': [],
        'names': [],
        'badgeId': 43,
        'premium': {
          alice.id: [maya],
        },
      });
      final both = await badges(
        [alice.id, bob.id],
        ['Maya', 'ada', 'Sam', 'maya'],
      );
      expect(both['premium'], {
        alice.id: [maya, ada],
        bob.id: [Handles.nameKey('sam')],
      });
      for (final request in [
        badges([bob.id], ['maya']),
        badges([alice.id], []),
        badges([], ['maya']),
        badges([alice.id], ['maya#0001']),
        badges([alice.id], ['maya'], asUser: Install()),
        badges([...List.filled(64, 'other'), alice.id], ['maya']),
        badges([alice.id], [...List.filled(64, 'other'), 'maya']),
      ]) {
        expect((await request).containsKey('premium'), false);
      }
      expect((await badges([], [], badgeId: 0)).containsKey('badgeId'), false);
      expect(
        (await badges([], [], badgeId: 'opaque')).containsKey('badgeId'),
        false,
      );
      expect(chain.calls, before);
      expect(h.holdsAName(alice.id), false);
      expect(h.adminSignedIn(alice.id), false);
      expect(h.specialOf(alice.id), isEmpty);
    },
  );

  test(
    'two nodes read only the lower finalized canonical hash in bounded windows',
    () async {
      chain
        ..bind('maya', alice.id)
        ..head = 904
        ..lag = 2;
      await premium.tick();
      expect(chain.windows, {(700, 799), (800, 899), (900, 902)});
      expect(
        chain.pinned,
        everyElement(
          equals({'blockHash': chain.hash(902), 'requireCanonical': true}),
        ),
      );
      expect(premium.holder(maya), alice.id);
      chain.head++;
      await premium.tick();
      expect(
        chain.lookups,
        2,
        reason: 'a quiet block triggers no profile lookups',
      );
    },
  );

  test(
    'bounded startup work only reveals the already confirmed aliases',
    () async {
      for (var i = 0; i < 28; i++) {
        chain.bind('alias$i', alice.id);
      }
      await Future.wait([premium.tick(), premium.tick()]);
      expect(chain.lookups, 48);
      expect(premium.holder(Handles.nameKey('alias23')), alice.id);
      expect(premium.holder(Handles.nameKey('alias24')), isNull);
      await premium.tick();
      expect(chain.lookups, 56);
      expect(premium.holder(Handles.nameKey('alias27')), alice.id);
    },
  );

  test('mint alone, unbinding, transfers, rebinding and retirement', () async {
    chain.bind('maya', null, transfer: true);
    await premium.tick();
    expect(premium.issued(maya), isTrue);
    expect(premium.holder(maya), isNull);
    chain.head++;
    chain.bind('maya', alice.id);
    await premium.tick();
    expect(premium.holder(maya), alice.id);
    chain.head++;
    chain.bind('maya', null, transfer: true);
    await premium.tick();
    expect(premium.holder(maya), isNull);
    chain.head++;
    chain.bind('maya', bob.id);
    await premium.tick();
    expect(premium.holder(maya), bob.id);
    chain.head++;
    chain.bind('maya', null);
    await premium.tick();
    expect(premium.holder(maya), isNull);
    chain.head++;
    chain.bind('maya', alice.id);
    await premium.tick();
    expect(premium.holder(maya), alice.id);
    chain.head++;
    chain.event(_directory, [
      _digest('Moved(bytes32,bytes16,bytes16,bytes)'),
      chain.hash(1),
      '0x${alice.id.padRight(64, '0')}',
      '0x${bob.id.padRight(64, '0')}',
    ], '0x');
    chain.records[maya] = chain.records[maya]!.replaceFirst(alice.id, '0' * 32);
    await premium.tick();
    expect(premium.holder(maya), isNull);
  });

  test(
    'a hold without a finalized alias binding cannot grant a badge',
    () async {
      h =
          Handles(
              now: chain.now,
              config: const HandlesConfig(collectibles: true),
            )
            ..load()
            ..premiumNames = premium;
      h.came(reader.id, (_) {}, key: reader.key);
      expect(
        h.collectible(alice.id, 'place', 'maya', 'reserve')['status'],
        'held',
      );
      await premium.tick();
      expect(
        (await badges([alice.id], ['maya'])).containsKey('premium'),
        false,
      );
    },
  );

  test('no binding from event alone, local claim or protected name', () async {
    chain
      ..bind('maya', alice.id)
      ..bind('matt', alice.id)
      ..bind('admin', bob.id);
    chain.records.remove(maya);
    await premium.tick();
    expect(premium.holder(maya), isNull);
    h.came(alice.id, (_) {}, key: alice.key);
    await h.said(alice.id, {'dir': 'claim', 'name': 'maya'});
    expect(
      (await badges(
        [alice.id, bob.id],
        ['maya', 'matt', 'admin'],
      )).containsKey('premium'),
      false,
    );
    chain.head++;
    chain.bind('maya', bob.id);
    await premium.tick();
    expect(
      (await badges([bob.id], ['maya'])).containsKey('premium'),
      false,
      reason: 'conflicting directory holder',
    );
  });

  test(
    'retired and disputed ids are suppressed even before chain settlement',
    () async {
      h.moves = Moves(now: chain.now);
      chain
        ..bind('maya', alice.id)
        ..bind('ada', bob.id);
      await premium.tick();
      expect(
        (await badges([alice.id, bob.id], ['maya', 'ada']))['premium'],
        hasLength(2),
      );
      Map move(Install to) => MoveStatement.make(
        alice.scalar,
        to.scalar,
        t: chain.time * 1000,
        nonce: () => someBytes(32),
      );
      h.moves!.take(move(bob));
      h.moves!.take(move(Install()));
      expect(
        (await badges(
          [alice.id, bob.id],
          ['maya', 'ada'],
        )).containsKey('premium'),
        false,
      );
    },
  );

  for (final problem in [
    'chain',
    'fork',
    'offline',
    'paused',
    'directory',
    'usdc',
    'registrar',
    'missing',
    'removed',
    'disagree',
  ]) {
    test('fails closed and can retry the same block after $problem', () async {
      chain.bind('maya', alice.id);
      await premium.tick();
      expect(premium.holder(maya), alice.id);
      chain.head++;
      chain.bind('maya', bob.id);
      chain.fault = problem;
      await premium.tick();
      expect(premium.holder(maya), isNull);
      chain.fault = null;
      await premium.tick();
      expect(premium.holder(maya), bob.id);
    });
  }

  test('stale and malformed ABI data cannot earn a badge', () async {
    chain.bind('maya', alice.id);
    final valid = chain.records[maya]!;
    for (final bad in [
      '00',
      valid.replaceRange(0, 64, _word(0)),
      valid.replaceRange(96, 128, 'f' * 32),
      valid.replaceRange(128, 192, _word(0)),
      valid.replaceRange(192, 256, _word(0)),
    ]) {
      chain.records[maya] = bad;
      await premium.tick();
      expect(premium.holder(maya), isNull);
    }
    chain.records[maya] = valid;
    await premium.tick();
    expect(premium.holder(maya), alice.id);
    chain.time += 31;
    expect(premium.holder(maya), isNull);
    await premium.tick();
    expect(premium.holder(maya), isNull);
  });

  test(
    'checkpoint contains no identity or wallet and never restores a positive answer',
    () async {
      final dir = Directory.systemTemp.createTempSync();
      addTearDown(() => dir.deleteSync(recursive: true));
      chain.bind('maya', alice.id);
      final first = chain.reader(dir);
      await first.tick();
      expect(first.holder(maya), alice.id);
      first.stop();
      final saved = File('${dir.path}/premium-keys.json').readAsStringSync();
      expect(saved, contains(maya));
      expect(saved, isNot(contains(alice.id)));
      expect(saved, isNot(contains('3' * 40)));
      final restarted = chain.reader(dir);
      expect(restarted.issued(maya), isTrue);
      expect(restarted.holder(maya), isNull);
      await restarted.tick();
      expect(restarted.holder(maya), alice.id);
      expect(chain.lookups, 4);
      restarted.stop();
      expect(restarted.holder(maya), isNull);
    },
  );
}

const _mintAmount = 1000000000000000000;
const _seller = '0x3333333333333333333333333333333333333333';
const _buyer = '0x4444444444444444444444444444444444444444';

/// Only market events have the canonical removed flag. The badge reader
/// above keeps its original fixtures and a separate simulated chain.
extension _MarketLogs on _Chain {
  void _marketLog(
    String signature,
    List<String> indexed,
    List<String> data, {
    String? tx,
  }) {
    event(_collection, [
      _digest(signature),
      for (final word in indexed) '0x$word',
    ], '0x${data.join()}');
    logs.last['removed'] = false;
    if (tx != null) logs.last['transactionHash'] = tx;
  }

  void mintToken(String key) {
    final tx = hash(8000 + logs.length);
    _marketLog(
      'Transfer(address,address,uint256)',
      [_word(0), _address(_seller), key],
      [],
      tx: tx,
    );
    _marketLog(
      'Minted(bytes32,address,address,uint256)',
      [key, _address(_seller)],
      [_word(0), _word(_mintAmount)],
      tx: tx,
    );
  }

  void offerToken(
    String key, {
    int revision = 2,
    int amount = _mintAmount,
    bool usdc = false,
    bool restricted = false,
    int seconds = 300,
  }) {
    final buyer = restricted ? _address(_buyer) : _word(0);
    final terms = [
      usdc ? _address(_usdc) : _word(0),
      _word(amount),
      _word(time + seconds),
    ];
    _marketLog(
      'Listed(bytes32,address,address,address,uint256,uint64,uint256)',
      [key, _address(_seller), buyer],
      [...terms, _word(revision)],
    );
    records[key] = [
      _address(_seller),
      _word(0),
      _word(1),
      _word(revision),
      buyer,
      ...terms,
    ].join();
  }

  void cancelToken(String key, int revision) {
    _marketLog('Cancelled(bytes32,uint256)', [key], [_word(revision)]);
    records.remove(key);
  }

  void moveToken(String key, {int? sale, int revision = 2, bool usdc = false}) {
    final tx = hash(8000 + logs.length);
    _marketLog(
      'Transfer(address,address,uint256)',
      [_address(_seller), _address(_buyer), key],
      [],
      tx: tx,
    );
    records.remove(key);
    if (sale != null) {
      _marketLog(
        'Sold(bytes32,address,address,address,uint256,uint256)',
        [key, _address(_seller), _address(_buyer)],
        [usdc ? _address(_usdc) : _word(0), _word(sale), _word(revision)],
        tx: tx,
      );
    }
  }
}

void _premiumMarketTests() {
  final maya = Handles.nameKey('maya'), ada = Handles.nameKey('ada');
  late _Chain chain;
  late PremiumMarket market;
  setUp(() {
    chain = _Chain();
    market = PremiumMarket(chain.reader());
  });
  tearDown(() => market.stop());

  Map<String, Object?>? page(
    String kind, {
    Object limit = 20,
    Object? cursor,
    bool published = false,
  }) => market.page({
    'kind': kind,
    'limit': limit,
    'cursor': ?cursor,
  }, (key) => published && key == maya ? 'maya' : null);
  List<Map> rows(String kind) => (page(kind)!['items'] as List).cast<Map>();
  List<String> kinds() =>
      rows('events').map((r) => r['kind'] as String).toList();

  test(
    'mint, active quote, cancellation, relisting and a sale settle against one canonical snapshot',
    () async {
      chain
        ..mintToken(maya)
        ..offerToken(maya, amount: _mintAmount + 1);
      expect(page('listings'), isNull);
      await market.tick();
      expect(market.ready, isTrue);
      final before = chain.calls;
      final listed = page('listings', published: true)!;
      expect(listed, {
        'dir': 'premiumMarket',
        'kind': 'listings',
        'ok': true,
        'chain': 143,
        'collection': _collection,
        'finalizedBlock': '700',
        'blockHash': chain.hash(700),
        'items': [
          {
            'key': maya,
            'name': 'maya',
            'currency': 'MON',
            'units': '1000000000000000001',
            'revision': '2',
            'expires': chain.time + 300,
          },
        ],
      });
      expect(rows('listings').single.containsKey('name'), isFalse);
      expect(kinds(), ['listed', 'minted']);
      expect(rows('events').last, {
        'kind': 'minted',
        'key': maya,
        'blockNumber': '700',
        'logIndex': 1,
        'transactionHash': chain.hash(8000),
      });
      expect(
        chain.calls,
        before,
        reason: 'Serving public pages never triggers a lookup',
      );
      expect(
        chain.pinned,
        everyElement(
          equals({'blockHash': chain.hash(700), 'requireCanonical': true}),
        ),
      );
      chain.head++;
      chain.cancelToken(maya, 3);
      await market.tick();
      expect(rows('listings'), isEmpty);
      expect(rows('events').first['revision'], '3');
      expect(kinds(), ['cancelled', 'listed', 'minted']);
      chain.head++;
      chain.offerToken(maya, revision: 4, usdc: true, amount: 100000000);
      await market.tick();
      expect(rows('listings').single['currency'], 'USDC');
      chain.head++;
      chain.moveToken(maya, sale: 100000000, revision: 4, usdc: true);
      await market.tick();
      expect(rows('listings'), isEmpty);
      expect(kinds(), ['sold', 'listed', 'cancelled', 'listed', 'minted']);
      expect(rows('events').first, {
        'key': maya,
        'kind': 'sold',
        'currency': 'USDC',
        'units': '100000000',
        'revision': '4',
        'blockNumber': '703',
        'transactionHash': chain.hash(8005),
        'logIndex': 6,
      });
      final text = jsonEncode(page('events'));
      for (final secret in ['maya', _seller, _buyer]) {
        expect(text, isNot(contains(secret)));
      }
    },
  );

  test(
    'a gift clears an offer and a restricted replacement or private sale is never advertised',
    () async {
      chain
        ..offerToken(maya)
        ..offerToken(ada);
      await market.tick();
      expect(rows('listings'), hasLength(2));
      chain.head++;
      chain
        ..moveToken(maya)
        ..offerToken(ada, revision: 3, restricted: true);
      await market.tick();
      expect(rows('listings'), isEmpty);
      expect(kinds(), ['listed', 'listed']);
      chain.head++;
      chain
        ..moveToken(ada, sale: _mintAmount, revision: 3)
        ..offerToken(maya, revision: 4, restricted: true)
        ..cancelToken(maya, 5);
      await market.tick();
      expect(kinds(), ['listed', 'listed']);
      expect(rows('listings'), isEmpty);
      expect(
        chain.lookups,
        4,
        reason: 'No private offers should enter the publicly verified book',
      );
    },
  );

  test(
    'pagination stays at a public event position and rejects stale, cross-kind or invalid cursors',
    () async {
      chain
        ..offerToken(maya)
        ..offerToken(ada);
      await market.tick();
      final first = page('events', limit: 1)!;
      expect((first['items'] as List).single['key'], ada);
      final cursor = first['nextCursor'] as String;
      expect(cursor, matches(RegExp(r'^[A-Za-z0-9_-]{1,150}$')));
      final bookCursor = page('listings', limit: 1)!['nextCursor'];
      expect(page('listings', cursor: cursor), isNull);
      expect(page('events', cursor: 'guessed'), isNull);
      for (final size in [0, 51, '2', 1.5]) {
        expect(page('events', limit: size), isNull);
      }
      expect(page('other'), isNull);
      chain.head++;
      chain.cancelToken(ada, 3);
      await market.tick();
      expect(page('listings', cursor: bookCursor), isNull);
      final rest = page('events', cursor: cursor)!;
      expect((rest['items'] as List).single['key'], maya);
      expect(rest.containsKey('nextCursor'), isFalse);
      expect(kinds(), ['cancelled', 'listed', 'listed']);
    },
  );

  test(
    'listing expiry is exclusive and a stale head hides all cached pages',
    () async {
      chain.offerToken(maya, seconds: 4);
      await market.tick();
      chain.time += 3;
      expect(rows('listings'), hasLength(1));
      chain.time++;
      expect(rows('listings'), isEmpty);
      expect(kinds(), ['listed']);
      chain.time += 27;
      expect(market.ready, isFalse);
      expect(page('events'), isNull);
      expect(page('listings'), isNull);
      await market.tick();
      expect(market.ready, isFalse);
    },
  );

  for (final fault in [
    'chain',
    'fork',
    'missing',
    'removed',
    'disagree',
    'paused',
  ]) {
    test(
      '$fault hides the last good page and retries without duplicate events',
      () async {
        chain.mintToken(maya);
        await market.tick();
        expect(kinds(), ['minted']);
        chain.head++;
        chain
          ..offerToken(maya)
          ..fault = fault;
        await market.tick();
        expect(market.ready, isFalse);
        expect(page('events'), isNull);
        expect(page('listings'), isNull);
        chain.fault = null;
        await market.tick();
        expect(kinds(), ['listed', 'minted']);
        expect(rows('listings').single['key'], maya);
      },
    );
  }

  test(
    'a sale whose terms differ from the transferred listing cannot commit a partial page',
    () async {
      chain.offerToken(maya);
      await market.tick();
      chain.head++;
      chain.moveToken(maya, sale: _mintAmount + 1);
      await market.tick();
      expect(market.ready, isFalse);
      expect(market.height, 700);
      chain.logs.last['data'] = '0x${_word(0)}${_word(_mintAmount)}${_word(2)}';
      await market.tick();
      expect(kinds(), ['sold', 'listed']);
      expect(rows('listings'), isEmpty);
    },
  );

  test(
    'duplicate positions and missing canonical status never enter the public index',
    () async {
      chain.mintToken(maya);
      chain.logs.last['logIndex'] = '0x0';
      await market.tick();
      expect(market.ready, isFalse);
      chain.logs.last
        ..['logIndex'] = '0x1'
        ..remove('removed');
      await market.tick();
      expect(market.ready, isFalse);
      chain.logs.last['removed'] = false;
      await market.tick();
      expect(kinds(), ['minted']);
    },
  );

  test('the catch-up bound never serves a partial replay', () async {
    chain.mintToken(maya);
    chain.head = 3101;
    chain.mintToken(ada);
    await market.tick();
    expect(market.height, 3099);
    expect(market.ready, isFalse);
    expect(page('events'), isNull);
    await market.tick();
    expect(market.height, 3101);
    expect(rows('events').map((r) => r['key']), [ada, maya]);
  });

  test(
    'a checkpoint retains only public keys and must reverify live terms on restart',
    () async {
      final dir = Directory.systemTemp.createTempSync();
      addTearDown(() => dir.deleteSync(recursive: true));
      market.stop();
      market = PremiumMarket(chain.reader(), dataDir: dir);
      chain
        ..mintToken(maya)
        ..offerToken(maya);
      await market.tick();
      expect(
        (page('events', published: true)!['items'] as List).first['name'],
        'maya',
      );
      market.stop();
      final kept = File('${dir.path}/premium-market.json').readAsStringSync();
      expect(kept, contains(maya));
      for (final privateValue in [
        'maya',
        _seller.substring(2),
        _buyer.substring(2),
      ]) {
        expect(kept, isNot(contains(privateValue)));
      }
      market = PremiumMarket(chain.reader(), dataDir: dir);
      expect(market.height, 700);
      expect(page('listings'), isNull);
      final record = chain.records.remove(maya)!;
      await market.tick();
      expect(page('events'), isNull);
      chain.records[maya] = record;
      await market.tick();
      expect(kinds(), ['listed', 'minted']);
      expect(rows('listings').single.containsKey('name'), isFalse);
      expect(chain.lookups, 6);
    },
  );
}
