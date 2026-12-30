// Offline only. Run against the frozen and reconciled source. This never
// touches the original ledgers, contacts an RPC, creates vouchers or deploys.
import 'dart:convert';
import 'dart:io';
import 'package:ghost_relay/sha256.dart';
import 'package:ghost_relay/stardust_v2.dart';

const oldNetwork = '143|${StardustPilot.token}|${StardustPilot.bridge}';
const newNetwork = '143|${StardustPilot.token}|${StardustPilot.replacement}';

void stageRotation(Directory source, Directory dest, int lastBlock) {
  void check(bool ok, String reason) {
    if (!ok) throw StateError(reason);
  }

  check(
    lastBlock > 135376999 && source.existsSync() && FileSystemEntity.typeSync(dest.path, followLinks: false) == FileSystemEntityType.notFound,
    'Use a new directory and the finalized outgoing checkpoint.',
  );
  final hashes = <String, String>{};
  Map read(String name) {
    final path = '${source.path}/$name.json';
    check(FileSystemEntity.typeSync(path, followLinks: false) == FileSystemEntityType.file, 'Use ordinary ledger files.');
    final bytes = File(path).readAsBytesSync();
    hashes[name] = hexOf(sha256(bytes));
    return jsonDecode(utf8.decode(bytes)) as Map;
  }

  final ledger = read('stardust_v2'), links = read('stardust_bridge'), info = read('stardust_import');
  check(
    info['network'] == oldNetwork &&
        !info.containsKey('previousBridge') &&
        ledger['scanOf'] == oldNetwork &&
        links['scanOf'] == oldNetwork &&
        links['v'] == 1 &&
        ledger['v'] == 2 &&
        ledger['scanned'] == lastBlock,
    'Wrong network or stale watcher.',
  );
  check(
    ledger['stopped'] == null &&
        links['stopped'] == null &&
        (ledger['planned'] as Map).isEmpty &&
        (links['wallets'] is Map) &&
        (links['vouchers'] as List).isEmpty &&
        (links['unknown'] as List).isEmpty &&
        !ledger.containsKey('reserveRounds'),
    'Resolve outstanding operations first.',
  );
  check(
    (ledger['spends'] as List).every((s) => s['state'] == 'done' || s['state'] == 'failed' && s['sig'] == null),
    'Reconcile or expire payments before rotation.',
  );
  final keys = <String>{};
  for (final row in ledger['mints'] as List) {
    check(row['key'] is String && keys.add(row['key'] as String), 'Duplicate award.');
    if (row['state'] == 'claimed') continue;
    check(
      const {'waiting', 'review'}.contains(row['state']) && row['sig'] == null && row['tx'] == null && row['id'] == null && (row['ids'] as List? ?? []).isEmpty,
      'Reconcile any old signatures before migration.',
    );
  }
  final history = ledger['salePilot'] as List;
  check(
    history.length == 1 &&
        history.single['id'] == StardustPilot.id &&
        history.single['claimedBlock'] == 135371361 &&
        history.single['tx'] == '0xf129107b3ce31404fdbc7b12aea60113730d024723c62d81701ec292b28a64cf',
    'Pilot receipt mismatch.',
  );
  for (final item in hashes.entries) {
    check(hexOf(sha256(File('${source.path}/${item.key}.json').readAsBytesSync())) == item.value, 'Source changed.');
  }
  // Keep the last reconciled block. Never rewind past payments and never
  // discard a claimed award, waiting bonus or historical voucher identifier.
  final tmp = dest.parent.createTempSync('.stardust-rotation-');
  void write(String name, Map value) {
    final file = File('${tmp.path}/$name.json')..createSync(exclusive: true);
    file.writeAsStringSync(jsonEncode(value), flush: true);
  }

  write('stardust_bridge', {...links, 'scanOf': newNetwork});
  write('stardust_v2', {...ledger, 'scanOf': newNetwork});
  write('stardust_import', {...info, 'network': newNetwork, 'bridgeCutoverBlock': lastBlock, 'previousBridge': StardustPilot.bridge});
  write('audit', {'sourceSha256': hashes, 'watcher': lastBlock, 'awards': keys.length, 'from': oldNetwork, 'to': newNetwork});
  check(!dest.existsSync(), 'Output already exists.');
  tmp.renameSync(dest.path);
}

void main(List<String> args) {
  if (args.length != 3) throw ArgumentError('SOURCE NEW_DIRECTORY LAST_RECONCILED_BLOCK');
  stageRotation(Directory(args[0]), Directory(args[1]), int.parse(args[2]));
}
