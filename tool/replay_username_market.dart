import 'dart:io';
import 'package:ghost_relay/premium_names.dart';

// Read-only replay of public logs. Run with an empty, private cache directory.
Future<void> main(List<String> args) async {
  if (args.length != 1) throw ArgumentError('Provide a checkpoint folder');
  final dir = Directory(args.single)..createSync(recursive: true);
  final market = PremiumMarket.mainnet(
    PremiumDeployment.from({
      'GHOST_COLLECTIBLE_CONTRACT':
          '0x914c2cc6966be297b95217a4eac0799e6896afbf',
      'GHOST_COLLECTIBLE_DIRECTORY':
          '0xc7d1a734ebe3dfffa1327dcfaa1df4558a13d8ea',
      'GHOST_COLLECTIBLE_FROM_BLOCK': '135101268',
      'GHOST_COLLECTIBLE_RPC': 'https://rpc2.monad.xyz,https://rpc.monad.xyz',
    })!,
    dir,
  )!;
  var stuck = 0;
  while (!market.ready && stuck < 5) {
    final before = market.height;
    try {
      await market.tick(reportFailure: true);
    } catch (e, trace) {
      stderr.writeln(
        'Public archive unavailable (${e.runtimeType}). ${trace.toString().split("\n").take(4).join(" ")}',
      );
    }
    stdout.writeln('Verified through ${market.height}. Ready ${market.ready}.');
    if (before == market.height && !market.ready) {
      stuck++;
      await Future<void>.delayed(const Duration(seconds: 4));
    } else {
      stuck = 0;
    }
  }
  if (!market.ready)
    throw StateError('Unable to reach a recent finalized head');
  for (final kind in ['events', 'listings']) {
    final result = market.page({'kind': kind, 'limit': 50}, (_) => null)!;
    stdout.writeln(
      '$kind first page includes ${(result['items'] as List).length} records at ${result['finalizedBlock']}.',
    );
  }
  market.stop();
}
