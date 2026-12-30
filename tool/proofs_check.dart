import 'dart:convert';
import 'dart:io';

import 'package:ghost_relay/eip712.dart';
import 'package:ghost_relay/relay_proofs.dart';
import 'package:ghost_relay/stardust_bridge.dart' show RpcChain;
import 'package:ghost_relay/stardust_v2.dart' show RpcChainV2;

/// Checks one day of relay rewards against what is on Monad (lib/relay_proofs.dart; the app's docs/payments/relay-proofs.md).
/// Anyone can run it: it needs no key, reads only public answers, and sends nothing.
///
///     dart run tool/proofs_check.dart 2026-12-14 [--from https://deepspaceshipping.co] [--rpc https://rpc.monad.xyz]
///       [--pool 5000] [--watchers ewr.deepspaceshipping.co,fra.deepspaceshipping.co,…]
///
/// It reads the day as the keeper serves it (`<from>/proofs/<day>`), and from the chain the roots the contract holds for
/// it and the quorum, then checks: every watcher's root is made from its leaves and signed by its key; those roots are
/// the ones the contract took; the payouts are the ones it took; each payout's count of watchers is what their leaves
/// say; nothing was paid to a relay fewer than the quorum saw up, or more than the keeper's own count earns, or more
/// than the pool in all. With `--watchers`, each watcher's own day (`/proofs/watch/<day>`) is held to what the keeper
/// posted for it, so a watcher left out, or a different day put in its place, shows.
///
/// Exits 0 where everything holds, 1 where something does not (each said), 2 where it could not be read.
Future<void> main(List<String> args) async {
  String option(String name, String or) {
    final i = args.indexOf('--$name');
    return i >= 0 && i + 1 < args.length ? args[i + 1] : or;
  }

  final day = args.firstWhere((a) => RegExp(r'^\d{4}-\d\d-\d\d$').hasMatch(a), orElse: () => '');
  if (day.isEmpty) {
    stderr.writeln('usage: dart run tool/proofs_check.dart <YYYY-MM-DD> [--from https://deepspaceshipping.co] [--rpc …] [--pool n] [--watchers host,…]');
    exit(2);
  }
  final from = option('from', 'https://deepspaceshipping.co');
  final rpc = option('rpc', 'https://rpc.monad.xyz');
  final pool = int.tryParse(option('pool', ''));
  final j = await ProofFetch.get(Uri.parse('$from/proofs/$day'), most: 8 << 20);
  if (j == null) {
    stderr.writeln('$from/proofs/$day did not answer');
    exit(2);
  }
  final n = ProofWords.dayNumber(day);
  final domain = ProofWords.verificationDomain(j, n);
  if (domain == null) {
    stderr.writeln('The served day or signature domain does not match this release.');
    exit(1);
  }
  const contract = ProofWords.contract, chainId = ProofWords.chain;
  final chain = RpcChainV2([rpc], post: (url, body) => RpcChain.postTo(url, body));
  final said = await chain.ask('eth_chainId', const []);
  if (said == null || said.isEmpty || int.tryParse((said.first as String).substring(2), radix: 16) != chainId) {
    stderr.writeln('$rpc is not chain $chainId');
    exit(2);
  }
  List<int>? word(BigInt? v) => v == null || v == BigInt.zero ? null : ProofWords.word(v);
  final watchersRoot = word(await chain.read(contract, ProofWords.watchersRootCall(n)));
  final payoutRoot = word(await chain.read(contract, ProofWords.payoutRootCall(n)));
  final quorum = await chain.read(contract, ProofWords.quorumCall());
  if (quorum == null) {
    stderr.writeln('the contract at $contract could not be read');
    exit(2);
  }
  final requiredQuorum = n < ProofWords.firstDay ? 5 : quorum.toInt();
  final problems = ProofCheck.day(j, domain: domain, chainWatchersRoot: watchersRoot, chainPayoutRoot: payoutRoot, quorum: requiredQuorum, pool: pool);

  final posted = {for (final w in (j['watchers'] as List? ?? const [])) '${(w as Map)['watcher']}': w};
  for (final host in option('watchers', '').split(',').where((h) => h.trim().isNotEmpty)) {
    final own = await ProofFetch.get(Uri.parse('https://${host.trim()}/proofs/watch/$day'), most: 4 << 20);
    final w = ProofCheck.watcherDay(own, n, domain);
    if (w == null) {
      problems.add('$host: no signed day of its own');
      continue;
    }
    final p = posted[w.watcher];
    if (p == null) {
      problems.add('$host (${w.watcher}): signed a day the keeper did not post');
    } else if ('${p['root']}' != Eip712.hex0x(w.root)) {
      problems.add('$host (${w.watcher}): the keeper posted another root than it signed');
    }
  }

  final rows = (j['payouts'] as Map?)?['rows'] as List? ?? const [];
  stdout.writeln('$day: ${posted.length} watchers, ${rows.length} relays, ${(j['payouts'] as Map?)?['total'] ?? 0} Stardust paid, quorum $requiredQuorum; contract $contract on chain $chainId');
  if (problems.isEmpty) {
    stdout.writeln('Everything holds.');
    exit(0);
  }
  for (final p in problems) {
    stdout.writeln('✗ $p');
  }
  stdout.writeln(jsonEncode({'problems': problems.length}));
  exit(1);
}
