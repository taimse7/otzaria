import 'dart:convert';

import 'package:otzaria/external_reader/local_volume_binding.dart';
import 'package:otzaria/plugins/repository/plugin_registry_repository.dart';
import 'package:path/path.dart' as p;

/// A saved UI preference, never proof of volume identity or read permission.
/// A trusted reader must revalidate both before activating restored storage.
typedef ExternalStoragePreference = ({
  String path,
  bool isDriveRoot,
});

/// Host-owned preference storage in the existing plugin database. No general
/// filesystem grant is created and no book files are read or written here.
final class ExternalStoragePreferences {
  ExternalStoragePreferences(this._repository, {
    required this.pluginId,
    required this.provider,
  }) {
    if (pluginId.trim().isEmpty ||
        !const {'otzar', 'hebrewbooks'}.contains(provider)) {
      throw ArgumentError('Invalid storage preference identity');
    }
  }

  final PluginRegistryRepository _repository;
  final String pluginId;
  final String provider;

  static const _namespace = '_internal';
  String get _key => 'external_reader_storage_v1:$provider';

  static bool _valid(String path) =>
      path.isNotEmpty && !path.contains('\u0000') && p.isAbsolute(path);

  Future<ExternalStoragePreference?> load() async {
    if (!await _repository.getIsEnabled(pluginId)) return null;
    final raw = await _repository.getKV(pluginId, _namespace, _key);
    if (raw == null || !await _repository.getIsEnabled(pluginId)) return null;
    try {
      return switch (jsonDecode(raw)) {
        {'path': final String path, 'isDriveRoot': final bool root}
            when _valid(path) => (path: path, isDriveRoot: root),
        _ => null,
      };
    } on FormatException {
      return null;
    }
  }

  /// Call only after a trusted user selection has been accepted. The reader
  /// serializes mutations; this store does not activate or authorize a path.
  Future<bool> save(ExternalStoragePreference preference) async {
    if (!_valid(preference.path) ||
        !await _repository.getIsEnabled(pluginId)) {
      return false;
    }
    await _repository.setKV(pluginId, _namespace, _key, jsonEncode({
      'path': preference.path,
      'isDriveRoot': preference.isDriveRoot,
    }));
    return true;
  }

  /// Persist the preference and its verified volume binding together.
  /// The caller still owns authorization and serialization of mutations.
  Future<bool> saveBound(
    ExternalStoragePreference preference,
    LocalVolumeBinding binding,
  ) async {
    if (!_valid(preference.path) ||
        preference.isDriveRoot != binding.isDriveRoot ||
        !await _repository.getIsEnabled(pluginId)) {
      return false;
    }
    await _repository.setKV(pluginId, _namespace, _key, jsonEncode({
      'path': preference.path,
      'isDriveRoot': preference.isDriveRoot,
      'volumeBinding': binding.toJson(),
    }));
    return true;
  }

  Future<({ExternalStoragePreference preference, LocalVolumeBinding binding})?>
  loadBound() async {
    if (!await _repository.getIsEnabled(pluginId)) {
      return null;
    }
    final raw = await _repository.getKV(pluginId, _namespace, _key);
    if (raw == null || !await _repository.getIsEnabled(pluginId)) {
      return null;
    }
    try {
      if (jsonDecode(raw) case {
        'path': final String path,
        'isDriveRoot': final bool rootMode,
        'volumeBinding': final Object? rawBinding,
      }) {
        final binding = LocalVolumeBinding.fromJson(rawBinding);
        if (_valid(path) && binding != null && binding.isDriveRoot == rootMode) {
          return (preference: (path: path, isDriveRoot: rootMode), binding: binding);
        }
      }
    } on FormatException {
      return null;
    }
    return null;
  }

  Future<void> clear() => _repository.removeKV(pluginId, _namespace, _key);
}
