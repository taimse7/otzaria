import 'dart:async';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:otzaria/external_reader/external_page_reader.dart';
import 'package:otzaria/external_reader/external_storage_preferences.dart';
import 'package:otzaria/external_reader/local_volume_binding.dart';
import 'package:otzaria/external_reader/registered_local_book_reader.dart';
import 'package:otzaria/external_reader/selected_local_book_reader.dart';
import 'package:otzaria/plugins/repository/plugin_registry_repository.dart';
import 'package:path/path.dart' as p;

class _Repository extends Mock implements PluginRegistryRepository {
  bool enabled = true;
  String? saved;
  Completer<void>? saving;
  Completer<void>? saveGate;

  @override
  Future<bool> getIsEnabled(String pluginId) async => enabled;

  @override
  Future<String?> getKV(String pluginId, String namespace, String key) async =>
      saved;

  @override
  Future<void> setKV(
    String pluginId, String namespace, String key, String valueJson,
  ) async {
    saving?.complete();
    final gate = saveGate;
    if (gate != null) {
      await gate.future;
    }
    saved = valueJson;
  }

  @override
  Future<void> removeKV(String pluginId, String namespace, String key) async {
    saved = null;
  }
}

class _Volume implements LocalVolumeIdentitySource {
  _Volume(this.root);

  final String root;

  @override
  Future<LocalVolumeMount?> identify(String directory) async =>
      p.equals(root, directory) || p.isWithin(root, directory)
          ? (identity: 'volume-A', root: root)
          : null;

  @override
  Future<List<LocalVolumeMount>> mountsFor(String identity) async =>
      identity == 'volume-A' ? [(identity: identity, root: root)] : [];
}

class _Policy implements LocalBookAccessPolicy {
  bool allowed = true;

  @override
  Future<bool> confirmSelection(String directory) async => allowed;

  @override
  Future<String?> restoreSelection(ExternalStoragePreference preference) async =>
      allowed ? preference.path : null;

  @override
  Future<bool> isSelectionCurrent(String directory) async => allowed;

  @override
  Future<bool> canRead(String directory, ExternalReaderRequest request) async =>
      allowed;
}

class _Document implements ExternalPageDocument {
  int closes = 0;
  Completer<void>? gate;

  @override
  int get pageCount => 1;

  @override
  ui.Size pageSize(int pageNumber) => const ui.Size(600, 800);

  @override
  Future<ui.Image> renderPage(int pageNumber, {required int maxEdge}) =>
      throw StateError('No raster needed');

  @override
  Future<void> close() async {
    closes++;
    final pending = gate;
    if (pending != null) {
      await pending.future;
    }
  }
}

