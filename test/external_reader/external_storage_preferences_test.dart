import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:otzaria/external_reader/external_storage_preferences.dart';
import 'package:otzaria/external_reader/local_volume_binding.dart';
import 'package:otzaria/plugins/repository/plugin_registry_repository.dart';
import 'package:path/path.dart' as p;

class _Repository extends Mock implements PluginRegistryRepository {
  final values = <(String, String, String), String>{};
  bool enabled = true;

  @override
  Future<bool> getIsEnabled(String pluginId) async => enabled;

  @override
  Future<String?> getKV(String pluginId, String namespace, String key) async =>
      values[(pluginId, namespace, key)];

  @override
  Future<void> setKV(
    String pluginId, String namespace, String key, String valueJson,
  ) async {
    values[(pluginId, namespace, key)] = valueJson;
  }

  @override
  Future<void> removeKV(String pluginId, String namespace, String key) async {
    values.remove((pluginId, namespace, key));
  }
}

void main() {
  final path = p.join(Directory.systemTemp.path, 'selected-books');
  late _Repository repo;
  late ExternalStoragePreferences store;

  setUp(() {
    repo = _Repository();
    store = ExternalStoragePreferences(repo, pluginId: 'reader', provider: 'otzar');
  });

  test('saved preference restores without filesystem scan and is host scoped', () async {
    final selected = (path: path, isDriveRoot: true);
    expect(await store.load(), isNull);
    expect(await store.save(selected), isTrue);
    expect(repo.values.keys.single.$2, '_internal');
    final restored = ExternalStoragePreferences(repo, pluginId: 'reader', provider: 'otzar');
    expect(await restored.load(), selected);
    final other = ExternalStoragePreferences(repo, pluginId: 'other', provider: 'otzar');
    final provider = ExternalStoragePreferences(repo, pluginId: 'reader', provider: 'hebrewbooks');
    expect(await other.load(), isNull);
    expect(await provider.load(), isNull);
    await restored.clear();
    expect(await store.load(), isNull);
  });

  test('bound preference is atomic and legacy path is not a binding', () async {
    final preference = (path: path, isDriveRoot: true);
    final binding = LocalVolumeBinding.fromJson({
      'version': 1,
      'identity': 'volume-A',
      'relativeSelection': '.',
      'relativeBooks': 'books',
      'isDriveRoot': true,
    })!;
    expect(await store.save(preference), isTrue);
    expect(await store.loadBound(), isNull);
    expect(await store.saveBound(preference, binding), isTrue);
    expect(repo.values, hasLength(1));
    final restored = await store.loadBound();
    expect(restored?.preference, preference);
    expect(restored?.binding.toJson(), binding.toJson());
    expect(await store.load(), preference);
    expect(await store.saveBound((path: path, isDriveRoot: false), binding), isFalse);
    repo.enabled = false;
    expect(await store.loadBound(), isNull);
    repo.enabled = true;
    await store.clear();
    expect(await store.loadBound(), isNull);
  });

  test('relative and malformed values are rejected, disabled plugin cannot restore or save', () async {
    expect(await store.save((path: 'relative', isDriveRoot: false)), isFalse);
    expect(repo.values, isEmpty);
    expect(await store.save((path: path, isDriveRoot: false)), isTrue);
    repo.enabled = false;
    expect(await store.load(), isNull);
    expect(await store.save((path: path, isDriveRoot: true)), isFalse);
    repo.enabled = true;
    expect(await store.load(), (path: path, isDriveRoot: false));
    repo.values[repo.values.keys.single] = 'not json';
    expect(await store.load(), isNull);
  });
}
