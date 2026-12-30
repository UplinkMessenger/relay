// Checks a private copy of staged accounting files as the service user.
// No HTTP listener, ledger writes, vouchers, signatures or transactions.
import 'dart:io';

import 'package:ghost_relay/relay_proofs.dart';
import 'package:ghost_relay/stardust_bridge.dart';
import 'package:ghost_relay/stardust_mainnet.dart';
import 'package:ghost_relay/stardust_v2.dart';

Future<void> main(List<String> args) async {
  if (args.length != 1) throw ArgumentError('STAGED_LEDGER');
  final env = Platform.environment;
  if (env['GHOST_STARDUST'] != '1' ||
      env['GHOST_STARDUST_LOCKS'] != '1' ||
      env['GHOST_STARDUST_LAUNCH'] != '1' ||
      env['GHOST_STARDUST_CHAIN'] != '143' ||
      env.containsKey('GHOST_STARDUST_FREEZE_BLOCK')) {
    throw StateError('Incomplete mainnet configuration');
  }
  final legacy = StardustConfig.from({
    ...env,
    for (final field in ['TOKEN', 'BRIDGE', 'FROM_BLOCK'])
      'GHOST_STARDUST_$field': env['GHOST_STARDUST_V2_$field'] ?? '',
  });
  final current = StardustV2Config.from(env, legacy);
  if (current == null) throw StateError('Missing production configuration');
  if (env['GHOST_REWARDS'] == '1' && env['GHOST_PROOFS'] != '1') {
    throw StateError('Mainnet relay rewards require the proofs keeper');
  }
  if (env['GHOST_PROOFS'] == '1') {
    final proofs = ProofsConfig.from(env);
    if (proofs == null ||
        proofs.watchers.isEmpty ||
        env['GHOST_REWARDS'] != '1') {
      throw StateError('Mainnet proofs keeper configuration required');
    }
    await verifyMainnetProofs(proofs, current.payer, RpcChainV2(current.rpc));
  }
  await verifyMainnetStardust(current, env, Directory(args.single));
  stdout.writeln('Stardust mainnet preflight passed. No changes made.');
}
