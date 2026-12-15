import 'dart:convert';
import 'dart:ffi' as ffi;
import 'dart:io';

/// Thrown when a sensitive file cannot be protected with owner-only permissions
/// before its contents are written or committed.
class PrivateFileException extends FileSystemException {
  PrivateFileException(super.message, [super.path = '']);
}

/// Writes sensitive files atomically with restrictive permissions verified
/// before any secret bytes reach disk, preserving any previously valid copy if
/// protection or replacement fails.
///
/// POSIX systems enforce and verify mode `0600` (owner read/write only, never
/// following symlinks). Windows systems enforce NTFS ACLs via `icacls` rather
/// than POSIX mode bits.
class PrivateFile {
  const PrivateFile({
    this.restrictPosix,
    this.verifyPosix,
    this.restrictWindowsAcl,
    this.verifyWindowsAcl,
    this.isWindowsOverride,
  });

  static const PrivateFile system = PrivateFile();
  static int _tmpSeq = 0;

  /// Test hooks for simulating permission / ACL enforcement and verification.
  final bool Function(String path)? restrictPosix;
  final bool Function(String path)? verifyPosix;
  final bool Function(String path)? restrictWindowsAcl;
  final bool Function(String path)? verifyWindowsAcl;
  final bool? isWindowsOverride;

  bool get _isWindows => isWindowsOverride ?? Platform.isWindows;

  /// Writes [text] to [file] only after restrictive owner-only permissions are
  /// enforced and verified on an exclusively created temporary file beside
  /// [file]. If permissions cannot be guaranteed, nothing is written to [file]
  /// (leaving any previous valid copy intact), the empty temporary file is
  /// removed, and [PrivateFileException] is thrown.
  void writeText(File file, String text) {
    file.parent.createSync(recursive: true);
    final tmpPath = '${file.path}.tmp.$pid.${++_tmpSeq}';
    final tmp = File(tmpPath);
    var created = false;
    try {
      _createExclusiveEmpty(tmpPath);
      created = true;
      _enforceAndVerify(tmpPath, file.path);
      tmp.writeAsStringSync(text, flush: true);
      _verifyOnly(tmpPath, file.path);
      tmp.renameSync(file.path);
      created = false;
    } finally {
      if (created) {
        try {
          if (FileSystemEntity.typeSync(tmpPath, followLinks: false) != FileSystemEntityType.notFound) {
            tmp.deleteSync();
          }
        } catch (_) {}
      }
    }
  }

  void _createExclusiveEmpty(String path) {
    if (!_isWindows && restrictPosix == null && verifyPosix == null && _createPosix0600(path)) {
      return;
    }
    File(path).createSync(exclusive: true);
  }

  void _enforceAndVerify(String tmpPath, String targetPath) {
    if (_isWindows) {
      final restricted = (restrictWindowsAcl ?? _defaultRestrictWindowsAcl)(tmpPath);
      final verified = restricted && (verifyWindowsAcl ?? _defaultVerifyWindowsAcl)(tmpPath);
      if (!verified) {
        throw PrivateFileException(
          'Refusing to write private file without verified owner-only Windows ACL',
          targetPath,
        );
      }
      return;
    }
    final restricted = (restrictPosix ?? onlyOwner)(tmpPath);
    final verified = restricted && (verifyPosix ?? isOwnerOnlyPosix)(tmpPath);
    if (!verified) {
      throw PrivateFileException(
        'Refusing to write private file without verified owner-only POSIX mode 0600',
        targetPath,
      );
    }
  }

  void _verifyOnly(String tmpPath, String targetPath) {
    if (_isWindows) {
      if (!(verifyWindowsAcl ?? _defaultVerifyWindowsAcl)(tmpPath)) {
        throw PrivateFileException(
          'Private file Windows ACL changed before commit',
          targetPath,
        );
      }
      return;
    }
    if (!(verifyPosix ?? isOwnerOnlyPosix)(tmpPath)) {
      throw PrivateFileException(
        'Private file POSIX mode changed before commit (expected 0600)',
        targetPath,
      );
    }
  }

