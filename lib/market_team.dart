import 'dart:convert';

import 'eip712.dart';
import 'market_team_protocol.dart';
import 'names_chain.dart';
import 'secp256k1.dart';

/// A wallet delegates access to a particular hub key. The hub signature still
/// covers the request, timestamp and body. Publication requires a second,
/// package-specific wallet signature. No password or username grants access.
class MarketTeam {
  MarketTeam({NamesChainRpc? rpc, NamesChainRpc? witness})
      : _providers = rpc == null
            ? [RpcNamesChain(['https://rpc.monad.xyz']), RpcNamesChain(['https://rpc2.monad.xyz'])]
            : [rpc, ?witness];

  final List<NamesChainRpc> _providers;
  Future<List<String>>? _reading;

  // Share concurrent reads (e.g. screenshots), never cache a grant across requests.
  Future<List<String>> _admins() => _reading ??= _read().whenComplete(() => _reading = null);

  Future<List<String>> _read() async {
    final answers = await Future.wait([
      for (final provider in _providers)
        provider.call('0x${'0' * 40}', TeamProtocol.contract, Eip712.unhex(TeamProtocol.call)),
    ]).timeout(const Duration(seconds: 6));
    final roster = TeamProtocol.decode(answers.first.data ?? '');
    for (final answer in answers.skip(1)) {
      if (TeamProtocol.decode(answer.data ?? '').join() != roster.join()) {
        throw const FormatException('Team Uplink providers disagree');
      }
    }
    return roster;
  }

  String? recover(String words, String signature) {
    if (!RegExp(r'^0x[0-9a-f]{130}$').hasMatch(signature)) return null;
    return Secp256k1.signer(utf8.encode(words), Eip712.unhex(signature));
  }

  Future<({String key, int at})?> authorize(String key, String proof, int now) async {
    final parts = proof.split('.');
    if (parts.length != 2) return null;
    final at = int.tryParse(parts.first);
    if (at == null || at > now + 30000 || now - at >= TeamProtocol.lifetime.inMilliseconds) return null;
    final wallet = recover(TeamProtocol.access(key, at), parts.last);
    if (wallet == null || !(await _admins()).contains(wallet)) return null;
    return (key: wallet, at: at);
  }
}
