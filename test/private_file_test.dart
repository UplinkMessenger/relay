import 'dart:io';

import 'package:ghost_relay/federation.dart';
import 'package:ghost_relay/private_file.dart';
import 'package:test/test.dart';

/// Audit #9 (relay server part): refuse to write sensitive files (such as `relay-key.json`) when restrictive owner-only
/// permissions cannot be enforced and verified, preserving any previously valid copy and distinguishing POSIX modes
/// from Windows ACLs.
void main() {
  late Directory dir;
  setUp(() => dir = Directory.systemTemp.createTempSync('ghost-private-file-'));
  tearDown(() => dir.deleteSync(recursive: true));

  test('refuses to write secret bytes when POSIX chmod fails, leaving no target or temp file', () {
    final target = File('${dir.path}/relay-key.json');
    final writer = PrivateFile(
      isWindowsOverride: false,
      restrictPosix: (_) => false,
      verifyPosix: (_) => true,
    );

    expect(() => writer.writeText(target, '{"scalar":"secret"}'), throwsA(isA<PrivateFileException>()));
    expect(target.existsSync(), isFalse);
    expect(dir.listSync(), isEmpty, reason: 'temporary file must be cleaned up');
  });

  test('refuses to write secret bytes when POSIX mode verification fails and preserves previous valid file', () {
    final target = File('${dir.path}/relay-key.json')..writeAsStringSync('{"v":1,"valid":"previous"}');
    final writer = PrivateFile(
      isWindowsOverride: false,
      restrictPosix: (_) => true,
      verifyPosix: (_) => false,
    );

    expect(() => writer.writeText(target, '{"v":1,"scalar":"new-secret"}'), throwsA(isA<PrivateFileException>()));
    expect(target.readAsStringSync(), '{"v":1,"valid":"previous"}');
    expect(dir.listSync().map((e) => e.path.split('/').last), ['relay-key.json']);
  });

  test('refuses to commit if POSIX verification fails after writing bytes and cleans up temp file', () {
    final target = File('${dir.path}/relay-key.json')..writeAsStringSync('previous');
    var verifyCalls = 0;
    final writer = PrivateFile(
      isWindowsOverride: false,
      restrictPosix: (_) => true,
      verifyPosix: (_) => ++verifyCalls == 1,
    );

    expect(() => writer.writeText(target, 'new-secret'), throwsA(isA<PrivateFileException>()));
    expect(verifyCalls, 2);
    expect(target.readAsStringSync(), 'previous');
    expect(dir.listSync().map((e) => e.path.split('/').last), ['relay-key.json']);
  });

  test('distinguishes Windows ACL path from POSIX mode path', () {
    final target = File('${dir.path}/win-secret.json')..writeAsStringSync('old');
    var posixCalled = false;
    var winRestrictCalled = false;
    var winVerifyCalls = 0;

    final failingWin = PrivateFile(
      isWindowsOverride: true,
      restrictPosix: (_) {
        posixCalled = true;
        return true;
      },
      restrictWindowsAcl: (_) {
        winRestrictCalled = true;
        return false;
      },
      verifyWindowsAcl: (_) => true,
    );

    expect(() => failingWin.writeText(target, 'secret'), throwsA(isA<PrivateFileException>()));
    expect(posixCalled, isFalse);
    expect(winRestrictCalled, isTrue);
    expect(target.readAsStringSync(), 'old');

    final passingWin = PrivateFile(
      isWindowsOverride: true,
      restrictWindowsAcl: (_) => true,
      verifyWindowsAcl: (_) {
        winVerifyCalls++;
        return true;
      },
    );
    passingWin.writeText(target, 'updated');
    expect(winVerifyCalls, 2);
    expect(target.readAsStringSync(), 'updated');
  });

  test('Federation refuses to persist relay-key.json in insecure mode and keeps key in memory only', () {
    final insecureWriter = PrivateFile(
      isWindowsOverride: false,
      restrictPosix: (_) => false,
      verifyPosix: (_) => false,
    );
    final fed = Federation(
      dataDir: dir,
      config: const FedConfig(mode: FedMode.open),
      privateFile: insecureWriter,
    );

    expect(fed.keyPersisted, isFalse);
    expect(fed.keyPersistError, isNotNull);
    expect(File('${dir.path}/relay-key.json').existsSync(), isFalse);
    expect(dir.listSync(), isEmpty, reason: 'no insecure key file or temp file written');
    expect(fed.id, hasLength(32), reason: 'ephemeral in-memory key remains functional until stop');
  });

  test('POSIX onlyOwner rejects symlinks and enforces mode 0600 on regular files', () {
    if (Platform.isWindows) return markTestSkipped('POSIX modes do not apply on Windows');
    final real = File('${dir.path}/real')..writeAsStringSync('ok');
    final link = Link('${dir.path}/sym')..createSync(real.path);
    expect(Federation.onlyOwner(link.path), isFalse);
    expect(Federation.onlyOwner(real.path), isTrue);
    expect(real.statSync().mode & 0x1ff, 0x180);
  });
}
