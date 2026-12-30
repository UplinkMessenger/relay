part of 'stardust_v2.dart';

/// The account directory, SMS verifier and signed wallet link are authoritative.
/// An authenticated requester supplies only whether to claim or check status.
class StardustLaunch {
  const StardustLaunch({required this.accountOf, required this.phoneKeyOf});
  final String? Function(String) accountOf, phoneKeyOf;
  static const limit = 1000, amount = 5000;
  static const lock = Duration(days: 90);
  static const source = 'launch-5000-v1';

  String? _tag(String kind, String? value) => value == null || value.isEmpty ? null : Eip712.hex0x(keccak256(utf8.encode('$source|$kind|$value')));
  String? account(String id) => _tag('account', accountOf(id));
  String? phone(String id) => _tag('phone', phoneKeyOf(id));
}

// These fields are private. They never enter an event, response or log.
class _Bonus {
  const _Bonus(this.account, this.phone);
  final String account, phone;
  Map<String, String> json() => {'account': account, 'phone': phone};
  factory _Bonus.read(Map j) => _Bonus(j['account'] as String, j['phone'] as String);
}

extension LaunchClaims on StardustV2 {
  void _validateLaunch(Iterable<_Mint> mints) {
    final users = <String>{}, accounts = <String>{}, phones = <String>{}, wallets = <String>{};
    for (final m in mints) {
      final b = m.bonus;
      if (b == null && m.by != StardustLaunch.source) continue;
      if (config.chainId != 143 ||
          b == null ||
          m.by != StardustLaunch.source ||
          m.n != StardustLaunch.amount ||
          m.at <= 0 ||
          m.notBefore != m.at + StardustLaunch.lock.inMilliseconds ||
          !Eip712.isAddress(m.to) ||
          m.to != m.to.toLowerCase() ||
          m.who.isEmpty ||
          !RegExp(r'^0x[0-9a-f]{64}$').hasMatch(b.account) ||
          !RegExp(r'^0x[0-9a-f]{64}$').hasMatch(b.phone) ||
          !users.add(m.who) ||
          !accounts.add(b.account) ||
          !phones.add(b.phone) ||
          !wallets.add(m.to) ||
          users.length > StardustLaunch.limit ||
          m.key != _slot(users.length) ||
          (m.id != null && m.id != m.key) ||
          !const {'waiting', 'review', 'signed', 'sent', 'claimed'}.contains(m.state)) {
        throw const FormatException('invalid Stardust launch ledger');
      }
    }
  }

  // Stable per slot even on recovery from a stale backup. The bridge permits
  // at most one redemption of that id. Ids contain no user data.
  String _slot(int index) {
    // The token and award program survive the bridge rotation. Existing slots
    // must keep their original IDs. The new signing domain still uses the new bridge.
    final source = _replacement ? '143|${StardustPilot.token}|${StardustPilot.bridge}' : _scanOf;
    return Eip712.hex0x(keccak256(utf8.encode('${StardustLaunch.source}|$source|$index')));
  }

  void freezeLaunch(String id) {
    for (final m in _mints.values) {
      if (m.bonus != null && m.who == id && m.state == 'waiting') {
        m.state = 'review';
        _save();
      }
    }
  }

  bool _launchReady(_Mint m) {
    final rule = launch;
    if (rule == null || config.chainId != 143 || m.state == 'review') return false;
    if (m.state == 'waiting' &&
        (rule.account(m.who) != m.bonus!.account || rule.phone(m.who) != m.bonus!.phone || walletOf(m.who)?.toLowerCase() != m.to)) {
      freezeLaunch(m.who);
      return false;
    }
    return true;
  }

  Map<String, Object?> _launchStatus(String id, {required bool claim}) {
    final rule = launch!;
    final account = rule.account(id), phone = rule.phone(id), wallet = walletOf(id)?.toLowerCase();
    final entries = _mints.values.where((m) => m.bonus != null).toList();
    Map<String, Object?> reply(String state, [_Mint? mine]) => {
      'ok': true,
      'state': state,
      'amount': StardustLaunch.amount,
      'days': StardustLaunch.lock.inDays,
      'remaining': StardustLaunch.limit - entries.length,
      if (mine != null) 'until': mine.notBefore,
    };
    final mine = entries.where((m) => m.who == id || account != null && m.bonus!.account == account && m.state == 'review').firstOrNull;
    if (mine != null) {
      if (mine.state == 'claimed') return reply('paid', mine);
      if (!_launchReady(mine)) return reply('review', mine);
      return reply(_now().millisecondsSinceEpoch < mine.notBefore ? 'locked' : 'pending', mine);
    }
    if (entries.length >= StardustLaunch.limit) return reply('full');
    if (account == null) return reply('account');
    if (phone == null) return reply('phone');
    if (wallet == null || !Eip712.isAddress(wallet) || wallet == '0x0000000000000000000000000000000000000000') return reply('wallet');
    if (entries.any((m) => m.bonus!.account == account || m.bonus!.phone == phone || m.to == wallet)) return reply('used');
    if (!claim) return reply('eligible');
    // Single writer on the account relay. No await between admission and
    // atomic replacement of both the allocation record and the payout job.
    final now = _now().millisecondsSinceEpoch;
    final m = _Mint(
      key: _slot(entries.length + 1),
      who: id,
      to: wallet,
      n: StardustLaunch.amount,
      why: 'Launch bonus',
      by: StardustLaunch.source,
      at: now,
      notBefore: now + StardustLaunch.lock.inMilliseconds,
      bonus: _Bonus(account, phone),
    );
    if (_mints.containsKey(m.key)) throw StateError('duplicate launch slot');
    _mints[m.key] = m;
    try {
      _save();
    } catch (_) {
      _mints.remove(m.key);
      rethrow;
    }
    entries.add(m);
    return reply('locked', m);
  }
}
