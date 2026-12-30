import 'dart:io';
import 'dart:convert';
import 'package:test/test.dart';
import 'package:ghost_relay/stardust_v2.dart';
import 'package:ghost_relay/stardust_mainnet.dart';
import '../tool/stardust_bridge_rotation.dart';

void main() {
  late Directory source, target;
  const height = 140000000;
  void save(String name, Map data) => File('${source.path}/$name.json').writeAsStringSync(jsonEncode(data));
  Map read(String name, Directory at) => jsonDecode(File('${at.path}/$name.json').readAsStringSync()) as Map;
  setUp(() {
    source = Directory.systemTemp.createTempSync('relay-stage-');
    target = Directory('${source.path}/staged');
    save('stardust_v2', {
      'v': 2,
      'scanOf': oldNetwork,
      'scanned': height,
      'spends': [],
      'planned': {},
      'salePilot': [
        {'id': StardustPilot.id, 'claimedBlock': 135371361, 'tx': '0xf129107b3ce31404fdbc7b12aea60113730d024723c62d81701ec292b28a64cf'},
      ],
      'mints': [
        {'key': 'one', 'state': 'claimed', 'tx': 'a'},
        {
          'key': 'two',
          'state': 'waiting',
          'bonus': {'slot': 3},
        },
      ],
    });
    save('stardust_bridge', {
      'v': 1,
      'scanOf': oldNetwork,
      'wallets': {'holder': {}},
      'vouchers': [],
      'unknown': [],
    });
    save('stardust_import', {'network': oldNetwork, 'firstMainnetBlock': 110000000, 'testnetBlock': 86764027});
  });
  tearDown(() => source.deleteSync(recursive: true));
  test('stage once and preserve all balances, slots, receipts and watcher height', () {
    final before = read('stardust_v2', source);
    stageRotation(source, target, height);
    expect(read('stardust_v2', target), {...before, 'scanOf': newNetwork});
    expect(read('stardust_v2', source), before);
    expect(read('stardust_bridge', target)['wallets'], read('stardust_bridge', source)['wallets']);
    expect(read('stardust_import', target)['previousBridge'], StardustPilot.bridge);
    expect(() => stageRotation(source, target, height), throwsStateError);
  });
  test('refuse an old signature, even on a waiting entry, and a stale snapshot', () {
    expect(() => stageRotation(source, target, height - 1), throwsStateError);
    final ledger = read('stardust_v2', source);
    ledger['mints'][1]['sig'] = 'pending';
    save('stardust_v2', ledger);
    expect(() => stageRotation(source, target, height), throwsStateError);
    expect(target.existsSync(), isFalse);
  });
  test('the mainnet budget must agree on every provider and match this bridge', () {
    String word(int amount) => '0x${(BigInt.from(amount) * StardustV2.unit).toRadixString(16).padLeft(64, '0')}';
    final fresh = word(6500000), old = word(500000);
    bool check(List<String> values) => approvedStardustDailyLimit(values, 2, bridge: StardustPilot.replacement);
    expect(check([fresh, fresh]), isTrue);
    expect(check([old, fresh]), isFalse);
    expect(check([old, old]), isFalse);
    expect(check([fresh]), isFalse);
    expect(approvedStardustDailyLimit([fresh, fresh], 2), isFalse);
  });
}
