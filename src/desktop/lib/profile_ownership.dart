import 'dart:ffi';
import 'dart:io';

// Use Windows' one-shot SHA-256 on a bounded, already serialized preference
// or diagnostic. No user file reads and no extra copies of saved credentials.
typedef _Hash = Int32 Function(
  Pointer<Uint16>, Uint32, Pointer<Void>, Pointer<Uint8>, Uint32,
  Pointer<Uint8>, Pointer<Uint32>,
);
typedef _DartHash = int Function(
  Pointer<Uint16>, int, Pointer<Void>, Pointer<Uint8>, int,
  Pointer<Uint8>, Pointer<Uint32>,
);

final _ole = DynamicLibrary.open('ole32.dll');
final _alloc = _ole.lookupFunction<Pointer<Uint8> Function(IntPtr),
    Pointer<Uint8> Function(int)>('CoTaskMemAlloc');
final _free = _ole.lookupFunction<Void Function(Pointer<Uint8>),
    void Function(Pointer<Uint8>)>('CoTaskMemFree');
final _hash = DynamicLibrary.open('crypt32.dll')
    .lookupFunction<_Hash, _DartHash>('CryptHashCertificate2');

// Tag only a newly created temporary file, before the atomic rename. Replaced
// or user-edited files fail the uninstaller's digest check. On filesystems
// without NTFS streams the uninstaller conservatively keeps the settings.
void markProfileFile(File temporary, List<int> bytes) {
  if (!Platform.isWindows || bytes.isEmpty || bytes.length > 16384) return;
  try {
    final buffer = _alloc(52 + bytes.length);
    if (buffer == nullptr) return;
    try {
      final algorithm = buffer.cast<Uint16>();
      algorithm.asTypedList(7).setAll(0, 'SHA256\x00'.codeUnits);
      final length = (buffer + 16).cast<Uint32>()..value = 32;
      final digest = buffer + 20;
      final data = buffer + 52;
      data.asTypedList(bytes.length).setAll(0, bytes);
      if (_hash(algorithm, 0, nullptr, data, bytes.length, digest, length) == 0 ||
          length.value != 32) {
        return;
      }
      final hex = digest.asTypedList(32)
          .map((b) => b.toRadixString(16).padLeft(2, '0')).join();
      File('${temporary.path}:DLDM.Profile.1').writeAsStringSync(hex);
    } finally {
      _free(buffer);
    }
  } on Object {
    // Missing ownership metadata should not prevent saving preferences.
  }
}
