import 'dart:ffi';
import 'dart:io';
import 'dart:isolate';

import 'package:ffi/ffi.dart';
import 'package:otzaria/external_reader/local_volume_binding.dart';
import 'package:path/path.dart' as p;
import 'package:win32/win32.dart';

/// Strict Windows volume identity: no path/label fallback. Win32 6.4.0
/// and ffi 2.2.0 are already pinned dependencies.
final class WindowsLocalVolumeIdentitySource implements LocalVolumeIdentitySource {
  static const _capacity = 32768;
  static final _guidPattern = RegExp(
    r'^\\\\\?\\VOLUME\{[0-9A-F]{8}-[0-9A-F]{4}-[0-9A-F]{4}-[0-9A-F]{4}-[0-9A-F]{12}\}\\$',
  );

  @override
  Future<LocalVolumeMount?> identify(String canonicalDirectory) async {
    if (!Platform.isWindows || !p.isAbsolute(canonicalDirectory) ||
        p.isRootRelative(canonicalDirectory) ||
        canonicalDirectory.contains('\u0000')) {
      return null;
    }
    try {
      return await Isolate.run(() => _identify(canonicalDirectory));
    } on Exception {
      return null;
    }
  }

  @override
  Future<List<LocalVolumeMount>> mountsFor(String identity) async {
    if (!Platform.isWindows || !identity.startsWith('windows:')) {
      return const [];
    }
    final parts = identity.split(':');
    if (parts.length != 3 || !_guidPattern.hasMatch(parts[1])) {
      return const [];
    }
    final serial = int.tryParse(parts[2]);
    if (serial == null || serial < 0 || serial > 0xffffffff ||
        serial.toString() != parts[2]) {
      return const [];
    }
    // The persisted identity is case-normalized for equality. The native
    // mount manager expects the literal Volume prefix, not VOLUME.
    final guid = parts[1].replaceFirst('VOLUME', 'Volume');
    try {
      return await Isolate.run(() => _mounts(guid, identity));
    } on Exception {
      return const [];
    }
  }

  static LocalVolumeMount? _identify(String directory) => using((arena) {
    final mount = PWSTR(arena<Uint16>(_capacity).cast());
    if (!GetVolumePathName(arena.pcwstr(directory), mount, _capacity).value) {
      return null;
    }
    final volume = PWSTR(arena<Uint16>(64).cast());
    if (!GetVolumeNameForVolumeMountPoint(PCWSTR(mount), volume, 64).value) {
      return null;
    }
    final guidPath = volume.toDartString();
    final guid = guidPath.toUpperCase();
    if (!_guidPattern.hasMatch(guid)) {
      return null;
    }
    final serial = arena<Uint32>();
    // A disappearing removable volume must not open a system error dialog.
    // Keep the thread-mode change synchronous and restore it in finally.
    final previousMode = arena<Uint32>();
    if (!SetThreadErrorMode(SEM_FAILCRITICALERRORS, previousMode).value) {
      return null;
    }
    var readable = false;
    try {
      readable = GetVolumeInformation(
        arena.pcwstr(guidPath), null, 0, serial, null, null, null, 0,
      ).value;
    } finally {
      if (!SetThreadErrorMode(THREAD_ERROR_MODE(previousMode.value), null).value) {
        readable = false;
      }
    }
    if (!readable) {
      return null;
    }
    final root = p.normalize(
      Directory(mount.toDartString()).resolveSymbolicLinksSync(),
    );
    // The mount may have changed while reading the volume metadata. Verify
    // the original mount still maps to this GUID before returning.
    if (!GetVolumeNameForVolumeMountPoint(PCWSTR(mount), volume, 64).value ||
        volume.toDartString().toUpperCase() != guid) {
      return null;
    }
    return (identity: 'windows:$guid:${serial.value}', root: root);
  });

  static List<LocalVolumeMount> _mounts(String guid, String identity) =>
      using((arena) {
        final buffer = arena<Uint16>(_capacity);
        final returned = arena<Uint32>();
        if (!GetVolumePathNamesForVolumeName(
          arena.pcwstr(guid), PWSTR(buffer.cast()), _capacity, returned,
        ).value || returned.value < 2 || returned.value > _capacity) {
          return const <LocalVolumeMount>[];
        }
        // MULTI_SZ is a bounded series of UTF-16 strings followed by NUL.
        final units = buffer.asTypedList(returned.value);
        final results = <LocalVolumeMount>[];
        var start = 0;
        for (var i = 0; i < units.length; i++) {
          if (units[i] != 0) {
            continue;
          }
          if (i == start) {
            return results;
          }
          if (results.length >= LocalVolumeBinding.maxMountCandidates) {
            return const <LocalVolumeMount>[];
          }
          final root = String.fromCharCodes(units.sublist(start, i));
          start = i + 1;
          if (!p.isAbsolute(root) || p.isRootRelative(root)) {
            return const <LocalVolumeMount>[];
          }
          results.add((identity: identity, root: root));
        }
        // Malformed or truncated MULTI_SZ must not produce partial matches.
        return const <LocalVolumeMount>[];
      });
}
