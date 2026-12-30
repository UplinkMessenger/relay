import 'dart:convert';
import 'dart:io';
import 'package:ghost_relay/stardust_mainnet.dart';
import 'package:test/test.dart';
import '../tool/stardust_mainnet_stage.dart';

void main() {
  const first = 5000, height = 92485442;
  final token = '0x${'1' * 40}', bridge = '0x${'2' * 40}';
  late Directory backup, output;
  late Map<String, dynamic> v2;
  void put(String name, Object state) => File('${backup.path}/$name.json').writeAsStringSync(jsonEncode(state));
  Map get(Directory dir, String name) => jsonDecode(File('${dir.path}/$name.json').readAsStringSync()) as Map;
  void run() => stage(backup, output, token, bridge, first, height);
  setUp(() {
    final root = Directory.systemTemp.createTempSync('stardust-cutover-');
    addTearDown(() => root.deleteSync(recursive: true));
    backup = Directory('${root.path}/source')..createSync();
    output = Directory('${root.path}/stage');
    v2 = <String, dynamic>{
      'v': 2,
      'scanOf': '10143|0xaeea20c8b730be209a62d8d82375662ac8a1d7ab|0x792f43ef83f90c3577ee06d5c96921568e7e948d',
      'scanned': height,
      'planned': {},
      'moved': {'alice': []},
      'spends': [
        {'state': 'done'},
      ],
      'mints': <Map<String, dynamic>>[
        {'state': 'claimed', 'n': 10},
        {'state': 'waiting', 'notBefore': 12, 'n': 3, 'ids': []},
      ],
    };
    put('stardust_v2', v2);
    put('stardust_bridge', {
      'v': 1,
      'scanOf': '10143|0x8df96ad3f991b50a23d94b5ab51ed87a266b5adb|0x930e25719b31b4ff3f3f6169518409bfd3fe2693',
      'wallets': {'alice': {}},
      'vouchers': [
        {'state': 'claimed'},
      ],
      'codes': {},
      'unknown': [],
      'waitFree': ['alice'],
    });
    put('stardust_locks', {
      'v': 1,
      'locks': {
        'bob': [
          {'n': 1000, 'at': 15},
        ],
      },
    });
    put('stardust', {'v': 1, 'bound': {}, 'debt': {}, 'held': {}});
    put('handles', {
      'souls': {'alice': 7},
      'links': {},
    });
  });
  test('history, locks and unsigned future awards survive, paid awards cannot replay', () {
    run();
    expect(get(backup, 'stardust_v2'), v2);
    expect(get(backup, 'stardust_locks')['locks']['bob'][0]['n'], 1000);
    expect(get(backup, 'handles')['souls']['alice'], 7);
    final staged = get(output, 'stardust_v2'), links = get(output, 'stardust_bridge');
    expect(staged['mints'], [v2['mints'][1]]);
    expect(staged['spends'], isEmpty);
    expect(staged['scanned'], first - 1);
    expect(links['scanOf'], '143|$token|$bridge');
    expect(links['waitFree'], ['alice']);
    expect(staged['moved'], v2['moved']);
    expect(links['vouchers'], isEmpty);
    expect(get(output, 'audit')['sourceSha256'], hasLength(5));
    expect(get(output, 'stardust_import'), {'network': links['scanOf'], 'testnetBlock': height, 'firstMainnetBlock': first});
    expect(run, throwsStateError);
  });
  test('cutover refuses pending, signed, unreconciled or escrowed balances', () {
    for (final bad in [
      {'scanned': height - 1},
      {'scanned': height + 1},
      {
        'planned': {'bob': {}},
      },
      {
        'spends': [
          {'state': 'sent'},
        ],
      },
      {
        'mints': [
          {
            'state': 'waiting',
            'notBefore': 12,
            'n': 3,
            'ids': ['used'],
          },
        ],
      },
      {
        'mints': [
          {'state': 'signed'},
        ],
      },
    ]) {
      put('stardust_v2', {...v2, ...bad});
      expect(run, throwsStateError);
      expect(output.existsSync(), isFalse);
    }
    put('stardust_v2', v2);
    put('stardust_hold', {'escrow': true});
    expect(run, throwsStateError);
    expect(output.existsSync(), isFalse);
  });
  test('Safe membership rejects truncated, extra and unrelated signer sets', () {
    expect(usernameSafeOwners(null), isFalse);
    expect(usernameSafeOwners('0x'), isFalse);
    final three = '0x${'20'.padLeft(64, '0')}${'3'.padLeft(64, '0')}${'0' * 192}';
    expect(usernameSafeOwners(three), isFalse);
    expect(usernameSafeOwners('${three}00'), isFalse);
  });
}
