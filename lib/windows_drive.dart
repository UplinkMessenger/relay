// How much room is left on a Windows drive, for the limits in services/relay/lib/traffic.dart.
// On a Mac or Linux that file asks the df command instead.
import 'dart:ffi';
import 'dart:io';
import 'dart:isolate';

typedef _SpaceC = Int32 Function(Pointer<Uint16> folder, Pointer<Uint64> freeToMe, Pointer<Uint64> size, Pointer<Uint64> freeInAll);
typedef _Space = int Function(Pointer<Uint16>, Pointer<Uint64>, Pointer<Uint64>, Pointer<Uint64>);

/// The size of the drive that holds [folder] (or the nearest folder above it that is there), and what this person may
/// still put on it, asked of Windows itself (`GetDiskFreeSpaceExW`): no program is started for it, as PowerShell is
/// (traffic.dart, DriveSpace). Null where Windows doesn't say. On a thread of its own, since a drive asleep or across a
/// network answers when it can. With Dart's own library alone, as everything here ([PrivateFile]).
Future<({int total, int free})?> windowsDriveRoom(String folder, {String library = 'kernel32.dll'}) async {
  try {
    return await Isolate.run(() => _ask(folder, library));
  } catch (_) {
    return null;
  }
}

({int total, int free})? _ask(String folder, String library) {
  final kernel = DynamicLibrary.open(library);
  // A card reader with no card in it says so in the answer, not in a window over the app (SEM_FAILCRITICALERRORS); the
  // thread is left as it was found.
  final mode = kernel.lookupFunction<Int32 Function(Uint32, Pointer<Uint32>), int Function(int, Pointer<Uint32>)>('SetThreadErrorMode');
  final was = kernel.lookupFunction<Uint32 Function(), int Function()>('GetThreadErrorMode')();
  mode(was | 1, nullptr);
  try {
    return _room(kernel, folder);
  } finally {
    mode(was, nullptr);
  }
}

({int total, int free})? _room(DynamicLibrary kernel, String folder) {
  var at = Directory(folder);
  while (!at.existsSync() && at.parent.path != at.path) {
    at = at.parent;
  }
  // The name ends in a backslash, as it must for a drive across a network.
  final name = at.path.endsWith(r'\') ? at.path : '${at.path}\\';
  final alloc = kernel.lookupFunction<Pointer<Uint8> Function(Uint32, Size), Pointer<Uint8> Function(int, int)>('LocalAlloc');
  final release = kernel.lookupFunction<Pointer<Void> Function(Pointer<Uint8>), Pointer<Void> Function(Pointer<Uint8>)>('LocalFree');
  // The two answers, eight bytes each, then the name in UTF-16 and the zero that ends it: LPTR gives it zeroed.
  final memory = alloc(0x40, 16 + 2 * (name.length + 1));
  if (memory == nullptr) return null;
  try {
    final free = memory.cast<Uint64>(), size = free + 1, folderName = (free + 2).cast<Uint16>();
    folderName.asTypedList(name.length).setAll(0, name.codeUnits);
    if (kernel.lookupFunction<_SpaceC, _Space>('GetDiskFreeSpaceExW')(folderName, free, size, nullptr) == 0) return null;
    return (total: size.value, free: free.value);
  } finally {
    release(memory);
  }
}
