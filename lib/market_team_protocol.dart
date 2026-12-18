/// Wire format shared with the standalone relay (market_team_protocol.dart).
/// All addresses in signed messages and approval JSON are lower-case.
abstract final class TeamProtocol {
  static const chain = 10143;
  static const contract = '0xd6748b835132fb58c0cbf7f154bb92f930cd35af';
  static const call = '0xa5de3619'; // admins() -> (chainId, address[])
  static const header = 'x-uplink-review';
  static const lifetime = Duration(minutes: 30);
  static const _domain = 'Uplink plugin marketplace v2\nChain $chain\nTeam $contract';
  static String access(String key, int at) => '$_domain\nReview access for 30 minutes\nDevice $key\nIssued $at';
  static String approve(String id, String version, String sha) => '$_domain\nApprove $id $version\nSHA-256 $sha';
  static String revoke(String id, String sha, int at, String why) => '$_domain\nWithdraw $id\nSHA-256 $sha\nIssued $at\nReason $why';

  // Reject truncated, oversized, noncanonical or wrong-network responses.
  static List<String> decode(String hex) {
    const bad = FormatException('Invalid Team Uplink roster');
    if (hex.length < 194 || hex.length > 194 + 32 * 64 || !RegExp(r'^0x[0-9a-fA-F]+$').hasMatch(hex)) throw bad;
    String word(int index) => hex.substring(2 + 64 * index, 66 + 64 * index).toLowerCase();
    String padded(int value) => value.toRadixString(16).padLeft(64, '0');
    final count = (hex.length - 194) ~/ 64;
    if (hex.length != 194 + count * 64 || word(0) != padded(chain) || word(1) != padded(64) || word(2) != padded(count)) throw bad;
    final admins = <String>{};
    for (var i = 0; i < count; i++) {
      final a = word(3 + i);
      if (!a.startsWith('0' * 24) || a == padded(0) || !admins.add('0x${a.substring(24)}')) throw bad;
    }
    return List.unmodifiable(admins);
  }
}
