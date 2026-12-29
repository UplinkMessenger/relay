import 'package:ghost_relay/handles.dart';
import 'package:test/test.dart';

void main() {
  test('90 days for existing holders, then unclaimed bases only, no automatic takeover', () async {
    final start = DateTime.utc(2027, 1, 1);
    var clock = start.subtract(const Duration(days: 1));
    final directory = Handles(
      now: () => clock,
      config: HandlesConfig(
        collectibles: true,
        taggedNames: true,
        registrationStart: start.millisecondsSinceEpoch,
        trustedNames: const ['publisher'],
      ),
    )..load();
    addTearDown(directory.save);
    Future<Map> claim(String name) async {
      late Map reply;
      await directory.said('maya', {'dir': 'claim', 'name': name}, (said) => reply = said, 'key');
      return reply;
    }
    Map ask(String? id, String name, [String op = 'lookup']) => directory.collectible(id, 'test', name, op);
    expect((await claim('maya'))['ok'], true);
    expect(ask('maya', 'maya', 'reserve')['err'], 'disabled');
    clock = start;
    expect(ask('maya', 'maya', 'reserve')['status'], 'held');
    expect(ask('other', 'maya', 'reserve')['err'], 'unavailable');
    expect(ask(null, 'newname')['status'], 'priority');
    expect(ask('other', 'newname', 'reserve')['err'], 'priority');
    expect((await claim('newname'))['err'], 'tagged');
    expect(ask(null, 'publisher')['status'], 'protected');
    clock = start.add(const Duration(days: 90)).subtract(const Duration(milliseconds: 1));
    expect(ask(null, 'newname')['status'], 'priority');
    clock = clock.add(const Duration(milliseconds: 1));
    expect(ask('other', 'newname', 'reserve')['status'], 'held');
    expect(ask('other', 'maya', 'reserve')['err'], 'unavailable');
    expect(directory.ownsName('maya', 'maya'), true);
    expect((await claim('later'))['err'], 'tagged');
  });
}