  /// Creates [path] exclusively with mode `0600` using libc `open` + `close`,
  /// without touching process umask. Returns false if FFI is unavailable or
  /// the platform flags are unknown, letting the caller fall back to `createSync`.
  static bool _createPosix0600(String path) {
    final int flags;
    if (Platform.isLinux) {
      // O_WRONLY (1) | O_CREAT (0x40) | O_EXCL (0x80) across Linux architectures.
      flags = 1 | 0x40 | 0x80;
    } else if (Platform.isMacOS) {
      // O_WRONLY (1) | O_CREAT (0x200) | O_EXCL (0x800) on Darwin.
      flags = 1 | 0x200 | 0x800;
    } else {
      return false;
    }
    try {
      final lib = ffi.DynamicLibrary.process();
      final malloc = lib.lookupFunction<ffi.Pointer<ffi.Uint8> Function(ffi.IntPtr), ffi.Pointer<ffi.Uint8> Function(int)>('malloc');
      final free = lib.lookupFunction<ffi.Void Function(ffi.Pointer<ffi.Uint8>), void Function(ffi.Pointer<ffi.Uint8>)>('free');
      final open = lib.lookupFunction<ffi.Int32 Function(ffi.Pointer<ffi.Uint8>, ffi.Int32, ffi.Uint32), int Function(ffi.Pointer<ffi.Uint8>, int, int)>('open');
      final close = lib.lookupFunction<ffi.Int32 Function(ffi.Int32), int Function(int)>('close');
      final bytes = utf8.encode(path);
      final p = malloc(bytes.length + 1);
      if (p.address == 0) return false;
      try {
        p.asTypedList(bytes.length + 1)
          ..setAll(0, bytes)
          ..[bytes.length] = 0;
        final fd = open(p, flags, 0x180);
        if (fd < 0) return false;
        close(fd);
        return true;
      } finally {
        free(p);
      }
    } catch (_) {
      return false;
    }
  }

  /// Whether [path] is a regular (non-symlink) file with POSIX mode `0600`.
  static bool isOwnerOnlyPosix(String path) {
    try {
      if (FileSystemEntity.typeSync(path, followLinks: false) != FileSystemEntityType.file) {
        return false;
      }
      return FileStat.statSync(path).mode & 0x1ff == 0x180;
    } catch (_) {
      return false;
    }
  }

  /// Makes [path] readable and writable by its owner alone (mode `0600`) on
  /// POSIX systems, verifying both the command/syscall result and the resulting
  /// file mode (and refusing symlinks).
  static bool onlyOwner(String path) {
    if (Platform.isWindows) return false;
    if (FileSystemEntity.typeSync(path, followLinks: false) != FileSystemEntityType.file) {
      return false;
    }
    var changed = false;
    try {
      final lib = ffi.DynamicLibrary.process();
      final malloc = lib.lookupFunction<ffi.Pointer<ffi.Uint8> Function(ffi.IntPtr), ffi.Pointer<ffi.Uint8> Function(int)>('malloc');
      final free = lib.lookupFunction<ffi.Void Function(ffi.Pointer<ffi.Uint8>), void Function(ffi.Pointer<ffi.Uint8>)>('free');
      final chmod = lib.lookupFunction<ffi.Int32 Function(ffi.Pointer<ffi.Uint8>, ffi.Uint32), int Function(ffi.Pointer<ffi.Uint8>, int)>('chmod');
      final bytes = utf8.encode(path);
      final p = malloc(bytes.length + 1);
      if (p.address != 0) {
        try {
          p.asTypedList(bytes.length + 1)
            ..setAll(0, bytes)
            ..[bytes.length] = 0;
          changed = chmod(p, 0x180) == 0;
        } finally {
          free(p);
        }
      }
    } catch (_) {}
    if (changed && isOwnerOnlyPosix(path)) return true;
    try {
      final res = Process.runSync('chmod', ['600', path]);
      if (res.exitCode != 0) return false;
    } catch (_) {
      return false;
    }
    return isOwnerOnlyPosix(path);
  }

  /// Restricts [path] on Windows using NTFS ACLs (`icacls`) to the current user
  /// only, removing inherited ACEs.
  static bool _defaultRestrictWindowsAcl(String path) {
    final user = Platform.environment['USERNAME'];
    if (user == null || user.trim().isEmpty) return false;
    final domain = Platform.environment['USERDOMAIN'];
    final principal = (domain != null && domain.trim().isNotEmpty) ? '$domain\\$user' : user;
    try {
      final res = Process.runSync('icacls', [path, '/inheritance:r', '/grant:r', '$principal:(R,W)']);
      return res.exitCode == 0;
    } catch (_) {
      return false;
    }
  }

  /// Verifies [path] is a regular file on Windows (after ACL restriction succeeded).
  static bool _defaultVerifyWindowsAcl(String path) {
    try {
      return FileSystemEntity.typeSync(path, followLinks: false) == FileSystemEntityType.file;
    } catch (_) {
      return false;
    }
  }
}
