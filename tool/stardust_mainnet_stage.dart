// Offline only. Source is a stopped, backed-up account ledger. Stage the two
// network-specific files in a NEW directory. Never change handles, locks,
// buckets, debt, accounts or their originals. No wallet or RPC access.
import 'dart:convert';
import 'dart:io';
import 'package:ghost_relay/eip712.dart';
import 'package:ghost_relay/sha256.dart';

const _source = '10143|0xaeea20c8b730be209a62d8d82375662ac8a1d7ab|0x792f43ef83f90c3577ee06d5c96921568e7e948d';

void check(bool ok, String why) {
  if (!ok) throw StateError(why);
}

void stage(Directory source, Directory dest, String token, String bridge, int first, int snapshotBlock) {
  check(
    !dest.existsSync() && source.existsSync() && first > 0 && snapshotBlock >= 86764027,
    'Expected a new output directory and valid block heights',
  );
  final addresses = {token.toLowerCase(), bridge.toLowerCase()};
  check(
    addresses.length == 2 && addresses.every((a) => Eip712.isAddress(a) && BigInt.parse(a) != BigInt.zero && !_source.contains(a)),
    'Invalid mainnet contracts',
  );
  final network = '143|${token.toLowerCase()}|${bridge.toLowerCase()}';
  final hashes = <String, String>{};
  Map read(String name) {
    final bytes = File('${source.path}/$name.json').readAsBytesSync();
    hashes[name] = hexOf(sha256(bytes));
    return jsonDecode(utf8.decode(bytes)) as Map;
  }

  final v = read('stardust_v2'), links = read('stardust_bridge');
  final locks = read('stardust_locks');
  final buckets = read('stardust'), handles = read('handles');
  check(
    buckets['v'] == 1 &&
        buckets['held'] is Map &&
        buckets['debt'] is Map &&
        buckets['bound'] is Map &&
        handles['souls'] is Map &&
        handles['links'] is Map,
    'Missing balances',
  );
  check(
    links['v'] == 1 && links['scanOf'] == '10143|0x8df96ad3f991b50a23d94b5ab51ed87a266b5adb|0x930e25719b31b4ff3f3f6169518409bfd3fe2693',
    'Unexpected legacy chain',
  );
  check(v['v'] == 2 && v['scanOf'] == _source && v['scanned'] == snapshotBlock, 'Snapshot must be at the last reconciled testnet block');
  check(v['stopped'] == null && links['stopped'] == null && (v['planned'] as Map).isEmpty, 'Resolve alarms and account moves first');
  check((v['spends'] as List).every((s) => const {'done', 'failed'}.contains(s['state'])), 'Drain payments and expire open requests');
  check((links['vouchers'] as List).every((m) => const {'claimed', 'returned'}.contains(m['state'])), 'Open v1 vouchers');
  check((links['codes'] as Map).isEmpty && (links['unknown'] as List).isEmpty, 'Reconcile legacy deposits');
  check(locks['v'] == 1 && locks['locks'] is Map && links['wallets'] is Map && v['moved'] is Map, 'Missing retained state');
  for (final row in (locks['locks'] as Map).values) {
    check(row is List && row.every((lock) => lock['n'] is int && lock['n'] > 0 && lock['at'] is int), 'Invalid retained lock');
  }
  for (final name in ['stardust_hold.json', 'stardust_hold_unbooked.jsonl']) {
    final f = File('${source.path}/$name');
    check(!f.existsSync() || f.lengthSync() == 0, 'Review escrow before cutover');
  }
  final waiting = <Map>[];
  for (final m in v['mints'] as List) {
    if (m['state'] == 'claimed') continue;
    check(
      m['state'] == 'waiting' &&
          m['sig'] == null &&
          m['tx'] == null &&
          m['id'] == null &&
          (m['ids'] as List).isEmpty &&
          m['bonus'] == null &&
          m['notBefore'] > 0,
      'Resolve all in-flight vouchers',
    );
    waiting.add(m as Map);
  }
  // Preserve wallet history. The old completed payouts are already represented
  // by the token snapshot and must never enter the new mint queue.
  final nextLinks = {...links, 'scanOf': network, 'scanned': first - 1, 'credited': [], 'alarmed': [], 'vouchers': []};
  final next = {...v, 'scanOf': network, 'scanned': first - 1, 'spends': [], 'alarmed': [], 'mints': waiting};
  for (final item in hashes.entries) {
    check(item.value == hexOf(sha256(File('${source.path}/${item.key}.json').readAsBytesSync())), 'Source changed while staging');
  }
  dest.createSync();
  void write(String name, Map value) {
    final file = File('${dest.path}/$name.json')..createSync(exclusive: true);
    file.writeAsStringSync(jsonEncode(value), flush: true);
  }

  write('stardust_bridge', nextLinks);
  write('stardust_v2', next);
  write('stardust_import', {'network': network, 'testnetBlock': snapshotBlock, 'firstMainnetBlock': first});
  write('audit', {'network': network, 'testnetBlock': snapshotBlock, 'sourceSha256': hashes, 'deferred': waiting.length});
}

void main(List<String> args) {
  if (args.length != 6) throw ArgumentError('SOURCE NEW_DIRECTORY TOKEN BRIDGE FIRST_MAINNET_BLOCK SNAPSHOT_BLOCK');
  stage(Directory(args[0]), Directory(args[1]), args[2], args[3], int.parse(args[4]), int.parse(args[5]));
  stdout.writeln('Staged for review only. The original ledger is unchanged.');
}