void main() {
  const pluginId = 'test.registered.local';
  const provider = 'otzar';
  final request = ExternalReaderRequest(
    provider: provider, catalogId: '123', bookUid: 'ext:oh:123', title: 'Synthetic',
  );
  late Directory temp;
  late String root;
  late ExternalPageReaderRegistry registry;
  late _Repository repository;
  late _Policy policy;
  late List<_Document> documents;
  late List<RegisteredLocalBookReader> owners;
  Completer<void>? drainGate;
  Completer<void>? drainEntered;
  bool failDrain = false;

  Future<RegisteredLocalBookReader> attach() async {
    final owner = await RegisteredLocalBookReader.attach(
      registry: registry,
      repository: repository,
      pluginId: pluginId,
      provider: provider,
      volumeSource: _Volume(root),
      access: policy,
      catalogId: (value) => value.bookUid == request.bookUid ? 123 : null,
      openAuthorized: (_, path) async {
        expect(path, await File(p.join(root, 'books', '123.book')).resolveSymbolicLinks());
        final document = _Document();
        documents.add(document);
        return document;
      },
      releaseOtherResources: () async {
        final started = drainEntered;
        if (started != null && !started.isCompleted) started.complete();
        final gate = drainGate;
        if (gate != null) {
          await gate.future;
        }
        if (failDrain) {
          throw StateError('Synthetic handle release failure');
        }
      },
    );
    owners.add(owner);
    return owner;
  }

  ExternalStoragePageReader storage() =>
      registry.storageReader(pluginId, provider)!;

  setUp(() async {
    temp = await Directory.systemTemp.createTemp('registered-reader-');
    root = await temp.resolveSymbolicLinks();
    await Directory(p.join(root, 'books')).create();
    await File(p.join(root, 'books', '123.book')).writeAsString('synthetic');
    registry = ExternalPageReaderRegistry();
    repository = _Repository();
    policy = _Policy();
    documents = [];
    owners = [];
    drainGate = null;
    drainEntered = null;
    failDrain = false;
  });

  tearDown(() async {
    for (final owner in owners) {
      try {
        await owner.close();
      } on StateError {
        // A deliberate failed drain must remain failed.
        expect(failDrain, isTrue);
      }
    }
    registry.dispose();
    await temp.delete(recursive: true);
  });

  test('startup restores bound selection and registers the catalog reader', () async {
    final first = await attach();
    expect((await storage().selectStorage(root, isDriveRoot: true)).status,
        ExternalStorageStatus.ready);
    expect(await registry.isLocallyAvailable(pluginId, request), isTrue);
    await first.close();
    expect(registry.storageReader(pluginId, provider), isNull);
    expect(repository.saved, isNotNull);
    final second = await attach();
    expect((await storage().storageState()).status, ExternalStorageStatus.ready);
    final session = registry.createSession(pluginId, request)!;
    expect(await session.pageCount(), 1);
    await second.close();
    expect(documents.single.closes, 1);
    expect(session.isClosed, isTrue);
  });

  test('disabled installation cannot attach or expose a reader', () async {
    repository.enabled = false;
    await expectLater(attach(), throwsStateError);
    expect(registry.storageReader(pluginId, provider), isNull);
  });

  test('revocation blocks new work and replacement until actual close finishes', () async {
    final owner = await attach();
    await storage().selectStorage(root, isDriveRoot: true);
    final session = registry.createSession(pluginId, request)!;
    await session.pageCount();
    final gate = Completer<void>();
    documents.single.gate = gate;
    PluginRegistryRepository.revokePendingFileAccess(pluginId);
    expect(owner.isStopping, isTrue);
    expect(registry.createSession(pluginId, request), isNull);
    await expectLater(attach(), throwsStateError);
    gate.complete();
    await owner.close();
    expect(documents.single.closes, 1);
    expect(session.isClosed, isTrue);
    await attach();
    expect((await storage().storageState()).status, ExternalStorageStatus.ready);
  });

  test('shutdown during preference save waits and does not activate stale selection', () async {
    final owner = await attach();
    repository.saving = Completer<void>();
    final gate = Completer<void>();
    repository.saveGate = gate;
    final selecting = storage().selectStorage(root, isDriveRoot: true);
    await repository.saving!.future;
    final closing = owner.close();
    expect(registry.createSession(pluginId, request), isNull);
    var closed = false;
    final observed = closing.then<void>((_) { closed = true; });
    await Future<void>.delayed(Duration.zero);
    expect(closed, isFalse);
    await expectLater(attach(), throwsStateError);
    gate.complete();
    expect((await selecting).status, ExternalStorageStatus.unavailable);
    await observed;
    expect(closed, isTrue);
  });

  test('explicit release suppresses mount event until manual resume', () async {
    final owner = await attach();
    await storage().selectStorage(root, isDriveRoot: true);
    final detachable = storage() as ExternalDetachableStorageReader;
    expect((await detachable.releaseStorage()).status, ExternalStorageStatus.released);
    expect((await owner.storageConnected()).status, ExternalStorageStatus.released);
    expect(await registry.isLocallyAvailable(pluginId, request), isFalse);
    expect((await detachable.resumeStorage()).status, ExternalStorageStatus.ready);
  });

  test('host resource drain gates every window until explicit recovery', () async {
    final owner = await attach();
    await storage().selectStorage(root, isDriveRoot: true);
    final detachable = storage() as ExternalDetachableStorageReader;
    final states = <ExternalReaderAdmission>[];
    void observe() => states.add(registry.admission(pluginId, provider));
    registry.addListener(observe);
    addTearDown(() => registry.removeListener(observe));
    final gate = Completer<void>();
    drainGate = gate;
    drainEntered = Completer<void>();
    final releasing = detachable.releaseStorage();
    expect(states.first, ExternalReaderAdmission.draining);
    expect(registry.createSession(pluginId, request), isNull);
    // The viewer drain has no sessions, but a separate native handle is pending.
    await drainEntered!.future;
    expect(registry.admission(pluginId, provider), ExternalReaderAdmission.draining);
    expect(registry.createSession(pluginId, request), isNull);
    failDrain = true;
    final failed = expectLater(releasing, throwsStateError);
    gate.complete();
    await failed;
    expect(states.last, ExternalReaderAdmission.closeFailed);
    expect(registry.createSession(pluginId, request), isNull);
    expect((await owner.storageConnected()).status, ExternalStorageStatus.unavailable);
    expect(registry.createSession(pluginId, request), isNull);
    failDrain = false;
    drainGate = null;
    drainEntered = null;
    expect((await detachable.resumeStorage()).status, ExternalStorageStatus.ready);
    expect(states.last, ExternalReaderAdmission.available);
    final session = registry.createSession(pluginId, request)!;
    await session.pageCount();
    await session.close();
  });

  test('unexpected removal drains sessions and preserves the default volume', () async {
    final owner = await attach();
    await storage().selectStorage(root, isDriveRoot: true);
    final session = registry.createSession(pluginId, request)!;
    await session.pageCount();
    final saved = repository.saved;
    final gate = Completer<void>();
    documents.single.gate = gate;
    final disconnecting = owner.storageDisconnected();
    expect(registry.admission(pluginId, provider), ExternalReaderAdmission.draining);
    expect(registry.createSession(pluginId, request), isNull);
    expect(await registry.isLocallyAvailable(pluginId, request), isFalse);
    expect((await owner.storageConnected()).status, ExternalStorageStatus.unavailable);
    expect(owner.storageDisconnected(), same(disconnecting));
    gate.complete();
    await disconnecting;
    expect(session.isClosed, isTrue);
    expect(documents.single.closes, 1);
    expect(repository.saved, saved);
    expect((await owner.storageConnected()).status, ExternalStorageStatus.ready);
  });

  test('failed native shutdown reserves registration instead of replacing it', () async {
    final owner = await attach();
    failDrain = true;
    await expectLater(owner.close(), throwsStateError);
    expect(registry.createSession(pluginId, request), isNull);
    await expectLater(attach(), throwsStateError);
  });

  test('independent access denial blocks open even after successful selection', () async {
    await attach();
    await storage().selectStorage(root, isDriveRoot: true);
    policy.allowed = false;
    expect(await registry.isLocallyAvailable(pluginId, request), isFalse);
    final session = registry.createSession(pluginId, request)!;
    await expectLater(session.pageCount(), throwsStateError);
    await session.close();
    expect(documents, isEmpty);
  });
}
