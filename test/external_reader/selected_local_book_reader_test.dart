import 'dart:async';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:otzaria/external_reader/external_page_reader.dart';
import 'package:otzaria/external_reader/external_storage_preferences.dart';
import 'package:otzaria/external_reader/local_volume_binding.dart';
import 'package:otzaria/external_reader/selected_local_book_reader.dart';
import 'package:otzaria/plugins/repository/plugin_registry_repository.dart';
import 'package:path/path.dart' as p;

class _Repository extends Mock implements PluginRegistryRepository {
  String? saved;
  Completer<void>? saveGate;
  Completer<void>? saveStarted;

  @override
  Future<bool> getIsEnabled(String pluginId) async => true;

  @override
  Future<String?> getKV(String pluginId, String namespace, String key) async =>
      saved;

  @override
  Future<void> setKV(
    String pluginId, String namespace, String key, String valueJson,
  ) async {
    saveStarted?.complete();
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

class _Volumes implements LocalVolumeIdentitySource {
  final mounts = <LocalVolumeMount>[];

  @override
  Future<LocalVolumeMount?> identify(String directory) async {
    for (final mount in mounts) {
      if (p.equals(mount.root, directory) ||
          p.isWithin(mount.root, directory)) {
        return mount;
      }
    }
    return null;
  }

  @override
  Future<List<LocalVolumeMount>> mountsFor(String identity) async => [
    for (final mount in mounts)
      if (mount.identity == identity) mount,
  ];
}

class _Policy implements LocalBookAccessPolicy {
  bool allowed = true;
  bool sameVolume = true;
  String? restorePath;
  Completer<void>? readGate;
  int readChecks = 0;

  @override
  Future<bool> confirmSelection(String directory) async => allowed;

  @override
  Future<String?> restoreSelection(ExternalStoragePreference preference) async =>
      allowed && sameVolume ? restorePath : null;

  @override
  Future<bool> isSelectionCurrent(String directory) async => allowed && sameVolume;

  @override
  Future<bool> canRead(String directory, ExternalReaderRequest request) async {
    readChecks++;
    final gate = readGate;
    if (gate != null) {
      await gate.future;
    }
    return allowed && sameVolume;
  }
}

class _Document implements ExternalPageDocument {
  int closes = 0;
  bool closeFails = false;

  @override
  int get pageCount => 1;

  @override
  ui.Size pageSize(int pageNumber) => const ui.Size(600, 800);

  @override
  Future<ui.Image> renderPage(int pageNumber, {required int maxEdge}) =>
      throw StateError('Not needed for storage tests');

  @override
  Future<void> close() async {
    closes++;
    if (closeFails) {
      throw const FileSystemException('Rejected document still open');
    }
  }
}

ExternalReaderRequest request(int id) => ExternalReaderRequest(
  provider: 'otzar',
  catalogId: '$id',
  bookUid: 'ext:oh:$id',
  title: 'Synthetic book $id',
);

Matcher failsWith(ExternalReaderOpenFailureReason reason) => throwsA(
  isA<ExternalReaderOpenFailure>().having((error) => error.reason, 'reason', reason),
);

void main() {
  late Directory root;
  late Directory books;
  late File file;
  late _Repository repository;
  late _Policy policy;
  late SelectedLocalBookReader reader;
  late List<String> opened;
  late List<_Document> documents;
  late int changes;
  late int releases;
  Completer<void>? releaseGate;
  bool releaseFails = false;
  Completer<_Document>? pendingOpen;
  Completer<void>? startedOpen;
  Completer<void>? openGate;
  Completer<void>? twoOpened;

  SelectedLocalBookReader makeReader({
    LocalVolumeIdentitySource? volumeSource,
    ExternalPageReaderRegistry? registry,
  }) => SelectedLocalBookReader(
    volumeSource: volumeSource,
    preferences: ExternalStoragePreferences(
      repository, pluginId: 'test.reader', provider: 'otzar',
    ),
    access: policy,
    catalogId: (request) {
      if (request.provider != 'otzar') {
        return null;
      }
      final id = int.tryParse(request.catalogId);
      if (id == null || id <= 0 || request.bookUid != 'ext:oh:$id') {
        return null;
      }
      return id;
    },
    onAvailabilityChanged: () => changes++,
    releaseDocuments: () async {
      releases++;
      final gate = releaseGate;
      if (gate != null) {
        await gate.future;
      }
      if (releaseFails) {
        throw const FileSystemException('Native handle still open');
      }
      if (registry != null) {
        await registry.releaseSessions(readerId: 'test.reader', provider: 'otzar');
      }
    },
    openAuthorized: (request, path) async {
      opened.add(path);
      startedOpen?.complete();
      if (opened.length == 2) {
        twoOpened?.complete();
      }
      final gate = openGate;
      if (gate != null) {
        await gate.future;
      }
      final pending = pendingOpen;
      final document = pending == null ? _Document() : await pending.future;
      documents.add(document);
      return document;
    },
  );

  setUp(() async {
    root = await Directory.systemTemp.createTemp('selected-reader-');
    books = await Directory(p.join(root.path, 'books')).create();
    file = await File(p.join(books.path, '123.book')).writeAsString('synthetic');
    repository = _Repository();
    policy = _Policy();
    opened = [];
    documents = [];
    changes = 0;
    releases = 0;
    releaseGate = null;
    releaseFails = false;
    pendingOpen = null;
    startedOpen = null;
    openGate = null;
    twoOpened = null;
    reader = makeReader();
  });

  tearDown(() async {
    reader.dispose();
    await root.delete(recursive: true);
  });

  test('drive selection connects ID availability and fresh native open', () async {
    expect((await reader.storageState()).status, ExternalStorageStatus.unconfigured);
    expect((await reader.selectStorage(root.path, isDriveRoot: true)).status,
        ExternalStorageStatus.ready);
    expect(await reader.isLocallyAvailable(request(123)), isTrue);
    expect(await reader.isLocallyAvailable(request(124)), isFalse);
    expect(opened, isEmpty);
    final document = await reader.open(request(123));
    expect(opened, [await file.resolveSymbolicLinks()]);
    await document.close();
    expect(changes, 2);
    expect((await reader.clearStorage()).status, ExternalStorageStatus.unconfigured);
    expect(await reader.isLocallyAvailable(request(123)), isFalse);
  });

  test('denied selection cannot activate a resolved directory', () async {
    policy.allowed = false;
    expect((await reader.selectStorage(books.path, isDriveRoot: false)).status,
        ExternalStorageStatus.unavailable);
    policy.allowed = true;
    expect(await reader.isLocallyAvailable(request(123)), isFalse);
    await expectLater(reader.open(request(123)), throwsStateError);
    expect(opened, isEmpty);
    expect(repository.saved, isNull);
  });

  test('cached presence cannot open removed file or denied request', () async {
    await reader.selectStorage(books.path, isDriveRoot: false);
    expect(await reader.isLocallyAvailable(request(123)), isTrue);
    policy.allowed = false;
    await expectLater(reader.open(request(123)),
        failsWith(ExternalReaderOpenFailureReason.accessDenied));
    policy.allowed = true;
    await file.delete();
    await expectLater(reader.open(request(123)),
        failsWith(ExternalReaderOpenFailureReason.bookUnavailable));
    expect(opened, isEmpty);
  });

  test('saved path is not an authorization after restart', () async {
    await reader.selectStorage(root.path, isDriveRoot: true);
    reader.dispose();
    reader = makeReader();
    expect((await reader.storageState()).status, ExternalStorageStatus.unavailable);
    expect(await reader.isLocallyAvailable(request(123)), isFalse);
    await expectLater(reader.open(request(123)), throwsStateError);
    expect(opened, isEmpty);
  });

  test('invalidated pending document is closed exactly once', () async {
    await reader.selectStorage(root.path, isDriveRoot: true);
    pendingOpen = Completer<_Document>();
    startedOpen = Completer<void>();
    final work = reader.open(request(123));
    final rejected = expectLater(work,
        failsWith(ExternalReaderOpenFailureReason.selectionChanged));
    await startedOpen!.future;
    reader.invalidate();
    final document = _Document();
    pendingOpen!.complete(document);
    await rejected;
    expect(document.closes, 1);
    expect(await reader.isLocallyAvailable(request(123)), isFalse);
  });

  test('existing path on a different volume must not report ready', () async {
    await reader.selectStorage(root.path, isDriveRoot: true);
    policy.sameVolume = false;
    expect(await books.exists(), isTrue);
    expect((await reader.storageState()).status, ExternalStorageStatus.unavailable);
    expect(await reader.isLocallyAvailable(request(123)), isFalse);
    policy.sameVolume = true;
    await expectLater(reader.open(request(123)), throwsStateError);
    expect(opened, isEmpty);
  });

  test('revocation during preference write cannot activate storage', () async {
    repository.saveStarted = Completer<void>();
    repository.saveGate = Completer<void>();
    final selection = reader.selectStorage(root.path, isDriveRoot: true);
    await repository.saveStarted!.future;
    reader.invalidate();
    repository.saveGate!.complete();
    expect((await selection).status, ExternalStorageStatus.unavailable);
    expect(await reader.isLocallyAvailable(request(123)), isFalse);
    await expectLater(reader.open(request(123)), throwsStateError);
    expect(opened, isEmpty);
    // Any completed write is still only a preference, never authorization.
    expect((await reader.storageState()).status, ExternalStorageStatus.unavailable);
  });

  test('volume change during preference write prevents ready', () async {
    repository.saveStarted = Completer<void>();
    repository.saveGate = Completer<void>();
    final selection = reader.selectStorage(root.path, isDriveRoot: true);
    await repository.saveStarted!.future;
    policy.sameVolume = false;
    repository.saveGate!.complete();
    expect((await selection).status, ExternalStorageStatus.unavailable);
    policy.sameVolume = true;
    expect(await reader.isLocallyAvailable(request(123)), isFalse);
    expect(opened, isEmpty);
  });

  test('wrong provider or UID does not reach the policy or opener', () async {
    await reader.selectStorage(root.path, isDriveRoot: true);
    for (final invalid in [
      ExternalReaderRequest(provider: 'hebrewbooks', catalogId: '123',
          bookUid: 'ext:hb:123', title: 'Wrong provider'),
      ExternalReaderRequest(provider: 'otzar', catalogId: '123',
          bookUid: 'ext:oh:124', title: 'Wrong identity'),
      request(0),
    ]) {
      expect(await reader.isLocallyAvailable(invalid), isFalse);
      await expectLater(reader.open(invalid),
          failsWith(ExternalReaderOpenFailureReason.invalidIdentity));
    }
    expect(policy.readChecks, 0);
    expect(opened, isEmpty);
  });

  test('availability policy work is bounded and released', () async {
    await reader.selectStorage(root.path, isDriveRoot: true);
    policy.readGate = Completer<void>();
    final checks = [
      for (var i = 0; i < SelectedLocalBookReader.maxConcurrentAvailabilityChecks; i++)
        reader.isLocallyAvailable(request(123 + i)),
    ];
    expect(await reader.isLocallyAvailable(request(999)), isFalse);
    expect(policy.readChecks, SelectedLocalBookReader.maxConcurrentAvailabilityChecks);
    // An already admitted exact request can still join while the gate is full.
    final duplicate = reader.isLocallyAvailable(request(123));
    policy.readGate!.complete();
    expect(
      await Future.wait(checks),
      [true, for (var i = 1; i < checks.length; i++) false],
    );
    expect(await duplicate, isTrue);
    expect(await reader.isLocallyAvailable(request(123)), isTrue);
    expect(policy.readChecks, SelectedLocalBookReader.maxConcurrentAvailabilityChecks + 1);
  });

  test('duplicate hints coalesce without caching completed authorization', () async {
    await reader.selectStorage(root.path, isDriveRoot: true);
    final gate = Completer<void>();
    policy.readGate = gate;
    final duplicates = [
      for (var i = 0; i < 100; i++) reader.isLocallyAvailable(request(123)),
    ];
    final missing = reader.isLocallyAvailable(request(124));
    expect(policy.readChecks, 2);
    gate.complete();
    expect(await Future.wait(duplicates), everyElement(isTrue));
    expect(await missing, isFalse);
    policy.allowed = false;
    expect(await reader.isLocallyAvailable(request(123)), isFalse);
    expect(policy.readChecks, 3);
    await expectLater(reader.open(request(123)),
        failsWith(ExternalReaderOpenFailureReason.accessDenied));
    expect(policy.readChecks, 4);
    expect(opened, isEmpty);
  });

  test('distinct request metadata does not share a policy check', () async {
    await reader.selectStorage(root.path, isDriveRoot: true);
    final gate = Completer<void>();
    policy.readGate = gate;
    final first = reader.isLocallyAvailable(request(123));
    final renamed = reader.isLocallyAvailable(ExternalReaderRequest(
      provider: 'otzar',
      catalogId: '123',
      bookUid: 'ext:oh:123',
      title: 'Different title',
    ));
    expect(policy.readChecks, 2);
    gate.complete();
    expect(await Future.wait([first, renamed]), everyElement(isTrue));
  });

  test('release drains one shared hint and invalidates all its callers', () async {
    await reader.selectStorage(root.path, isDriveRoot: true);
    final gate = Completer<void>();
    policy.readGate = gate;
    final hints = [
      for (var i = 0; i < 20; i++) reader.isLocallyAvailable(request(123)),
    ];
    expect(policy.readChecks, 1);
    var released = false;
    final release = reader.releaseStorage().then((state) {
      released = true;
      return state;
    });
    expect(await reader.isLocallyAvailable(request(123)), isFalse);
    expect(released, isFalse);
    gate.complete();
    expect(await Future.wait(hints), everyElement(isFalse));
    expect((await release).status, ExternalStorageStatus.released);
    expect(await reader.isLocallyAvailable(request(123)), isFalse);
    policy.restorePath = root.path;
    expect((await reader.resumeStorage()).status, ExternalStorageStatus.ready);
    expect(await reader.isLocallyAvailable(request(123)), isTrue);
    expect(policy.readChecks, 2);
  });

  test('open requests are bounded and release slots after completion', () async {
    await reader.selectStorage(root.path, isDriveRoot: true);
    openGate = Completer<void>();
    twoOpened = Completer<void>();
    final first = reader.open(request(123));
    final second = reader.open(request(123));
    await twoOpened!.future;
    await expectLater(reader.open(request(123)),
        failsWith(ExternalReaderOpenFailureReason.busy));
    expect(opened, hasLength(SelectedLocalBookReader.maxConcurrentOpens));
    openGate!.complete();
    for (final document in await Future.wait([first, second])) {
      await document.close();
    }
    final next = await reader.open(request(123));
    await next.close();
    expect(opened, hasLength(3));
  });

  test('bound reader persists and restores moved volume with independent approval', () async {
    final original = await root.resolveSymbolicLinks();
    final volumes = _Volumes()..mounts.add((identity: 'volume-A', root: original));
    reader.dispose();
    reader = makeReader(volumeSource: volumes);
    expect((await reader.selectStorage(original, isDriveRoot: true)).status,
        ExternalStorageStatus.ready);
    final store = ExternalStoragePreferences(
      repository, pluginId: 'test.reader', provider: 'otzar',
    );
    expect((await store.loadBound())?.binding.identity, 'volume-A');
    expect(await reader.isLocallyAvailable(request(123)), isTrue);
    await reader.releaseStorage();
    final moved = await Directory(p.join(original, 'moved')).create();
    final movedBooks = await Directory(p.join(moved.path, 'books')).create();
    await File(p.join(movedBooks.path, '123.book')).writeAsString('synthetic');
    volumes.mounts
      ..clear()
      ..add((identity: 'volume-A', root: moved.path));
    reader.dispose();
    reader = makeReader(volumeSource: volumes);
    policy.restorePath = moved.path;
    policy.allowed = false;
    expect((await reader.restoreStorageIfNeeded()).status,
        ExternalStorageStatus.unavailable);
    policy.allowed = true;
    expect((await reader.restoreStorageIfNeeded()).status,
        ExternalStorageStatus.ready);
    final document = await reader.open(request(123));
    expect(opened.single, await File(p.join(movedBooks.path, '123.book')).resolveSymbolicLinks());
    await document.close();
    volumes.mounts
      ..clear()
      ..add((identity: 'volume-B', root: moved.path));
    await expectLater(reader.open(request(123)),
        failsWith(ExternalReaderOpenFailureReason.storageUnavailable));
    expect(opened, hasLength(1));
  });

  test('bound reader refuses automatic restoration of legacy path', () async {
    await reader.selectStorage(root.path, isDriveRoot: true);
    reader.dispose();
    final original = await root.resolveSymbolicLinks();
    final volumes = _Volumes()..mounts.add((identity: 'volume-A', root: original));
    reader = makeReader(volumeSource: volumes);
    policy.restorePath = original;
    expect((await reader.restoreStorageIfNeeded()).status,
        ExternalStorageStatus.unavailable);
    expect(await reader.isLocallyAvailable(request(123)), isFalse);
    expect(opened, isEmpty);
  });

  test('startup restores approved saved volume without another picker', () async {
    await reader.selectStorage(root.path, isDriveRoot: true);
    final saved = repository.saved;
    reader.dispose();
    reader = makeReader();
    policy.restorePath = root.path;
    expect((await reader.restoreStorageIfNeeded()).status, ExternalStorageStatus.ready);
    expect(repository.saved, saved);
    expect(await reader.isLocallyAvailable(request(123)), isTrue);
  });

  test('duplicate reconnect leaves active reader sessions undisturbed', () async {
    await reader.selectStorage(root.path, isDriveRoot: true);
    final before = releases;
    policy.restorePath = root.path;
    expect((await reader.restoreStorageIfNeeded()).status, ExternalStorageStatus.ready);
    expect(releases, before);
    expect(await reader.isLocallyAvailable(request(123)), isTrue);
  });

  test('saved drive letter is not sufficient to restore another volume', () async {
    await reader.selectStorage(root.path, isDriveRoot: true);
    reader.dispose();
    reader = makeReader();
    policy.restorePath = root.path;
    policy.sameVolume = false;
    expect((await reader.resumeStorage()).status, ExternalStorageStatus.unavailable);
    expect(await reader.isLocallyAvailable(request(123)), isFalse);
  });

  test('release drains opens and native sessions and keeps preference', () async {
    await reader.selectStorage(root.path, isDriveRoot: true);
    final saved = repository.saved;
    final before = releases;
    pendingOpen = Completer<_Document>();
    startedOpen = Completer<void>();
    final work = reader.open(request(123));
    final rejected = expectLater(work, throwsStateError);
    await startedOpen!.future;
    releaseGate = Completer<void>();
    final releasing = reader.releaseStorage();
    expect(reader.sessionAdmission, ExternalReaderAdmission.draining);
    expect(await reader.isLocallyAvailable(request(123)), isFalse);
    await expectLater(reader.open(request(123)), throwsStateError);
    expect(releases, before);
    final document = _Document();
    pendingOpen!.complete(document);
    await rejected;
    expect(document.closes, 1);
    releaseGate!.complete();
    expect((await releasing).status, ExternalStorageStatus.released);
    expect(reader.sessionAdmission, ExternalReaderAdmission.available);
    expect(releases, before + 1);
    expect(repository.saved, saved);
    expect((await reader.storageState()).status, ExternalStorageStatus.released);
    expect(await reader.isLocallyAvailable(request(123)), isFalse);
    await expectLater(reader.open(request(123)),
        failsWith(ExternalReaderOpenFailureReason.storageReleased));
    policy.restorePath = root.path;
    expect((await reader.restoreStorageIfNeeded()).status, ExternalStorageStatus.released);
    expect(await reader.isLocallyAvailable(request(123)), isFalse);
    expect((await reader.resumeStorage()).status, ExternalStorageStatus.ready);
    expect(await reader.isLocallyAvailable(request(123)), isTrue);
  });

  test('release closes actual registered sessions before reporting released', () async {
    final registry = ExternalPageReaderRegistry();
    reader.dispose();
    reader = makeReader(registry: registry);
    registry.register(readerId: 'test.reader', provider: 'otzar', reader: reader);
    expect((await reader.selectStorage(root.path, isDriveRoot: true)).status,
        ExternalStorageStatus.ready);
    final first = registry.createSession('test.reader', request(123))!;
    final second = registry.createSession('test.reader', request(123))!;
    await first.pageCount();
    await second.pageCount();
    final saved = repository.saved;
    expect((await reader.releaseStorage()).status, ExternalStorageStatus.released);
    expect(documents.map((document) => document.closes), [1, 1]);
    expect(first.isClosed, isTrue);
    expect(second.isClosed, isTrue);
    expect(repository.saved, saved);
    await expectLater(first.pageCount(), throwsStateError);
    policy.restorePath = root.path;
    expect((await reader.resumeStorage()).status, ExternalStorageStatus.ready);
    final resumed = registry.createSession('test.reader', request(123))!;
    await resumed.pageCount();
    await resumed.close();
    expect(documents.map((document) => document.closes), [1, 1, 1]);
    registry.dispose();
  });

  test('release failure never reports released and can be retried', () async {
    await reader.selectStorage(root.path, isDriveRoot: true);
    final saved = repository.saved;
    releaseFails = true;
    await expectLater(reader.releaseStorage(), throwsA(isA<FileSystemException>()));
    expect(reader.sessionAdmission, ExternalReaderAdmission.closeFailed);
    expect((await reader.storageState()).status, ExternalStorageStatus.unavailable);
    expect(await reader.isLocallyAvailable(request(123)), isFalse);
    expect(repository.saved, saved);
    policy.restorePath = root.path;
    releaseFails = false;
    expect((await reader.restoreStorageIfNeeded()).status, ExternalStorageStatus.unavailable);
    expect(await reader.isLocallyAvailable(request(123)), isFalse);
    expect((await reader.releaseStorage()).status, ExternalStorageStatus.released);
    expect(reader.sessionAdmission, ExternalReaderAdmission.available);
  });

  test('release retries rejected open and never reports a failed close as safe', () async {
    await reader.selectStorage(root.path, isDriveRoot: true);
    final saved = repository.saved;
    final before = releases;
    pendingOpen = Completer<_Document>();
    startedOpen = Completer<void>();
    final work = reader.open(request(123));
    final rejected = expectLater(work, throwsA(isA<FileSystemException>()));
    await startedOpen!.future;

    final releasing = reader.releaseStorage();
    final failedRelease = expectLater(
      releasing, throwsA(isA<FileSystemException>()),
    );
    final document = _Document()..closeFails = true;
    pendingOpen!.complete(document);
    await rejected;
    await failedRelease;

    expect(document.closes, 2);
    expect(releases, before + 1);
    expect((await reader.storageState()).status, ExternalStorageStatus.unavailable);
    expect(repository.saved, saved);
    expect(await reader.isLocallyAvailable(request(123)), isFalse);
    policy.restorePath = root.path;
    expect((await reader.restoreStorageIfNeeded()).status,
        ExternalStorageStatus.unavailable);

    document.closeFails = false;
    expect((await reader.releaseStorage()).status, ExternalStorageStatus.released);
    expect(document.closes, 3);
    expect((await reader.releaseStorage()).status, ExternalStorageStatus.released);
    expect(document.closes, 3);
  });

  test('failed close after authorization loss blocks new opens until drain', () async {
    await reader.selectStorage(root.path, isDriveRoot: true);
    pendingOpen = Completer<_Document>();
    startedOpen = Completer<void>();
    final work = reader.open(request(123));
    final rejected = expectLater(work, throwsA(isA<FileSystemException>()));
    await startedOpen!.future;

    policy.allowed = false;
    final document = _Document()..closeFails = true;
    pendingOpen!.complete(document);
    await rejected;
    policy.allowed = true;

    expect((await reader.storageState()).status, ExternalStorageStatus.unavailable);
    expect(reader.sessionAdmission, ExternalReaderAdmission.closeFailed);
    expect(await reader.isLocallyAvailable(request(123)), isFalse);
    await expectLater(reader.open(request(123)), throwsStateError);
    expect(opened, hasLength(1));
    document.closeFails = false;
    policy.restorePath = root.path;
    expect((await reader.resumeStorage()).status, ExternalStorageStatus.ready);
    expect(document.closes, 2);
    expect(reader.sessionAdmission, ExternalReaderAdmission.available);
    expect(await reader.isLocallyAvailable(request(123)), isTrue);
  });

  test('storage removal clears selection and announces unavailable', () async {
    await reader.selectStorage(root.path, isDriveRoot: true);
    await books.delete(recursive: true);
    expect((await reader.storageState()).status, ExternalStorageStatus.unavailable);
    expect(changes, 3);
    expect(await reader.isLocallyAvailable(request(123)), isFalse);
  });
}
