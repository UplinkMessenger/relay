import 'package:ghost_relay/eip712.dart';
import 'package:ghost_relay/handles.dart';
import 'package:ghost_relay/secp256k1.dart';
import 'package:ghost_relay/username_portal.dart';
import 'package:test/test.dart';

void main() {
  final key = [...List.filled(31, 0), 1];
  final wallet = Secp256k1.addressOfScalar(key);
  var clock = DateTime.utc(2026, 12, 1);
  final h = Handles(
    config: const HandlesConfig(collectibles: true),
    now: () => clock,
  );
  Map ask(String route, Map data) => h.usernameRequest(route, 'test', data);

  Map authorization(String op, {String name = 'maria', String? signedName}) {
    final issued = ask('challenge', {
      'wallet': wallet,
      'action': op,
      'name': name,
    });
    expect(issued['ok'], true);
    expect(issued['chainId'], 143);
    final proof = CheckoutProof(
      signedName ?? name,
      wallet,
      op,
      issued['nonce'] as String,
      issued['deadline'] as int,
    );
    return {
      'nonce': proof.nonce,
      'signature': Eip712.hex0x(Secp256k1.signDigest(key, proof.digest)),
    };
  }

  test(
    'wallet-only reservation, collision with the app, replay and signed cancellation',
    () {
      final signed = authorization('reserve');
      expect(
        ask('confirm', {...signed, 'name': 'other', 'wallet': 'a'})['status'],
        'held',
      );
      expect(ask('confirm', signed)['err'], 'signature');
      expect(
        h.collectible('a', 'elsewhere', 'maria', 'reserve')['err'],
        'unavailable',
      );
      expect(h.collectible('a', 'elsewhere', 'maria', 'cancel')['ok'], false);
      expect(ask('confirm', authorization('cancel'))['status'], 'available');
      expect(
        h.collectible('a', 'elsewhere', 'maria', 'reserve')['status'],
        'held',
      );
      expect(ask('confirm', authorization('reserve'))['err'], 'unavailable');
    },
  );

  test('a proof cannot be moved to another name or used after 90 seconds', () {
    final mismatch = authorization('reserve', name: 'bell', signedName: 'else');
    expect(ask('confirm', mismatch)['err'], 'signature');
    final late = authorization('reserve', name: 'bell');
    clock = clock.add(const Duration(seconds: 90));
    expect(ask('confirm', late)['err'], 'signature');
    expect(ask('lookup', {'name': 'bell'})['status'], 'available');
    expect(
      ask('challenge', {
        'wallet': wallet,
        'name': 'matt',
        'action': 'reserve',
      })['ok'],
      false,
    );
  });
}
