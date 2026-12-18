import 'dart:async';
import 'dart:ui' as ui;

import 'package:flutter/gestures.dart' show PointerDeviceKind;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:otzaria/tabs/models/reading_tab_history.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:otzaria/external_reader/external_page_reader.dart';
import 'package:otzaria/external_reader/external_direct_print_source.dart';
import 'package:otzaria/printing/direct_print_source.dart';
import 'package:otzaria/printing/pdf_export_cancellation.dart';
import 'package:otzaria/external_reader/external_reader_screen.dart';
import 'package:otzaria/external_reader/external_reader_layout.dart';
import 'package:otzaria/external_reader/external_raster_window.dart';
import 'package:otzaria/external_reader/external_continuous_view.dart';
import 'package:otzaria/widgets/misc/app_menu_exports.dart';
import 'package:otzaria/models/books.dart';
import 'package:otzaria/bookmarks/models/bookmark.dart';
import 'package:otzaria/bookmarks/utils/bookmark_from_tab.dart';
import 'package:otzaria/tabs/view/recent_books_empty_state.dart';
import 'package:otzaria/history/utils/history_open_event.dart';
import 'package:otzaria/navigation/view/tab_visuals.dart';
import 'package:otzaria/tabs/models/external_reader_tab.dart';
import 'package:otzaria/tabs/models/tab.dart';
import 'package:otzaria/tabs/bloc/tabs_bloc.dart';
import 'package:otzaria/tabs/bloc/tabs_event.dart';
import 'package:otzaria/tabs/models/combined_tab.dart';
import 'package:otzaria/tabs/tabs_repository.dart';
import 'package:otzaria/widgets/navigation/app_top_bar.dart';
import 'package:otzaria/widgets/navigation/nav_side_panel.dart';
import 'package:otzaria/widgets/navigation/book_view_fit_action.dart';
import 'package:otzaria/widgets/navigation/reader_nav_center.dart';
import 'package:otzaria/widgets/navigation/reader_page_number_field.dart';
import 'package:otzaria/widgets/navigation/responsive_action_bar.dart';
import 'package:otzaria/pdf_book/view/pdf_zoom_bar.dart';
import 'package:otzaria_icons/otzaria_icons.dart';
import 'package:otzaria/settings/engine/app_settings_store.dart';
import '../helpers/memory_settings_cache.dart';

ExternalReaderRequest request(int id) => ExternalReaderRequest.fromBook(
  ExternalLibraryBook(
    title: 'Book $id',
    id: id,
    link: 'https://example.invalid/$id',
    externalLibraryId: 'oh:$id',
  ),
);

ui.Image sampleImage() {
  final recorder = ui.PictureRecorder();
  ui.Canvas(recorder).drawColor(const ui.Color(0xffffffff), ui.BlendMode.src);
  final picture = recorder.endRecording();
  try {
    return picture.toImageSync(6, 8);
  } finally {
    picture.dispose();
  }
}

class _Document implements ExternalPageDocument {
  _Document({required this.count, required this.size});

  final int count;
  final ui.Size size;
  final renders = <int>[];
  final edges = <int>[];
  final metrics = <int>[];
  int pageCountReads = 0;
  int closes = 0;
  Completer<ui.Image>? pending;
  Completer<void>? pendingClose;
  bool failClose = false;

  @override
  int get pageCount {
    pageCountReads++;
    return count;
  }

  @override
  ui.Size pageSize(int pageNumber) {
    metrics.add(pageNumber);
    return size;
  }

  @override
  Future<ui.Image> renderPage(int pageNumber, {required int maxEdge}) async {
    renders.add(pageNumber);
    edges.add(maxEdge);
    final work = pending;
    return work == null ? sampleImage() : await work.future;
  }

  @override
  Future<void> close() async {
    closes++;
    final gate = pendingClose;
    if (gate != null) {
      await gate.future;
    }
    if (failClose) {
      throw StateError('Synthetic native close failure');
    }
  }
}

class _PrintableDocument extends _Document implements ExternalPrintablePageDocument {
  _PrintableDocument({required super.size}) : super(count: 5);
  final entered = Completer<void>();
  final finish = Completer<void>();

  @override
  Future<void> writePdfRange({
    required int startPage,
    required int endPage,
    required DirectPrintQuality quality,
    required String outputPath,
    required PdfExportCancellationToken cancellation,
  }) async {
    entered.complete();
    await finish.future;
  }
}

class _PrintableReader implements ExternalPageReader {
  _PrintableReader({this.size = const ui.Size(600, 800)});
  final ui.Size size;
  final documents = <_PrintableDocument>[];
  @override
  Future<ExternalPageDocument> open(ExternalReaderRequest request) async {
    final document = _PrintableDocument(size: size);
    documents.add(document);
    return document;
  }
}

class _Reader implements ExternalPageReader {
  _Reader({
    this.count = 3,
    this.size = const ui.Size(600, 800),
    this.createDocument,
  });

  final int count;
  final ui.Size size;
  final _Document Function(int openNumber)? createDocument;
  final requests = <ExternalReaderRequest>[];
  final documents = <_Document>[];

  @override
  Future<ExternalPageDocument> open(ExternalReaderRequest request) async {
    requests.add(request);
    final document = createDocument?.call(requests.length) ??
        _Document(count: count, size: size);
    documents.add(document);
    return document;
  }
}

class _LazyDocument extends _Document implements ExternalLazyPageDocument {
  _LazyDocument({required super.count, required super.size});

  Completer<ui.Size>? pendingMeasure;
  final measured = <int>[];

  @override
  ui.Size get estimatedPageSize => const ui.Size(600, 800);

  @override
  ui.Size pageSize(int pageNumber) =>
      throw StateError('Lazy document cannot read all page metrics synchronously');

  @override
  Future<ui.Size> measurePage(int pageNumber) async {
    measured.add(pageNumber);
    final gate = pendingMeasure;
    return gate == null ? size : await gate.future;
  }
}

class _FixedReader implements ExternalPageReader {
  _FixedReader(this.document);

  final ExternalPageDocument document;

  @override
  Future<ExternalPageDocument> open(ExternalReaderRequest request) async =>
      document;
}

class _LocalReader extends _Reader implements ExternalLocalPageReader {
  _LocalReader(this.probe);

  final Future<bool> Function(ExternalReaderRequest) probe;

  @override
  Future<bool> isLocallyAvailable(ExternalReaderRequest request) => probe(request);
}

class _RecoveryReader extends _Reader implements ExternalDetachableStorageReader {
  bool released = true;
  int resumes = 0;

  @override
  Future<ExternalStorageState> storageState() async => (
    status: released ? ExternalStorageStatus.released : ExternalStorageStatus.ready,
    label: null,
  );

  @override
  Future<ExternalStorageState> resumeStorage() async {
    resumes++;
    released = false;
    return storageState();
  }

  @override
  Future<ExternalStorageState> releaseStorage() async {
    released = true;
    return storageState();
  }

  @override
  Future<ExternalStorageState> selectStorage(
    String absolutePath, {
    required bool isDriveRoot,
  }) => resumeStorage();

  @override
  Future<ExternalStorageState> clearStorage() =>
      throw StateError('Not needed for recovery test');

  @override
  Future<bool> isLocallyAvailable(ExternalReaderRequest request) async => !released;

  @override
  Future<ExternalPageDocument> open(ExternalReaderRequest request) async {
    if (released) {
      throw ExternalReaderOpenFailure(ExternalReaderOpenFailureReason.storageReleased);
    }
    return super.open(request);
  }
}

class _PendingReader implements ExternalPageReader {
  final opened = Completer<ExternalPageDocument>();

  @override
  Future<ExternalPageDocument> open(ExternalReaderRequest request) => opened.future;
}

class _BrokenMetadataDocument extends _Document {
  _BrokenMetadataDocument() : super(count: 1, size: const ui.Size(600, 800));

  @override
  int get pageCount => throw StateError('Synthetic metadata failure');
}

class _MemoryTabsRepository extends TabsRepository {
  @override
  List<OpenedTab> loadTabs({bool newRuntime = false}) => const [];

  @override
  int loadCurrentTabIndex() => 0;

  @override
  Future<void> saveTabs(List<OpenedTab> tabs, int currentTabIndex) async {}

  @override
  Future<void> saveCurrentTabIndex(
    List<OpenedTab> tabs,
    int currentTabIndex,
  ) async {}
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(() => Settings.init(cacheProvider: MemorySettingsCache()));

  test('external navigation uses bounded shared history and survives clone', () {
    final tab = ExternalReaderTab(readerId: 'test.reader', request: request(101));
    expect(tab.toJson(), isNot(contains('navigationHistory')));
    expect(tab.toJson(), isNot(contains('historySlot')));
    for (var page = 2; page <= 80; page++) {
      tab.rememberNavigation();
      tab.pageNumber = page;
    }
    final json = readingTabNavigationHistory(tab)!;
    expect(json['back'], hasLength(20));
    expect(tab.toJson()['navigationHistory'], json);
    final restored = tab.clone();
    expect(restored.takePreviousPage(100), 79);
    restored.pageNumber = 79;
    expect(restored.takeNextPage(100), 80);
    restored.pageNumber = 80;
    expect(restored.takePreviousPage(100), 79);
    restored.pageNumber = 79;
    restored.rememberNavigation();
    restored.pageNumber = 4;
    expect(restored.canGoForward, isFalse);
    expect(restored.takePreviousPage(100), 79);
    restored.restoreNavigationHistory({
      'back': [0, -1, '2', 100001, 3, 90],
      'forward': [5],
      'at': 4,
    });
    expect(restored.takePreviousPage(10), 3);
    restoreReadingTabNavigationHistory(restored, json, asNewJump: true);
    expect(restored.takePreviousPage(100), 80);
    expect(restored.canGoForward, isTrue);
  });

  for (final split in [false, true]) {
    test('explicit bookmark navigates an existing external reader (split=$split)', () async {
      final bloc = TabsBloc(
        repository: _MemoryTabsRepository(),
        disposeDelay: Duration.zero,
      );
      addTearDown(() async {
        await bloc.close();
        await Future<void>.delayed(Duration.zero);
      });
      final tab = ExternalReaderTab(
        readerId: 'test.reader', request: request(101), pageNumber: 3,
        scrollAnchor: (page: 3, fraction: 0.5),
      );
      final other = ExternalReaderTab(readerId: 'test.reader', request: request(202));
      final top = split ? CombinedTab(rightTab: other, leftTab: tab) : tab;
      final unrelated = ExternalReaderTab(readerId: 'other.reader', request: request(101));
      final ready = bloc.stream.firstWhere((state) => state.tabs.length == 2);
      bloc.add(ReplaceAllTabs([top, unrelated], 1));
      await ready;
      var requests = 0;
      tab.pageNavigationRequests.addListener(() => requests++);
      final focused = bloc.stream.firstWhere((state) => state.currentTabIndex == 0);
      bloc.add(OpenOrFocusTab(
        ExternalReaderTab(readerId: 'test.reader', request: request(101), pageNumber: 8),
        navigateToPositionIfReused: true,
      ));
      await focused;
      expect(bloc.state.tabs, [top, unrelated]);
      if (split) expect(bloc.state.activePane, same(tab));
      expect(tab.pageNumber, 8);
      expect(tab.scrollAnchor, isNull);
      expect(requests, 1);
      expect(tab.takePreviousPage(10), 3);
      expect(unrelated.pageNumber, 1);
      if (!split) other.dispose();
    });
  }

  for (final split in [false, true]) {
    test('external history reuses the correct reader (split=$split)', () async {
      final bloc = TabsBloc(
        repository: _MemoryTabsRepository(),
        disposeDelay: Duration.zero,
      );
      addTearDown(() async {
        await bloc.close();
        await Future<void>.delayed(Duration.zero);
      });
      final live = ExternalReaderTab(
        readerId: 'test.reader',
        request: request(101),
        pageNumber: 3,
        zoom: 1.75,
        fitWidth: true,
        scrollAnchor: (page: 3, fraction: 0.5),
      )..historySlot = 'live-slot';
      final differentReader = ExternalReaderTab(
        readerId: 'other.reader',
        request: request(101),
      );
      final differentProvider = ExternalReaderTab(
        readerId: 'test.reader',
        request: ExternalReaderRequest(
          provider: 'hebrewbooks',
          catalogId: '101',
          bookUid: 'ext:hb:101',
          title: 'Book 101',
        ),
      );
      final top = split
          ? CombinedTab(rightTab: differentProvider, leftTab: live)
          : live;
      final all = [
        differentReader,
        if (!split) differentProvider,
        top,
      ];
      final ready = bloc.stream.firstWhere(
        (state) => state.tabs.length == all.length,
      );
      bloc.add(ReplaceAllTabs(all, 0));
      await ready;

      final savedTab = ExternalReaderTab(
        readerId: 'test.reader',
        request: request(101),
        pageNumber: 8,
        zoom: 2.5,
        layoutMode: ExternalReaderLayoutMode.bookNoCover,
        scrollAnchor: (page: 8, fraction: 0.4),
      )..historySlot = 'saved-slot';
      final saved = externalBookmarkFromTab(savedTab);
      savedTab.dispose();
      final focused = bloc.stream.firstWhere(
        (state) => state.currentTabIndex == all.length - 1,
      );
      bloc.add(historyOpenEvent(saved, targetTitle: saved.ref));
      await focused;

      expect(bloc.state.tabs, all);
      if (split) expect(bloc.state.activePane, same(live));
      expect(live.pageNumber, 8);
      expect(live.canGoBack, isTrue);
      expect(live.takePreviousPage(10), 3);
      expect(live.scrollAnchor, isNull);
      expect(live.zoom, 1.75);
      expect(live.fitWidth, isTrue);
      expect(live.layoutMode, ExternalReaderLayoutMode.continuous);
      expect(live.historySlot, 'live-slot');
      expect(differentReader.pageNumber, 1);
      expect(differentProvider.pageNumber, 1);

      // An older history entry belonging to the very same slot must also
      // navigate the already focused reader, without stealing its zoom.
      final sameSlot = ExternalReaderTab(
        readerId: 'test.reader',
        request: request(101),
        pageNumber: 5,
      )..historySlot = live.historySlot;
      final older = externalBookmarkFromTab(sameSlot);
      sameSlot.dispose();
      bloc.add(historyOpenEvent(older, targetTitle: older.ref));
      await pumpEventQueue();
      expect(bloc.state.tabs, all);
      expect(live.pageNumber, 5);
      expect(live.zoom, 1.75);
    });
  }

  test('external history opens saved state when no matching reader is open', () async {
    final bloc = TabsBloc(
      repository: _MemoryTabsRepository(),
      disposeDelay: Duration.zero,
    );
    addTearDown(() async {
      await bloc.close();
      await Future<void>.delayed(Duration.zero);
    });
    final savedTab = ExternalReaderTab(
      readerId: 'test.reader',
      request: request(101),
      pageNumber: 8,
      zoom: 2.5,
      layoutMode: ExternalReaderLayoutMode.bookNoCover,
      scrollAnchor: (page: 8, fraction: 0.4),
      continuousHorizontalFraction: 0.23,
    )..historySlot = 'saved-slot';
    final saved = Bookmark.fromJson(externalBookmarkFromTab(savedTab).toJson());
    savedTab.dispose();
    final opened = bloc.stream.firstWhere((state) => state.tabs.length == 1);
    bloc.add(historyOpenEvent(saved, targetTitle: saved.ref));
    await opened;
    final tab = bloc.state.tabs.single as ExternalReaderTab;
    expect(tab.readingBookKey, saved.readingBookKey);
    expect(tab.pageNumber, 8);
    expect(tab.zoom, 2.5);
    expect(tab.layoutMode, ExternalReaderLayoutMode.bookNoCover);
    expect(tab.scrollAnchor, (page: 8, fraction: 0.4));
    expect(tab.continuousHorizontalFraction, 0.23);
    expect(tab.historySlot, 'saved-slot');
  });

  testWidgets('explicit external navigation updates the live viewport without reopening', (tester) async {
    final reader = _Reader(count: 12);
    final registry = ExternalPageReaderRegistry()
      ..register(readerId: 'test.reader', provider: 'otzar', reader: reader);
    final tab = ExternalReaderTab(readerId: 'test.reader', request: request(101));
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(1200, 600);
    addTearDown(tester.view.reset);
    addTearDown(registry.dispose);
    addTearDown(tab.dispose);
    await tester.pumpWidget(MaterialApp(home: ExternalReaderScreen(tab: tab, registry: registry)));
    await tester.pumpAndSettle();
    tab.requestPageNavigation(8);
    await tester.pumpAndSettle();
    expect(tab.pageNumber, 8);
    expect(reader.documents.single.renders, contains(8));
    expect(reader.requests, hasLength(1));
    expect(tab.canGoBack, isTrue);
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pumpAndSettle();
    expect(reader.documents.single.closes, 1);
    expect(tester.takeException(), isNull);
  });

  test('native tab retains title and position, without a runtime document', () {
    final tab = ExternalReaderTab(readerId: 'test.reader', request: request(101))
      ..pageNumber = 3
      ..isPinned = true;
    final restored = OpenedTab.fromJson(tab.toJson()) as ExternalReaderTab;
    final clone = restored.clone()..pageNumber = 2;
    expect(restored.title, 'Book 101');
    expect(restored.request.bookUid, 'ext:oh:101');
    expect(restored.request.catalogId, '101');
    expect(restored.pageNumber, 3);
    expect(restored.layoutMode, ExternalReaderLayoutMode.continuous);
    expect(restored.fitWidth, isFalse);
    restored.fitWidth = true;
    expect(restored.clone().fitWidth, isTrue);
    restored.layoutMode = ExternalReaderLayoutMode.bookNoCover;
    expect(restored.clone().layoutMode, ExternalReaderLayoutMode.bookNoCover);
    expect(restored.isPinned, isTrue);
    expect(clone.pageNumber, 2);
    expect(tabTypeIconData(restored), OtzariaIcons.document_pdf_24_regular);
    expect(tabContentIconData(restored), isNull);
    expect(restored.toJson(), isNot(contains('path')));
    expect(restored.request.toJson(), isNot(contains('path')));
  });

  test('external history round trip preserves provider, reader and reading state', () async {
    final tab = ExternalReaderTab(
      readerId: 'test.reader',
      request: request(101),
      pageNumber: 3,
      layoutMode: ExternalReaderLayoutMode.bookNoCover,
      fitWidth: true,
      zoom: 2.5,
      scrollAnchor: (page: 3, fraction: 0.4),
      continuousHorizontalFraction: 0.23,
      isPinned: true,
    )..historySlot = 'slot';
    expect(await bookmarkFromReadingTab(tab), isNull);
    tab.wasRead = true;
    final captured = (await bookmarkFromReadingTab(tab, workspaceName: 'desk'))!;
    tab.pageNumber = 5;
    tab.fitWidth = false;
    tab.continuousHorizontalFraction = 0.8;
    final saved = Bookmark.fromJson(captured.copyWith(workspaceId: 'desk-id').toJson());
    expect(saved.historyKey, contains('desk-id'));
    expect(saved.book, isA<ExternalLibraryBook>());
    expect((saved.book as ExternalLibraryBook).link, isEmpty);
    expect(saved.index, 3);
    expect(saved.externalReader!.request.bookUid, 'ext:oh:101');
    final restored = tabFromBookmark(saved) as ExternalReaderTab;
    expect(restored.readerId, 'test.reader');
    expect(restored.pageNumber, 3);
    expect(restored.layoutMode, ExternalReaderLayoutMode.bookNoCover);
    expect(restored.fitWidth, isTrue);
    expect(restored.historySlot, 'slot');
    expect(restored.zoom, 2.5);
    expect(restored.scrollAnchor, (page: 3, fraction: 0.4));
    expect(restored.continuousHorizontalFraction, 0.23);
    expect(restored.clone().continuousHorizontalFraction, 0.23);
    expect(restored.wasRead, isFalse);
    expect(restored.isPinned, isFalse);
    expect(saved.toJson()['externalReader'], isNot(contains('path')));
    expect(recentReadingBooks([saved, captured]), [saved]);

    final other = ExternalReaderTab(
      readerId: 'other.reader', request: request(101), pageNumber: 3,
    );
    final otherHistory = (await bookmarkFromReadingTab(
      other, useStoredPositionFallback: true,
    ))!;
    expect(otherHistory.readingBookKey, isNot(saved.readingBookKey));
    final hb = ExternalReaderTab(
      readerId: 'test.reader',
      request: ExternalReaderRequest(
        provider: 'hebrewbooks', catalogId: '101',
        bookUid: 'ext:hb:101', title: 'Book 101',
      ),
    );
    final hbHistory = (await bookmarkFromReadingTab(
      hb, useStoredPositionFallback: true,
    ))!;
    final local = Bookmark(ref: 'Local', book: TextBook(title: 'Local', id: 101), index: 0);
    expect(recentReadingBooks([saved, otherHistory, hbHistory, local]).length, 4);
    expect(Bookmark.fromJson(local.toJson()).externalReader, isNull);
  });

  test('sessions isolate books, render only requested pages and close once', () async {
    final reader = _Reader();
    final registry = ExternalPageReaderRegistry()
      ..register(readerId: 'test.reader', provider: 'otzar', reader: reader);
    final first = registry.createSession('test.reader', request(101))!;
    final second = registry.createSession('test.reader', request(202))!;
    expect(reader.requests, isEmpty);
    expect(await first.pageCount(), 3);
    expect(await second.pageCount(), 3);
    expect(reader.requests.map((r) => r.catalogId), ['101', '202']);
    final image = await first.renderPage(2);
    image.dispose();
    expect(reader.documents[0].renders, [2]);
    expect(reader.documents[0].pageCountReads, 1);
    expect(reader.documents[1].renders, isEmpty);
    await expectLater(first.renderPage(4), throwsRangeError);
    await expectLater(first.renderPage(1, maxEdge: 4096), throwsArgumentError);
    await first.close();
    await first.close();
    expect(reader.documents[0].closes, 1);
    expect(reader.documents[1].closes, 0);
    await expectLater(first.renderPage(1), throwsStateError);
    await second.close();
    expect(reader.documents[1].closes, 1);
    registry.unregister(readerId: 'test.reader', provider: 'otzar', reader: reader);
    expect(registry.createSession('test.reader', request(101)), isNull);
  });

  test('release drains all owned sessions and blocks creation until close completes', () async {
    final reader = _Reader();
    final other = _Reader();
    final registry = ExternalPageReaderRegistry()
      ..register(readerId: 'local', provider: 'otzar', reader: reader)
      ..register(readerId: 'other', provider: 'otzar', reader: other);
    final first = registry.createSession('local', request(101))!;
    final second = registry.createSession('local', request(202))!;
    final idle = registry.createSession('local', request(303))!;
    final unrelated = registry.createSession('other', request(101))!;
    await first.pageCount();
    await second.pageCount();
    await unrelated.pageCount();
    final gate = Completer<void>();
    final admissions = <ExternalReaderAdmission>[];
    registry.addListener(() => admissions.add(registry.admission('local', 'otzar')));
    reader.documents.first.pendingClose = gate;
    final release = registry.releaseSessions(readerId: 'local', provider: 'otzar');
    expect(registry.releaseSessions(readerId: 'local', provider: 'otzar'), same(release));
    expect(first.isClosed, isTrue);
    expect(second.isClosed, isTrue);
    expect(idle.isClosed, isTrue);
    expect(registry.createSession('local', request(404)), isNull);
    expect(registry.admission('local', 'otzar'), ExternalReaderAdmission.draining);
    expect(registry.admission('other', 'otzar'), ExternalReaderAdmission.available);
    expect(unrelated.isClosed, isFalse);
    expect(other.documents.single.closes, 0);
    await expectLater(first.pageCount(), throwsStateError);
    gate.complete();
    await release;
    expect(admissions, [
      ExternalReaderAdmission.draining,
      ExternalReaderAdmission.available,
    ]);
    expect(reader.documents.map((document) => document.closes), [1, 1]);
    expect(reader.requests, hasLength(2));
    final resumed = registry.createSession('local', request(404))!;
    await resumed.pageCount();
    await resumed.close();
    await unrelated.close();
    registry.dispose();
  });

  for (final fails in [false, true]) {
    test('retirement publishes final admission (fails: $fails)', () async {
      final reader = _Reader();
      final registry = ExternalPageReaderRegistry()
        ..register(readerId: 'local', provider: 'otzar', reader: reader);
      addTearDown(registry.dispose);
      final states = <ExternalReaderAdmission>[];
      registry.addListener(() => states.add(registry.admission('local', 'otzar')));
      final gate = Completer<void>();
      final retirement = registry.retireReader(
        readerId: 'local', provider: 'otzar', reader: reader,
        shutdown: () => gate.future,
      );
      expect(registry.createSession('local', request(101)), isNull);
      expect(states, [ExternalReaderAdmission.draining]);
      if (fails) {
        final rejected = expectLater(retirement, throwsStateError);
        gate.completeError(StateError('Native shutdown failed'));
        await rejected;
        expect(states.last, ExternalReaderAdmission.closeFailed);
        expect(() => registry.register(
          readerId: 'local', provider: 'otzar', reader: reader,
        ), throwsStateError);
      } else {
        gate.complete();
        await retirement;
        expect(states.last, ExternalReaderAdmission.unavailable);
        registry.register(readerId: 'local', provider: 'otzar', reader: reader);
        expect(states.last, ExternalReaderAdmission.available);
      }
    });
  }

  test('release during open closes the acquired document without reading metadata', () async {
    final reader = _PendingReader();
    final registry = ExternalPageReaderRegistry()
      ..register(readerId: 'local', provider: 'otzar', reader: reader);
    addTearDown(registry.dispose);
    final session = registry.createSession('local', request(101))!;
    final rejected = expectLater(session.pageCount(), throwsStateError);
    final released = registry.releaseSessions(readerId: 'local', provider: 'otzar');
    expect(session.isClosed, isTrue);
    expect(registry.createSession('local', request(202)), isNull);
    final document = _Document(count: 3, size: const ui.Size(600, 800));
    reader.opened.complete(document);
    await rejected;
    await released;
    expect(document.closes, 1);
    expect(document.renders, isEmpty);
    expect(document.metrics, isEmpty);
    expect(document.pageCountReads, 0);
  });

  test('malformed document ownership survives metadata rejection and failed close', () async {
    final document = _BrokenMetadataDocument()..failClose = true;
    final registry = ExternalPageReaderRegistry()
      ..register(readerId: 'local', provider: 'otzar', reader: _FixedReader(document));
    addTearDown(registry.dispose);
    final session = registry.createSession('local', request(101))!;
    await expectLater(session.pageCount(), throwsStateError);
    expect(document.closes, 0);
    await expectLater(session.close(), throwsStateError);
    expect(document.closes, 1);
    expect(registry.admission('local', 'otzar'), ExternalReaderAdmission.closeFailed);
    expect(registry.createSession('local', request(202)), isNull);
    await expectLater(
      registry.releaseSessions(readerId: 'local', provider: 'otzar'),
      throwsStateError,
    );
    expect(document.closes, 1);
  });

  for (final count in [0, ExternalPageSession.maxPageCount + 1]) {
    test('invalid page count ($count) never renders and closes once', () async {
      final reader = _Reader(count: count);
      final session = ExternalPageSession(reader, request(101));
      await expectLater(session.pageCount(), throwsFormatException);
      await expectLater(session.renderPage(1), throwsFormatException);
      expect(reader.documents.single.renders, isEmpty);
      await session.close();
      await session.close();
      expect(reader.documents.single.closes, 1);
    });
  }

  test('release invalidates old availability results even after drain completes', () async {
    final pending = Completer<bool>();
    final registry = ExternalPageReaderRegistry()
      ..register(readerId: 'local', provider: 'otzar', reader: _LocalReader((_) => pending.future));
    addTearDown(registry.dispose);
    final oldRevision = registry.storageRevision('local', 'otzar');
    final availability = registry.isLocallyAvailable('local', request(101));
    await registry.releaseSessions(readerId: 'local', provider: 'otzar');
    pending.complete(true);
    expect(await availability, isFalse);
    expect(registry.storageRevision('local', 'otzar'), isNot(same(oldRevision)));
    expect(await registry.isLocallyAvailable('local', request(101)), isTrue);
  });

  test('failed session close prevents a successful release on repeat', () async {
    final reader = _Reader();
    final registry = ExternalPageReaderRegistry()
      ..register(readerId: 'local', provider: 'otzar', reader: reader);
    final first = registry.createSession('local', request(101))!;
    final second = registry.createSession('local', request(202))!;
    await first.pageCount();
    await second.pageCount();
    reader.documents.first.failClose = true;
    await expectLater(
      registry.releaseSessions(readerId: 'local', provider: 'otzar'),
      throwsStateError,
    );
    expect(reader.documents.map((document) => document.closes), [1, 1]);
    await expectLater(
      registry.releaseSessions(readerId: 'local', provider: 'otzar'),
      throwsStateError,
    );
    expect(reader.documents.map((document) => document.closes), [1, 1]);
    registry.dispose();
  });

  testWidgets('release preserves tab and page then explicit retry opens a new session', (tester) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(1200, 800);
    addTearDown(tester.view.reset);
    final reader = _Reader(count: 5);
    final registry = ExternalPageReaderRegistry()
      ..register(readerId: 'local', provider: 'otzar', reader: reader);
    final tab = ExternalReaderTab(
      readerId: 'local', request: request(101), pageNumber: 3,
    );
    await tester.pumpWidget(MaterialApp(
      home: ExternalReaderScreen(tab: tab, registry: registry),
    ));
    await tester.pumpAndSettle();
    expect(find.byType(RawImage), findsOneWidget);
    expect(tab.pageNumber, 3);
    final closeGate = Completer<void>();
    reader.documents.single.pendingClose = closeGate;
    final release = registry.releaseSessions(readerId: 'local', provider: 'otzar');
    await tester.pumpAndSettle();
    expect(find.text('ממתין לסיום שחרור משאבי הספר'), findsOneWidget);
    expect(tester.widget<TextButton>(
      find.widgetWithText(TextButton, 'נסה לפתוח שוב'),
    ).onPressed, isNull);
    expect(reader.requests, hasLength(1));
    expect(find.byType(RawImage), findsNothing);
    closeGate.complete();
    await release;
    await tester.pumpAndSettle();
    expect(reader.documents.single.closes, 1);
    expect(find.byType(RawImage), findsNothing);
    expect(tab.pageNumber, 3);
    expect(reader.requests, hasLength(1));
    await tester.tap(find.text('נסה לפתוח שוב'));
    await tester.pumpAndSettle();
    expect(tab.pageNumber, 3);
    expect(reader.requests, hasLength(2));
    expect(find.byType(RawImage), findsOneWidget);
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pumpAndSettle();
    expect(reader.documents.map((document) => document.closes), [1, 1]);
    expect(tester.takeException(), isNull);
    registry.dispose();
  });

  for (final closeFails in [false, true]) {
    testWidgets('failed open drains before retry (close fails: $closeFails)',
        (tester) async {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(1200, 800);
      addTearDown(tester.view.reset);
      final gate = Completer<void>();
      final invalid = _Document(count: 0, size: const ui.Size(600, 800))
        ..pendingClose = gate
        ..failClose = closeFails;
      final reader = _Reader(createDocument: (number) => number == 1
          ? invalid
          : _Document(count: 3, size: const ui.Size(600, 800)));
      final registry = ExternalPageReaderRegistry()
        ..register(readerId: 'local', provider: 'otzar', reader: reader);
      addTearDown(registry.dispose);
      final tab = ExternalReaderTab(readerId: 'local', request: request(101));
      await tester.pumpWidget(MaterialApp(
        home: ExternalReaderScreen(tab: tab, registry: registry),
      ));
      // A pending close intentionally keeps the loading indicator active.
      await tester.pump();
      expect(invalid.closes, 1);
      expect(reader.requests, hasLength(1));
      expect(find.text('נסה לפתוח שוב'), findsNothing);
      expect(tab.wasRead, isFalse);
      // A registry notification from an unrelated reader must not end loading
      // while this failed open still owns a native document.
      registry.register(readerId: 'other', provider: 'otzar', reader: _Reader());
      await tester.pump();
      await tester.pump();
      expect(find.text('נסה לפתוח שוב'), findsNothing);
      expect(reader.requests, hasLength(1));
      gate.complete();
      await tester.pumpAndSettle();
      expect(find.text(closeFails
          ? 'לא ניתן לשחרר את משאבי הספר בבטחה'
          : 'מבנה הספר אינו תקין או אינו נתמך'), findsOneWidget);
      final retry = find.widgetWithText(TextButton, 'נסה לפתוח שוב');
      if (closeFails) {
        expect(tester.widget<TextButton>(retry).onPressed, isNull);
        expect(reader.requests, hasLength(1));
        expect(find.byType(RawImage), findsNothing);
        expect(tab.wasRead, isFalse);
      } else {
        expect(tester.widget<TextButton>(retry).onPressed, isNotNull);
        await tester.tap(retry);
        await tester.pumpAndSettle();
        expect(reader.requests, hasLength(2));
        expect(find.byType(RawImage), findsOneWidget);
        expect(tab.wasRead, isTrue);
      }
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pumpAndSettle();
      expect(reader.documents.every((doc) => doc.closes == 1), isTrue);
      expect(tester.takeException(), isNull);
    });
  }

  test('external print uses independent sessions and release drains export', () async {
    final reader = _PrintableReader();
    final registry = ExternalPageReaderRegistry()
      ..register(readerId: 'print', provider: 'otzar', reader: reader);
    addTearDown(registry.dispose);
    final anchor = registry.createSession('print', request(101))!;
    expect(await anchor.pageCount(), 5);
    final source = ExternalDirectPrintSource(
      registry: registry, readerId: 'print', request: request(101), anchor: anchor,
    );
    final validate = await source.captureOutputValidity();
    final preview = await source.openPreview();
    expect(await preview.measurePage(3), const ui.Size(600, 800));
    await preview.close();
    expect(reader.documents[1].closes, 1);
    expect(reader.documents.first.closes, 0);
    final cancellation = PdfExportCancellationToken();
    addTearDown(cancellation.dispose);
    final work = source.writePdfRange(
      startPage: 2, endPage: 3, quality: DirectPrintQuality.high,
      outputPath: 'unused', cancellation: cancellation,
    );
    final rejected = expectLater(work, throwsStateError);
    while (reader.documents.length < 3) {
      await Future<void>.delayed(Duration.zero);
    }
    final exporting = reader.documents.last;
    await exporting.entered.future;
    final released = registry.releaseSessions(readerId: 'print', provider: 'otzar');
    expect(validate, throwsStateError);
    expect(exporting.closes, 0);
    exporting.finish.complete();
    await rejected;
    await released;
    expect(reader.documents.map((doc) => doc.closes), [1, 1, 1]);
  });

  test('cancelled export does not open an independent document', () async {
    final reader = _PrintableReader();
    final registry = ExternalPageReaderRegistry()
      ..register(readerId: 'print', provider: 'otzar', reader: reader);
    addTearDown(registry.dispose);
    final anchor = registry.createSession('print', request(101))!;
    await anchor.pageCount();
    addTearDown(anchor.close);
    final source = ExternalDirectPrintSource(
      registry: registry, readerId: 'print', request: request(101), anchor: anchor,
    );
    final cancellation = PdfExportCancellationToken()..cancel();
    addTearDown(cancellation.dispose);
    await expectLater(
      source.writePdfRange(
        startPage: 1, endPage: 2, quality: DirectPrintQuality.high,
        outputPath: 'unused', cancellation: cancellation,
      ),
      throwsA(isA<PdfExportCancelledException>()),
    );
    expect(reader.documents, hasLength(1));
    expect(reader.documents.single.closes, 0);
    expect(anchor.supportsPrinting, isTrue);
  });

  for (final failClose in [false, true]) {
    test('cancel during native export drains before returning (close fails: $failClose)', () async {
      final reader = _PrintableReader();
      final registry = ExternalPageReaderRegistry()
        ..register(readerId: 'print', provider: 'otzar', reader: reader);
      addTearDown(registry.dispose);
      final anchor = registry.createSession('print', request(101))!;
      await anchor.pageCount();
      addTearDown(anchor.close);
      final source = ExternalDirectPrintSource(
        registry: registry, readerId: 'print', request: request(101), anchor: anchor,
      );
      final cancellation = PdfExportCancellationToken();
      addTearDown(cancellation.dispose);
      var finished = false;
      final work = source.writePdfRange(
        startPage: 1, endPage: 2, quality: DirectPrintQuality.high,
        outputPath: 'unused', cancellation: cancellation,
      ).whenComplete(() {
        finished = true;
      });
      final rejected = expectLater(
        work,
        failClose ? throwsStateError : throwsA(isA<PdfExportCancelledException>()),
      );
      await Future<void>.delayed(Duration.zero);
      expect(reader.documents, hasLength(2));
      final exporting = reader.documents.last;
      await exporting.entered.future;
      final closeGate = Completer<void>();
      exporting
        ..pendingClose = closeGate
        ..failClose = failClose;
      cancellation.cancel();
      expect(exporting.closes, 0);
      exporting.finish.complete();
      await Future<void>.delayed(Duration.zero);
      expect(exporting.closes, 1);
      expect(finished, isFalse);
      expect(reader.documents.first.closes, 0);
      closeGate.complete();
      await rejected;
      expect(exporting.closes, 1);
      expect(reader.documents.first.closes, 0);
      expect(
        registry.admission('print', 'otzar'),
        failClose ? ExternalReaderAdmission.closeFailed : ExternalReaderAdmission.available,
      );
    });
  }

  test('cancel while export document closes cannot publish successful output', () async {
    final reader = _PrintableReader();
    final registry = ExternalPageReaderRegistry()
      ..register(readerId: 'print', provider: 'otzar', reader: reader);
    addTearDown(registry.dispose);
    final anchor = registry.createSession('print', request(101))!;
    await anchor.pageCount();
    addTearDown(anchor.close);
    final source = ExternalDirectPrintSource(
      registry: registry, readerId: 'print', request: request(101), anchor: anchor,
    );
    final cancellation = PdfExportCancellationToken();
    addTearDown(cancellation.dispose);
    var finished = false;
    final work = source.writePdfRange(
      startPage: 1, endPage: 2, quality: DirectPrintQuality.high,
      outputPath: 'unused', cancellation: cancellation,
    ).whenComplete(() {
      finished = true;
    });
    final rejected = expectLater(work, throwsA(isA<PdfExportCancelledException>()));
    await Future<void>.delayed(Duration.zero);
    expect(reader.documents, hasLength(2));
    final exporting = reader.documents.last;
    await exporting.entered.future;
    final closeGate = Completer<void>();
    exporting.pendingClose = closeGate;
    exporting.finish.complete();
    await Future<void>.delayed(Duration.zero);
    expect(exporting.closes, 1);
    expect(finished, isFalse);
    cancellation.cancel();
    closeGate.complete();
    await rejected;
    expect(exporting.closes, 1);
    expect(reader.documents.first.closes, 0);
    expect(registry.admission('print', 'otzar'), ExternalReaderAdmission.available);
  });

  test('print preview rejects invalid initial geometry and drains its independent document', () async {
    final reader = _PrintableReader(size: ui.Size.zero);
    final registry = ExternalPageReaderRegistry()
      ..register(readerId: 'print', provider: 'otzar', reader: reader);
    addTearDown(registry.dispose);
    final anchor = registry.createSession('print', request(101))!;
    await anchor.pageCount();
    final source = ExternalDirectPrintSource(
      registry: registry, readerId: 'print', request: request(101), anchor: anchor,
    );
    await expectLater(source.openPreview(), throwsFormatException);
    expect(reader.documents.map((doc) => doc.closes), [0, 1]);
    expect(reader.documents.last.renders, isEmpty);
    await anchor.close();
  });

  test('registration is provider-specific and cannot be silently replaced', () {
    final reader = _Reader();
    final registry = ExternalPageReaderRegistry()
      ..register(readerId: 'test.reader', provider: 'hebrewbooks', reader: reader);
    expect(registry.createSession('test.reader', request(101)), isNull);
    expect(
      () => registry.register(
        readerId: 'test.reader',
        provider: 'hebrewbooks',
        reader: _Reader(),
      ),
      throwsStateError,
    );
    expect(reader.requests, isEmpty);
  });

  test('local availability is opt-in and provider specific without opening', () async {
    final probes = <String>[];
    final reader = _LocalReader((request) async {
      probes.add(request.catalogId);
      return request.catalogId == '101';
    });
    final registry = ExternalPageReaderRegistry()
      ..register(readerId: 'local', provider: 'otzar', reader: reader)
      ..register(readerId: 'legacy', provider: 'otzar', reader: _Reader())
      ..register(readerId: 'other', provider: 'hebrewbooks', reader: reader);
    expect(registry.localReaderIds('otzar'), ['local']);
    expect(registry.localReaderIds('hebrewbooks'), ['other']);
    expect(await registry.isLocallyAvailable('legacy', request(101)), isFalse);
    expect(await registry.isLocallyAvailable('other', request(101)), isFalse);
    expect(await registry.isLocallyAvailable('missing', request(101)), isFalse);
    expect(await registry.isLocallyAvailable('local', request(101)), isTrue);
    expect(await registry.isLocallyAvailable('local', request(102)), isFalse);
    expect(probes, ['101', '102']);
    expect(reader.requests, isEmpty);
  });

  test('availability from a revoked registration cannot publish', () async {
    final pending = Completer<bool>();
    final reader = _LocalReader((_) => pending.future);
    final registry = ExternalPageReaderRegistry()
      ..register(readerId: 'local', provider: 'otzar', reader: reader);
    final result = registry.isLocallyAvailable('local', request(101));
    registry.unregister(readerId: 'local', provider: 'otzar', reader: reader);
    registry.register(readerId: 'local', provider: 'otzar', reader: reader);
    pending.complete(true);
    expect(await result, isFalse);
    expect(await registry.isLocallyAvailable('local', request(101)), isTrue);
    expect(reader.requests, isEmpty);
  });

  test('storage change invalidates pending availability without unregistering', () async {
    final pending = Completer<bool>();
    final reader = _LocalReader((_) => pending.future);
    final registry = ExternalPageReaderRegistry()
      ..register(readerId: 'local', provider: 'otzar', reader: reader);
    addTearDown(registry.dispose);
    var changes = 0;
    registry.addListener(() => changes++);
    final result = registry.isLocallyAvailable('local', request(101));
    registry.localAvailabilityChanged(
      readerId: 'local', provider: 'otzar', reader: reader,
    );
    pending.complete(true);
    expect(await result, isFalse);
    expect(changes, 1);
    expect(await registry.isLocallyAvailable('local', request(101)), isTrue);
  });

  test('availability probe exception is not a successful open', () async {
    final reader = _LocalReader((_) async => throw Exception('unavailable'));
    final registry = ExternalPageReaderRegistry()
      ..register(readerId: 'local', provider: 'otzar', reader: reader);
    expect(await registry.isLocallyAvailable('local', request(101)), isFalse);
    expect(reader.requests, isEmpty);
  });

  test('closing rejects concurrent renders and waits for pending work', () async {
    final reader = _Reader();
    final session = ExternalPageSession(reader, request(101));
    await session.pageCount();
    final document = reader.documents.single;
    document.pending = Completer<ui.Image>();
    final render = session.renderPage(1);
    final rejected = expectLater(render, throwsStateError);
    await expectLater(session.renderPage(2), throwsStateError);
    final close = session.close();
    expect(document.closes, 0);
    document.pending!.complete(sampleImage());
    await rejected;
    await close;
    expect(document.closes, 1);
  });

  testWidgets('external reader uses configured previous-location shortcut', (tester) async {
    final reader = _Reader();
    final registry = ExternalPageReaderRegistry()
      ..register(readerId: 'test.reader', provider: 'otzar', reader: reader);
    final tab = ExternalReaderTab(readerId: 'test.reader', request: request(101));
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(1200, 600);
    addTearDown(tester.view.reset);
    addTearDown(registry.dispose);
    await tester.pumpWidget(MaterialApp(home: Directionality(
      textDirection: TextDirection.rtl,
      child: ExternalReaderScreen(tab: tab, registry: registry),
    )));
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('הבא'));
    await tester.pumpAndSettle();
    expect(tab.pageNumber, 2);
    await tester.tap(find.byType(RawImage).first);
    await tester.pump();
    await tester.sendKeyDownEvent(LogicalKeyboardKey.altLeft);
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowLeft);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.altLeft);
    await tester.pumpAndSettle();
    expect(tab.pageNumber, 1);
    expect(tab.canGoForward, isTrue);
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump();
  });

  testWidgets('native screen renders one page and navigates without PDF', (tester) async {
    final reader = _Reader();
    final registry = ExternalPageReaderRegistry()
      ..register(readerId: 'test.reader', provider: 'otzar', reader: reader);
    final tab = ExternalReaderTab(readerId: 'test.reader', request: request(101));
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(1200, 600);
    addTearDown(tester.view.reset);
    await tester.pumpWidget(MaterialApp(
      home: Directionality(
        textDirection: TextDirection.rtl,
        child: ExternalReaderScreen(tab: tab, registry: registry),
      ),
    ));
    await tester.pumpAndSettle();
    expect(find.byType(RawImage), findsOneWidget);
    expect(find.byType(AppTopBar), findsOneWidget);
    expect(find.byType(ReaderNavCenter), findsOneWidget);
    expect(find.byType(ReaderPageNumberField), findsOneWidget);
    expect(find.byType(ResponsiveActionBar), findsOneWidget);
    expect(find.text('1/3'), findsOneWidget);
    expect(reader.documents.single.renders.first, 1);
    expect(reader.documents.single.renders.length, lessThanOrEqualTo(3));
    await tester.tap(find.byTooltip('הבא'));
    await tester.pumpAndSettle();
    expect(find.text('2/3'), findsOneWidget);
    expect(tab.pageNumber, 2);
    expect((await bookmarkFromReadingTab(tab))!.index, 2);
    expect(reader.documents.single.renders, containsAll([1, 2]));
    await tester.tap(find.text('2/3'));
    await tester.pump(const Duration(milliseconds: 60));
    await tester.enterText(find.byType(TextField), '3');
    await tester.testTextInput.receiveAction(TextInputAction.done);
    await tester.pumpAndSettle();
    expect(tab.pageNumber, 3);
    expect(find.text('3/3'), findsOneWidget);
    await tester.tap(find.byTooltip('הגדל את התצוגה'));
    await tester.pump();
    expect(find.byType(PdfZoomBar), findsOneWidget);
    expect(find.text('125%'), findsOneWidget);
    expect(reader.documents.single.renders, containsAll([1, 2, 3]));
    await tester.pump(const Duration(seconds: 3));
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(360, 640);
    await tester.pumpAndSettle();
    expect(find.byType(AppTopBar), findsOneWidget);
    expect(find.byType(RawImage), findsOneWidget);
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump();
    expect(reader.documents.single.closes, 1);
  });

  testWidgets('shared navigation pane jumps to a page and preserves the tab', (tester) async {
    final reader = _Reader();
    final registry = ExternalPageReaderRegistry()
      ..register(readerId: 'test.reader', provider: 'otzar', reader: reader);
    final tab = ExternalReaderTab(readerId: 'test.reader', request: request(101));
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(1200, 600);
    addTearDown(tester.view.reset);
    await tester.pumpWidget(MaterialApp(
      home: Directionality(
        textDirection: TextDirection.rtl,
        child: ExternalReaderScreen(tab: tab, registry: registry),
      ),
    ));
    await tester.pumpAndSettle();
    await tester.tap(find.byType(NavPanelToggleButton));
    await tester.pumpAndSettle();
    expect(find.text('עמוד 3'), findsOneWidget);
    await tester.tap(find.text('עמוד 3'));
    await tester.pumpAndSettle();
    expect(tab.pageNumber, 3);
    expect(reader.documents.length, 1);
    await tester.tap(find.text('דפים'));
    await tester.pumpAndSettle();
    expect(reader.documents.single.edges, contains(ExternalRasterWindow.thumbnailEdge));
    await tester.tap(find.byType(NavPanelToggleButton));
    await tester.pumpAndSettle();
    expect(tab.pageNumber, 3);
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump();
    expect(reader.documents.single.closes, 1);
    registry.dispose();
  });

  test('continuous layout is indexed and bounds visible pages', () {
    final layout = ExternalContinuousLayout(
      pageSizes: List.filled(1000, const ui.Size(800, 100)),
      viewport: const ui.Size(800, 600),
      zoom: 1,
    );
    expect(layout.pageAt(layout.offsetFor(731)), 731);
    expect(layout.visiblePages(layout.offsetFor(731) + 1).length, lessThanOrEqualTo(3));
    expect(layout.visiblePages(layout.offsetFor(1000)), [1000]);
  });

  test('uniform layout matches the dense geometry path at zoom and margin boundaries', () {
    const count = 128;
    for (final size in [
      const ui.Size(600, 800),
      const ui.Size(1200, 500),
      const ui.Size(800, 100),
    ]) {
      for (final zoom in [1.0, 1.83, 4.0]) {
        for (final fitWidth in [false, true]) {
          const viewport = ui.Size(913, 657);
          final uniform = ExternalContinuousLayout(
            pageSizes: List.filled(count, size),
            viewport: viewport,
            zoom: zoom,
            fitWidth: fitWidth,
          );
          // A different final page forces the original dense path, without
          // changing any prefix geometry for the preceding identical pages.
          final dense = ExternalContinuousLayout(
            pageSizes: [...List.filled(count, size), const ui.Size(333, 777)],
            viewport: viewport,
            zoom: zoom,
            fitWidth: fitWidth,
          );
          expect(uniform.totalExtent, dense.offsetFor(count + 1));
          for (var index = 0; index < count; index++) {
            expect(uniform.pageRect(index), dense.pageRect(index));
            expect(uniform.extent(index), dense.extent(index));
            expect(uniform.offsetFor(index + 1), dense.offsetFor(index + 1));
          }
          for (final page in [1, 23, 64, 100]) {
            final rect = uniform.pageRect(page - 1);
            for (final offset in [
              uniform.offsetFor(page),
              rect.top,
              rect.center.dy,
              rect.bottom - 0.001,
            ]) {
              expect(uniform.readingPageAt(offset), dense.readingPageAt(offset));
              expect(uniform.visiblePages(offset), dense.visiblePages(offset));
              expect(uniform.anchorAt(offset), dense.anchorAt(offset));
            }
          }
        }
      }
    }
  });

  test('uniform 100000-page layout preserves navigation and bounded visibility', () {
    const count = 100000;
    final layout = ExternalContinuousLayout(
      pageSizes: List.filled(count, const ui.Size(600, 800)),
      viewport: const ui.Size(913, 657),
      zoom: 1.83,
    );
    expect(layout.count, count);
    for (final page in [1, 50000, count]) {
      final offset = layout.offsetFor(page);
      expect(layout.pageAt(offset), page);
      final rect = layout.pageRect(page - 1);
      final point = rect.center;
      final anchor = layout.focalAnchorAt(point);
      expect(anchor.vertical.page, page);
      final restored = layout.pointForFocalAnchor(anchor);
      expect(restored.dx, closeTo(point.dx, 0.000001));
      expect(restored.dy, closeTo(point.dy, 0.000001));
      expect(layout.visiblePages(offset).length, lessThanOrEqualTo(3));
    }
    expect(layout.visiblePages(layout.offsetFor(count)), [count]);
    expect(() => layout.pageRect(-1), throwsRangeError);
    expect(() => layout.pageRect(count), throwsRangeError);
    expect(
      () => ExternalContinuousLayout(
        pageSizes: List.filled(5, ui.Size.zero),
        viewport: const ui.Size(913, 657),
        zoom: 1,
      ),
      throwsArgumentError,
    );
  });

  test('fit width uses the available width and spread geometry stays proportional', () {
    const viewport = ui.Size(1000, 600);
    const sizes = [ui.Size(600, 800), ui.Size(600, 800)];
    final full = ExternalContinuousLayout(pageSizes: sizes, viewport: viewport, zoom: 1);
    final wide = ExternalContinuousLayout(
      pageSizes: sizes, viewport: viewport, zoom: 1, fitWidth: true,
    );
    expect(full.pageRect(0).height, closeTo(584, 0.001));
    expect(wide.pageRect(0).width, closeTo(984, 0.001));
    expect(wide.pageRect(0).height, greaterThan(viewport.height));
    expect(wide.readingPageAt(wide.offsetFor(2)), 2);
    final spread = externalSpreadRects(
      pages: [1, 2], sizes: sizes, viewport: viewport,
      hasCover: false, fitWidth: true,
    );
    expect(spread[1]!.right, closeTo(992, 0.001));
    expect(spread[2]!.left, closeTo(8, 0.001));
    expect(spread[1]!.bottom, greaterThan(viewport.height));
  });

  test('continuous anchor preserves page coordinates across layout changes', () {
    const sizes = [ui.Size(600, 800), ui.Size(600, 800)];
    final before = ExternalContinuousLayout(
      pageSizes: sizes, viewport: const ui.Size(800, 600), zoom: 2,
    );
    final after = ExternalContinuousLayout(
      pageSizes: sizes, viewport: const ui.Size(1000, 500), zoom: 3,
      fitWidth: true,
    );
    final rect = before.pageRect(1);
    final anchor = before.anchorAt(rect.top + rect.height * 0.37);
    expect(anchor.page, 2);
    expect(anchor.fraction, closeTo(0.37, 0.000001));
    final newRect = after.pageRect(1);
    expect(after.offsetForAnchor(anchor),
        closeTo(newRect.top + newRect.height * 0.37, 0.000001));
    expect(after.offsetForAnchor(before.anchorAt(before.offsetFor(2))),
        closeTo(after.offsetFor(2), 0.000001));
    expect(after.offsetForAnchor(before.anchorAt(rect.bottom + 4)),
        closeTo(newRect.bottom + 4, 0.000001));
  });

  test('focal anchor maps both axes to original page coordinates', () {
    const sizes = [ui.Size(450, 800), ui.Size(1200, 500)];
    final before = ExternalContinuousLayout(
      pageSizes: sizes,
      viewport: const Size(800, 600),
      zoom: 1.5,
    );
    final after = ExternalContinuousLayout(
      pageSizes: sizes,
      viewport: const Size(1000, 500),
      zoom: 3,
      fitWidth: true,
    );
    final rect = before.pageRect(1);
    final point = Offset(
      rect.left + rect.width * 0.24,
      rect.top + rect.height * 0.71,
    );
    final anchor = before.focalAnchorAt(point);
    expect(anchor.vertical.page, 2);
    expect(anchor.vertical.fraction, closeTo(0.71, 0.000001));
    expect(anchor.horizontalFraction, closeTo(0.24, 0.000001));
    final target = after.pageRect(1);
    final mapped = after.pointForFocalAnchor(anchor);
    expect(mapped.dx, closeTo(target.left + target.width * 0.24, 0.000001));
    expect(mapped.dy, closeTo(target.top + target.height * 0.71, 0.000001));
    final margin = before.focalAnchorAt(Offset(rect.left - 4, rect.top));
    expect(margin.horizontalFraction, lessThan(0));
    expect(after.pointForFocalAnchor(margin).dx, lessThan(target.left));
  });

  for (final direction in TextDirection.values) {
    testWidgets('trackpad pinch anchors both axes and persists zoom ($direction)',
        (tester) async {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(1200, 800);
      addTearDown(tester.view.reset);
      final reader = _Reader(count: 5);
      final registry = ExternalPageReaderRegistry()
        ..register(readerId: 'test.reader', provider: 'otzar', reader: reader);
      final tab = ExternalReaderTab(
        readerId: 'test.reader', request: request(101), pageNumber: 2,
      );
      await tester.pumpWidget(MaterialApp(
        home: Directionality(
          textDirection: direction,
          child: ExternalReaderScreen(tab: tab, registry: registry),
        ),
      ));
      await tester.pumpAndSettle();
      final page = find.byWidgetPredicate(
        (widget) => widget is ExternalRasterPage && widget.page == 2,
      );
      Offset focalOfPage() {
        final rect = tester.getRect(page);
        return Offset(
          rect.left + rect.width * 0.35,
          rect.top + rect.height * 0.42,
        );
      }
      final focal = focalOfPage();
      final pad = TestPointer(11, PointerDeviceKind.trackpad);
      await tester.sendEventToBinding(pad.panZoomStart(focal));
      await tester.sendEventToBinding(pad.panZoomUpdate(focal, scale: 1.4));
      await tester.pumpAndSettle();
      expect(tab.zoom, closeTo(1.4, 0.000001));
      expect(focalOfPage().dx, closeTo(focal.dx, 1));
      expect(focalOfPage().dy, closeTo(focal.dy, 1));

      // Scale is cumulative. End before painting the final zoom update.
      await tester.sendEventToBinding(pad.panZoomUpdate(focal, scale: 2));
      await tester.sendEventToBinding(pad.panZoomEnd());
      await tester.pumpAndSettle();
      expect(tab.zoom, closeTo(2, 0.000001));
      expect(tab.pageNumber, 2);
      expect(focalOfPage().dx, closeTo(focal.dx, 1));
      expect(focalOfPage().dy, closeTo(focal.dy, 1));
      final restored = ExternalReaderTab.fromJson(tab.toJson());
      expect(restored.zoom, 2);
      expect(restored.scrollAnchor, tab.scrollAnchor);
      restored.dispose();

      final pinch = TestPointer(12, PointerDeviceKind.trackpad);
      await tester.sendEventToBinding(pinch.panZoomStart(focal));
      await tester.sendEventToBinding(pinch.panZoomUpdate(focal, scale: 8));
      await tester.pumpAndSettle();
      expect(tab.zoom, 4);
      await tester.sendEventToBinding(pinch.panZoomUpdate(focal, scale: 0.1));
      await tester.sendEventToBinding(pinch.panZoomEnd());
      await tester.pumpAndSettle();
      expect(tab.zoom, 1);
      expect(tab.pageNumber, 2);
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pumpAndSettle();
      expect(reader.documents.single.closes, 1);
      expect(tester.takeException(), isNull);
    });
  }

  testWidgets('ordinary trackpad scroll does not zoom and explicit jump wins',
      (tester) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(1200, 800);
    addTearDown(tester.view.reset);
    final reader = _Reader(count: 8);
    final registry = ExternalPageReaderRegistry()
      ..register(readerId: 'test.reader', provider: 'otzar', reader: reader);
    final tab = ExternalReaderTab(
      readerId: 'test.reader', request: request(101), pageNumber: 2,
    );
    await tester.pumpWidget(MaterialApp(
      home: Directionality(
        textDirection: TextDirection.rtl,
        child: ExternalReaderScreen(tab: tab, registry: registry),
      ),
    ));
    await tester.pumpAndSettle();
    final scroll = find.byKey(const ValueKey('external-reader-vertical-scroll'));
    final controller = tester.widget<SingleChildScrollView>(scroll).controller!;
    final initialOffset = controller.offset;
    final focal = tester.getCenter(find.byType(ExternalContinuousView));
    final pan = TestPointer(21, PointerDeviceKind.trackpad);
    await tester.sendEventToBinding(pan.panZoomStart(focal));
    for (var step = 1; step <= 5; step++) {
      await tester.sendEventToBinding(pan.panZoomUpdate(
        focal, pan: Offset(0, -30.0 * step), scale: 1.0005,
      ));
      await tester.pump();
    }
    await tester.sendEventToBinding(pan.panZoomEnd());
    await tester.pumpAndSettle();
    expect(tab.zoom, 1);
    expect(controller.offset, greaterThan(initialOffset));

    final pinch = TestPointer(22, PointerDeviceKind.trackpad);
    await tester.sendEventToBinding(pinch.panZoomStart(focal));
    await tester.sendEventToBinding(pinch.panZoomUpdate(focal, scale: 1.5));
    tab.requestPageNavigation(6);
    await tester.pumpAndSettle();
    expect(tab.pageNumber, 6);
    expect(tab.zoom, 1.5);
    await tester.sendEventToBinding(pinch.panZoomUpdate(focal, scale: 3));
    await tester.sendEventToBinding(pinch.panZoomEnd());
    await tester.pumpAndSettle();
    expect(tab.pageNumber, 6);
    expect(tab.zoom, 1.5);
    final layout = ExternalContinuousLayout(
      pageSizes: List.filled(8, const Size(600, 800)),
      viewport: tester.getSize(find.byType(ExternalContinuousView)),
      zoom: 1.5,
    );
    expect(controller.offset, closeTo(layout.offsetFor(6), 0.01));
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pumpAndSettle();
    expect(reader.documents.single.closes, 1);
    expect(tester.takeException(), isNull);
  });

  testWidgets('spread native trackpad pinch changes and persists magnification',
      (tester) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(1200, 800);
    addTearDown(tester.view.reset);
    final reader = _Reader(count: 5);
    final registry = ExternalPageReaderRegistry()
      ..register(readerId: 'test.reader', provider: 'otzar', reader: reader);
    final tab = ExternalReaderTab(
      readerId: 'test.reader', request: request(101),
      pageNumber: 2, layoutMode: ExternalReaderLayoutMode.book,
    );
    await tester.pumpWidget(MaterialApp(
      home: Directionality(
        textDirection: TextDirection.rtl,
        child: ExternalReaderScreen(tab: tab, registry: registry),
      ),
    ));
    await tester.pumpAndSettle();
    final viewer = find.byType(InteractiveViewer);
    final transform = tester.widget<InteractiveViewer>(viewer)
        .transformationController!;
    final focal = tester.getCenter(viewer);
    final local = focal - tester.getTopLeft(viewer);
    final scene = transform.toScene(local);
    final pad = TestPointer(31, PointerDeviceKind.trackpad);
    await tester.sendEventToBinding(pad.panZoomStart(focal));
    for (final scale in [1.2, 1.5, 2.0]) {
      await tester.sendEventToBinding(pad.panZoomUpdate(focal, scale: scale));
      await tester.pump();
    }
    final peak = transform.value.getMaxScaleOnAxis();
    expect(peak, greaterThan(1.2));
    expect(peak, lessThanOrEqualTo(4));
    expect(transform.toScene(local).dx, closeTo(scene.dx, 1));
    expect(transform.toScene(local).dy, closeTo(scene.dy, 1));
    await tester.sendEventToBinding(pad.panZoomUpdate(focal, scale: 1.4));
    await tester.sendEventToBinding(pad.panZoomEnd());
    await tester.pumpAndSettle();
    final finalZoom = transform.value.getMaxScaleOnAxis();
    expect(finalZoom, lessThan(peak));
    expect(finalZoom, greaterThanOrEqualTo(1));
    expect(tab.zoom, closeTo(finalZoom, 0.000001));
    expect(tab.pageNumber, 2);
    final pan = TestPointer(32, PointerDeviceKind.trackpad);
    await tester.sendEventToBinding(pan.panZoomStart(focal));
    for (var step = 1; step <= 4; step++) {
      await tester.sendEventToBinding(pan.panZoomUpdate(
        focal, pan: Offset(20.0 * step, 0),
      ));
      await tester.pump();
    }
    await tester.sendEventToBinding(pan.panZoomEnd());
    await tester.pumpAndSettle();
    expect(tab.zoom, closeTo(finalZoom, 0.000001));
    expect(transform.value.getMaxScaleOnAxis(), closeTo(finalZoom, 0.000001));
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pumpAndSettle();
    expect(reader.documents.single.closes, 1);
    expect(tester.takeException(), isNull);
  });

  testWidgets('hidden continuous reader rejects the remainder of an old pinch',
      (tester) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(1200, 800);
    addTearDown(tester.view.reset);
    final reader = _Reader(count: 5);
    final registry = ExternalPageReaderRegistry()
      ..register(readerId: 'test.reader', provider: 'otzar', reader: reader);
    final tab = ExternalReaderTab(
      readerId: 'test.reader', request: request(101), pageNumber: 2,
    );
    final active = ValueNotifier(true);
    addTearDown(active.dispose);
    await tester.pumpWidget(MaterialApp(
      home: ValueListenableBuilder<bool>(
        valueListenable: active,
        builder: (_, visible, child) => TickerMode(
          enabled: visible, child: child!,
        ),
        child: ExternalReaderScreen(tab: tab, registry: registry),
      ),
    ));
    await tester.pumpAndSettle();
    final focal = tester.getCenter(find.byType(ExternalContinuousView));
    final pad = TestPointer(41, PointerDeviceKind.trackpad);
    await tester.sendEventToBinding(pad.panZoomStart(focal));
    await tester.sendEventToBinding(pad.panZoomUpdate(focal, scale: 1.5));
    await tester.pumpAndSettle();
    expect(tab.zoom, 1.5);
    active.value = false;
    await tester.pumpAndSettle();
    expect(find.byType(RawImage), findsNothing);
    active.value = true;
    await tester.pumpAndSettle();
    await tester.sendEventToBinding(pad.panZoomUpdate(focal, scale: 3));
    await tester.sendEventToBinding(pad.panZoomEnd());
    await tester.pumpAndSettle();
    expect(tab.zoom, 1.5);
    final fresh = TestPointer(42, PointerDeviceKind.trackpad);
    await tester.sendEventToBinding(fresh.panZoomStart(focal));
    await tester.sendEventToBinding(fresh.panZoomUpdate(focal, scale: 1.2));
    await tester.sendEventToBinding(fresh.panZoomEnd());
    await tester.pumpAndSettle();
    expect(tab.zoom, closeTo(1.8, 0.000001));
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pumpAndSettle();
    expect(reader.documents.single.closes, 1);
    expect(tester.takeException(), isNull);
  });

  testWidgets('switching to a spread and back retains the continuous anchor',
      (tester) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(1200, 800);
    addTearDown(tester.view.reset);
    final reader = _Reader(count: 6);
    final registry = ExternalPageReaderRegistry()
      ..register(readerId: 'test.reader', provider: 'otzar', reader: reader);
    final tab = ExternalReaderTab(
      readerId: 'test.reader', request: request(101), pageNumber: 2, zoom: 2,
    );
    await tester.pumpWidget(MaterialApp(
      home: Directionality(
        textDirection: TextDirection.rtl,
        child: ExternalReaderScreen(tab: tab, registry: registry),
      ),
    ));
    await tester.pumpAndSettle();
    final scroll = find.byKey(const ValueKey('external-reader-vertical-scroll'));
    ScrollController controller() =>
        tester.widget<SingleChildScrollView>(scroll).controller!;
    ScrollController horizontal() => tester.widget<SingleChildScrollView>(
      find.byKey(const ValueKey('external-reader-horizontal-scroll')),
    ).controller!;
    final layout = ExternalContinuousLayout(
      pageSizes: List.filled(6, const Size(600, 800)),
      viewport: tester.getSize(find.byType(ExternalContinuousView)),
      zoom: 2,
    );
    final rect = layout.pageRect(1);
    final offset = rect.top + rect.height * 0.32;
    controller().jumpTo(offset);
    expect(horizontal().position.maxScrollExtent, greaterThan(0));
    horizontal().jumpTo(horizontal().position.maxScrollExtent * 0.73);
    await tester.pumpAndSettle();
    final anchor = tab.scrollAnchor;
    expect(tab.continuousHorizontalFraction, closeTo(0.27, 0.000001));
    expect(anchor, isNotNull);
    final menu = find.byType(AppPopupMenuButton<ExternalReaderLayoutMode>);
    void changeMode(ExternalReaderLayoutMode mode) =>
        tester.widget<AppPopupMenuButton<ExternalReaderLayoutMode>>(menu)
            .onSelected!(mode);
    changeMode(ExternalReaderLayoutMode.book);
    await tester.pumpAndSettle();
    expect(tab.scrollAnchor, anchor);
    expect(tab.continuousHorizontalFraction, closeTo(0.27, 0.000001));
    changeMode(ExternalReaderLayoutMode.continuous);
    await tester.pumpAndSettle();
    expect(controller().offset, closeTo(offset, 0.01));
    expect(horizontal().offset,
        closeTo(horizontal().position.maxScrollExtent * 0.73, 0.01));
    expect(tab.pageNumber, 2);
    expect(tab.zoom, 2);
    changeMode(ExternalReaderLayoutMode.book);
    await tester.pumpAndSettle();
    tab.requestPageNavigation(4);
    await tester.pumpAndSettle();
    expect(tab.scrollAnchor, isNull);
    changeMode(ExternalReaderLayoutMode.continuous);
    await tester.pumpAndSettle();
    expect(tab.pageNumber, 4);
    expect(controller().offset, closeTo(layout.offsetFor(4), 0.01));
    expect(horizontal().offset,
        closeTo(horizontal().position.maxScrollExtent * 0.73, 0.01));
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pumpAndSettle();
    expect(reader.documents.single.closes, 1);
    expect(tester.takeException(), isNull);
  });

  testWidgets('continuous view retains scroll anchor and prioritizes navigation',
      (tester) async {
    final reader = _Reader(count: 5);
    final session = ExternalPageSession(reader, request(101));
    final sizes = await session.pageSizes();
    final window = ExternalRasterWindow(session);
    var page = 2;
    Future<void> show(double zoom, Size size, {bool fitWidth = false}) async {
      await tester.pumpWidget(MaterialApp(
        home: Center(
          child: SizedBox.fromSize(
            size: size,
            child: ExternalContinuousView(
              sizes: sizes,
              window: window,
              page: page,
              zoom: zoom,
              fitWidth: fitWidth,
              active: true,
              onPageChanged: (value) => page = value,
              onZoomChanged: (_) {},
            ),
          ),
        ),
      ));
      await tester.pumpAndSettle();
    }

    const firstSize = Size(600, 500);
    await show(2, firstSize);
    final controller = tester.widget<SingleChildScrollView>(
      find.byKey(const ValueKey('external-reader-vertical-scroll')),
    ).controller!;
    final first = ExternalContinuousLayout(
      pageSizes: sizes, viewport: firstSize, zoom: 2,
    );
    final rect = first.pageRect(1);
    controller.jumpTo(rect.top + rect.height * 0.35);
    await tester.pumpAndSettle();
    expect(page, 2);

    const secondSize = Size(700, 450);
    await show(3, secondSize);
    final second = ExternalContinuousLayout(
      pageSizes: sizes, viewport: secondSize, zoom: 3,
    );
    final newRect = second.pageRect(1);
    expect(controller.offset,
        closeTo(newRect.top + newRect.height * 0.35, 0.01));
    expect(page, 2);

    page = 4;
    await show(2, secondSize, fitWidth: true);
    final third = ExternalContinuousLayout(
      pageSizes: sizes, viewport: secondSize, zoom: 2, fitWidth: true,
    );
    expect(controller.offset, closeTo(third.offsetFor(4), 0.01));
    expect(page, 4);
    await tester.pumpWidget(const SizedBox.shrink());
    window.dispose();
    await session.close();
  });

  test('restored tabs reject malformed zoom and scroll anchors', () {
    final tab = ExternalReaderTab(readerId: 'test.reader', request: request(101));
    final json = tab.toJson();
    final invalid = ExternalReaderTab.fromJson({
      ...json,
      'zoom': double.nan,
      'scrollAnchor': {'page': 0, 'fraction': 9},
    });
    expect(invalid.zoom, 1);
    expect(invalid.scrollAnchor, isNull);
    final legacy = ExternalReaderTab.fromJson({...json}..remove('zoom'));
    expect(legacy.zoom, 1);
    expect(legacy.scrollAnchor, isNull);
    expect(legacy.continuousHorizontalFraction, 0.5);
    expect(legacy.toJson(), isNot(contains('continuousHorizontalFraction')));
    for (final value in [null, double.nan, double.infinity, -0.1, 1.1, '0.2']) {
      final restored = ExternalReaderTab.fromJson({
        ...json, 'continuousHorizontalFraction': value,
      });
      expect(restored.continuousHorizontalFraction, 0.5);
    }
    for (final value in [0.0, 0.27, 1.0]) {
      final restored = ExternalReaderTab.fromJson({
        ...json, 'continuousHorizontalFraction': value,
      });
      expect(restored.clone().continuousHorizontalFraction, value);
    }
  });

  testWidgets('continuous reader restores zoom and exact anchor from history',
      (tester) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(1200, 800);
    addTearDown(tester.view.reset);
    final reader = _Reader(count: 5);
    final registry = ExternalPageReaderRegistry()
      ..register(readerId: 'test.reader', provider: 'otzar', reader: reader);
    final tab = ExternalReaderTab(
      readerId: 'test.reader', request: request(101),
      pageNumber: 2, zoom: 2,
    );
    Future<void> show(ExternalReaderTab target, TextDirection direction) async {
      await tester.pumpWidget(MaterialApp(
        home: Directionality(
          textDirection: direction,
          child: ExternalReaderScreen(tab: target, registry: registry),
        ),
      ));
      await tester.pumpAndSettle();
    }

    final scroll = find.byKey(const ValueKey('external-reader-vertical-scroll'));
    ScrollController controller() =>
        tester.widget<SingleChildScrollView>(scroll).controller!;
    ScrollController horizontal() => tester.widget<SingleChildScrollView>(
      find.byKey(const ValueKey('external-reader-horizontal-scroll')),
    ).controller!;
    ExternalContinuousLayout layout() => ExternalContinuousLayout(
      pageSizes: List.filled(5, const ui.Size(600, 800)),
      viewport: tester.getSize(find.byType(ExternalContinuousView)),
      zoom: 2,
    );
    await show(tab, TextDirection.rtl);
    final first = layout().pageRect(1);
    controller().jumpTo(first.top + first.height * 0.38);
    expect(horizontal().position.maxScrollExtent, greaterThan(0));
    horizontal().jumpTo(horizontal().position.maxScrollExtent * 0.73);
    await tester.pumpAndSettle();
    expect(tab.pageNumber, 2);
    expect(tab.scrollAnchor!.fraction, closeTo(0.38, 0.000001));
    expect(tab.continuousHorizontalFraction, closeTo(0.27, 0.000001));
    final bookmark = (await bookmarkFromReadingTab(tab))!;
    final restored = tabFromBookmark(
      Bookmark.fromJson(bookmark.toJson()),
    ) as ExternalReaderTab;
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pumpAndSettle();
    tester.view.physicalSize = const Size(1000, 700);
    await show(restored, TextDirection.ltr);
    final second = layout().pageRect(1);
    expect(restored.zoom, 2);
    expect(restored.pageNumber, 2);
    expect(restored.continuousHorizontalFraction, closeTo(0.27, 0.000001));
    expect(horizontal().position.maxScrollExtent, greaterThan(0));
    expect(horizontal().offset,
        closeTo(horizontal().position.maxScrollExtent * 0.27, 0.01));
    expect(controller().offset, closeTo(second.top + second.height * 0.38, 0.01));
    await tester.tap(find.byTooltip('הבא'));
    await tester.pumpAndSettle();
    expect(restored.pageNumber, 3);
    expect(controller().offset, closeTo(layout().offsetFor(3), 0.01));
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pumpAndSettle();
    expect(reader.documents.length, 2);
    expect(reader.documents.every((document) => document.closes == 1), isTrue);
  });

  test('raster demand is bucketed and capped', () {
    expect(externalRasterEdge(const ui.Size(300, 500), 1), 512);
    expect(externalRasterEdge(const ui.Size(300, 501), 2), 1024);
    expect(externalRasterEdge(const ui.Size(300, 600), 2), 1536);
    expect(externalRasterEdge(const ui.Size(2000, 4000), 3), 2048);
    expect(externalRasterEdge(ui.Size.zero, 1), 512);
  });

  test('duplicate viewport page entries are rejected before rendering', () {
    final reader = _Reader();
    final session = ExternalPageSession(reader, request(101));
    final window = ExternalRasterWindow(session);
    addTearDown(window.dispose);
    addTearDown(session.close);
    expect(() => window.show([1, 1]), throwsArgumentError);
    expect(reader.requests, isEmpty);
  });

  testWidgets('raster upgrades retain prior image and reuse higher buckets', (tester) async {
    final reader = _Reader();
    final session = ExternalPageSession(reader, request(101));
    await session.pageCount();
    final doc = reader.documents.single;
    final window = ExternalRasterWindow(session);
    window.show([1], maxEdges: {1: 512});
    await tester.pump();
    final initial = window.imageFor(1);
    expect(initial, isNotNull);
    expect(doc.edges, [512]);
    doc.pending = Completer<ui.Image>();
    window.show([1], maxEdges: {1: 1024});
    await tester.pump();
    expect(window.imageFor(1), same(initial));
    expect(doc.edges, [512, 1024]);
    final pending = doc.pending!;
    doc.pending = null;
    pending.complete(sampleImage());
    await tester.pump();
    expect(window.imageFor(1), isNot(same(initial)));
    window.show([1], maxEdges: {1: 512});
    await tester.pump();
    expect(doc.edges, [512, 1024]);
    final upgraded = window.imageFor(1);
    doc.pending = Completer<ui.Image>();
    window.show([1], maxEdges: {1: 2048});
    await tester.pump();
    final failure = doc.pending!;
    doc.pending = null;
    failure.completeError(StateError('synthetic rendering failure'));
    await tester.pump();
    expect(window.failed(1), isTrue);
    expect(window.imageFor(1), same(upgraded));
    expect(doc.edges, [512, 1024, 2048]);
    window.retry(1);
    await tester.pump();
    expect(window.failed(1), isFalse);
    expect(doc.edges, [512, 1024, 2048, 2048]);
    expect(window.retainedCount, 1);
    window.dispose();
    await session.close();
  });

  testWidgets('shared fit action preserves page in continuous and spread modes', (tester) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(1400, 600);
    addTearDown(tester.view.reset);
    final reader = _Reader(count: 10);
    final registry = ExternalPageReaderRegistry()
      ..register(readerId: 'test.reader', provider: 'otzar', reader: reader);
    final tab = ExternalReaderTab(
      readerId: 'test.reader', request: request(101), pageNumber: 2,
    );
    await tester.pumpWidget(MaterialApp(
      home: Directionality(
        textDirection: TextDirection.rtl,
        child: ExternalReaderScreen(tab: tab, registry: registry),
      ),
    ));
    await tester.pumpAndSettle();
    final fitWidth = bookViewFitButtonVisual(nextIsPage: false).tooltip;
    final fitPage = bookViewFitButtonVisual(nextIsPage: true).tooltip;
    final original = tester.getSize(find.byType(ExternalRasterPage).first);
    await tester.tap(find.byTooltip(fitWidth));
    await tester.pumpAndSettle();
    expect(tab.fitWidth, isTrue);
    expect(tab.pageNumber, 2);
    expect(tester.getSize(find.byType(ExternalRasterPage).first).width,
        greaterThan(original.width));
    await tester.tap(find.byTooltip(fitPage));
    await tester.pumpAndSettle();
    expect(tab.fitWidth, isFalse);
    expect(tab.pageNumber, 2);

    final menu = find.byType(AppPopupMenuButton<ExternalReaderLayoutMode>);
    tester.widget<AppPopupMenuButton<ExternalReaderLayoutMode>>(menu)
        .onSelected!(ExternalReaderLayoutMode.book);
    await tester.pumpAndSettle();
    final small = tester.getSize(find.byType(ExternalRasterPage).first);
    await tester.tap(find.byTooltip(fitWidth));
    await tester.pumpAndSettle();
    expect(tab.fitWidth, isTrue);
    expect(tab.pageNumber, 2);
    expect(find.byType(RawImage), findsNWidgets(2));
    expect(tester.getSize(find.byType(ExternalRasterPage).first).height,
        greaterThan(small.height));
    final interactive = tester.widget<InteractiveViewer>(
      find.byType(InteractiveViewer),
    );
    await tester.drag(find.byType(InteractiveViewer), const Offset(0, -150));
    await tester.pumpAndSettle();
    expect(interactive.transformationController!.value.entry(1, 3), lessThan(0));
    await tester.tap(find.byTooltip(fitPage));
    await tester.pumpAndSettle();
    expect(tab.fitWidth, isFalse);
    expect(tab.pageNumber, 2);
    expect(interactive.transformationController!.value.entry(1, 3), 0);
    expect(reader.documents.length, 1);
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump();
    expect(reader.documents.single.closes, 1);
    expect(tester.takeException(), isNull);
  });

  test('estimated layout can jump to the last page before measurement', () async {
    const count = ExternalPageSession.maxPageCount;
    final doc = _LazyDocument(count: count, size: const ui.Size(800, 600));
    final session = ExternalPageSession(_FixedReader(doc), request(101));
    addTearDown(session.close);
    final sizes = (await session.initialPageSizes()) as ExternalEstimatedPageSizes;
    expect(sizes.overrides, isEmpty);
    final layout = ExternalContinuousLayout(
      pageSizes: sizes, viewport: const Size(1100, 750), zoom: 1,
    );
    expect(layout.pageAt(layout.offsetFor(count)), count);
    expect(layout.visiblePages(layout.offsetFor(count)), [count]);
    expect(doc.measured, isEmpty);
    expect(doc.renders, isEmpty);
    expect(() => sizes[count], throwsRangeError);
    expect(() => sizes[0] = ui.Size.zero, throwsUnsupportedError);
    expect(() => sizes.refined({0: sizes.first}), throwsRangeError);
    expect(() => sizes.refined({1: ui.Size.zero}), throwsFormatException);
  });

  test('measured exceptions match dense layout across zoom and fit modes', () async {
    final doc = _LazyDocument(count: 40, size: const ui.Size(800, 600));
    final session = ExternalPageSession(_FixedReader(doc), request(101));
    addTearDown(session.close);
    final original = (await session.initialPageSizes()) as ExternalEstimatedPageSizes;
    final sizes = original.refined(const {
      40: Size(900, 300), 1: Size(100, 800), 22: Size(500, 500),
    }).refined(const {21: Size(900, 200)});
    expect(original.overrides, isEmpty);
    expect(sizes[20], const Size(900, 200));
    expect(sizes.refined({21: original.estimate}).overrides.length, 3);
    expect(sizes.overrides.length, 4);
    expect(() => sizes.overrides.clear(), throwsUnsupportedError);
    for (final fit in [false, true]) {
      for (final zoom in [1.0, 1.37, 4.0]) {
        ExternalContinuousLayout build(List<Size> pages) => ExternalContinuousLayout(
          pageSizes: pages, viewport: const Size(1023, 791), zoom: zoom, fitWidth: fit,
        );
        final sparse = build(sizes);
        final dense = build(List<Size>.of(sizes));
        expect(sparse.totalExtent, closeTo(dense.totalExtent, 1e-6));
        for (var i = 0; i < sizes.length; i++) {
          final rect = sparse.pageRect(i);
          final reference = dense.pageRect(i);
          expect(rect.top, closeTo(reference.top, 1e-6));
          expect(rect.width, reference.width);
          expect(rect.height, closeTo(reference.height, 1e-6));
          expect(sparse.pageAt(sparse.offsetFor(i + 1)), i + 1);
          expect(sparse.extent(i), closeTo(dense.extent(i), 1e-6));
        }
      }
    }
  });

  test('lazy geometry reads only demanded pages and caches exact dimensions', () async {
    final doc = _LazyDocument(count: 1000, size: const ui.Size(800, 600));
    final session = ExternalPageSession(_FixedReader(doc), request(101));
    final sizes = await session.initialPageSizes();
    expect(sizes.length, 1000);
    expect(sizes[730], const ui.Size(600, 800));
    expect(doc.measured, isEmpty);
    await expectLater(session.pageSizes(), throwsStateError);
    final actual = <int, ui.Size>{};
    for (final edge in [512, 1024]) {
      final image = await session.renderPage(
        731, maxEdge: edge,
        onPageMeasured: (page, size) => actual[page] = size,
      );
      image.dispose();
    }
    expect(doc.measured, [731]);
    expect(doc.renders, [731, 731]);
    expect(actual, {731: const ui.Size(800, 600)});
    await session.close();
    expect(doc.closes, 1);
  });

  test('closing during lazy geometry waits and prevents stale rendering', () async {
    final doc = _LazyDocument(count: 1000, size: const ui.Size(800, 600));
    final session = ExternalPageSession(_FixedReader(doc), request(101));
    await session.initialPageSizes();
    final gate = Completer<ui.Size>();
    doc.pendingMeasure = gate;
    final work = session.renderPage(731);
    final rejected = expectLater(work, throwsStateError);
    // Let the render operation enter the asynchronous geometry request.
    await Future<void>.delayed(Duration.zero);
    expect(doc.measured, [731]);
    final closing = session.close();
    expect(doc.closes, 0);
    gate.complete(const ui.Size(800, 600));
    await rejected;
    await closing;
    expect(doc.renders, isEmpty);
    expect(doc.closes, 1);
  });

  test('invalid lazy geometry cannot reach rasterization', () async {
    final doc = _LazyDocument(count: 10, size: ui.Size.zero);
    final session = ExternalPageSession(_FixedReader(doc), request(101));
    await session.initialPageSizes();
    await expectLater(session.renderPage(1), throwsFormatException);
    expect(doc.renders, isEmpty);
    await session.close();
    expect(doc.closes, 1);
  });

  testWidgets('large lazy reader opens at saved page without scanning dimensions', (tester) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(1200, 800);
    addTearDown(tester.view.reset);
    final doc = _LazyDocument(count: 1000, size: const ui.Size(800, 600));
    final registry = ExternalPageReaderRegistry()
      ..register(readerId: 'lazy', provider: 'otzar', reader: _FixedReader(doc));
    final tab = ExternalReaderTab(
      readerId: 'lazy', request: request(101), pageNumber: 731,
    );
    await tester.pumpWidget(MaterialApp(
      home: ExternalReaderScreen(tab: tab, registry: registry),
    ));
    await tester.pumpAndSettle();
    expect(doc.measured, contains(731));
    expect(doc.measured.length, lessThan(10));
    expect(doc.renders.length, lessThan(10));
    expect(tab.pageNumber, 731);
    expect(find.byType(RawImage), findsWidgets);
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pumpAndSettle();
    expect(doc.closes, 1);
    expect(tester.takeException(), isNull);
    registry.dispose();
  });

  test('metadata validation rejects invalid dimensions without rendering', () async {
    final reader = _Reader(size: const ui.Size(0, 10));
    final session = ExternalPageSession(reader, request(101));
    await expectLater(session.pageSizes(), throwsFormatException);
    expect(reader.documents.single.renders, isEmpty);
    await session.close();
    expect(reader.documents.single.closes, 1);
  });

  test('spread geometry preserves proportions, common scale and RTL placement', () {
    const sizes = [ui.Size(600, 800), ui.Size(400, 700)];
    final rects = externalSpreadRects(
      pages: [1, 2],
      sizes: sizes,
      viewport: const ui.Size(1000, 700),
      hasCover: false,
    );
    final right = rects[1]!;
    final left = rects[2]!;
    expect(right.left, greaterThan(left.right));
    expect(right.top, left.top);
    expect(right.width / left.width, closeTo(600 / 400, 0.0001));
    expect(right.width / right.height, closeTo(600 / 800, 0.0001));
  });

  test('spread ranges use cover and no-cover semantics', () {
    final cover = ExternalReaderLayoutMode.book;
    final noCover = ExternalReaderLayoutMode.bookNoCover;
    expect(cover.pagesFor(1, 6), [1]);
    expect(cover.pagesFor(3, 6), [2, 3]);
    expect(cover.pagesFor(6, 6), [6]);
    expect(cover.next(1, 6), 2);
    expect(cover.previous(4), 3);
    expect(noCover.pagesFor(1, 5), [1, 2]);
    expect(noCover.pagesFor(5, 5), [5]);
  });

  test('prefetch follows direction and never leaves the book', () {
    expect(externalPrefetchPages([4, 5], 10, forward: true), [6, 7, 3]);
    expect(externalPrefetchPages([4, 5], 10, forward: false), [3, 2, 6]);
    expect(externalPrefetchPages([1], 2, forward: false), [2]);
    expect(externalPrefetchPages([10], 10, forward: true), [9]);
    expect(externalPrefetchPages([], 10, forward: true), isEmpty);
  });

  testWidgets('render the requested page before its visible neighbor', (tester) async {
    final doc = _LazyDocument(count: 20, size: const ui.Size(800, 600));
    final session = ExternalPageSession(_FixedReader(doc), request(101));
    await session.initialPageSizes();
    final window = ExternalRasterWindow(session);
    window.show(const [2, 3], focusPage: 3);
    await tester.pump();
    expect(doc.renders, [3, 2]);
    window.show(const [5, 6], focusPage: 7);
    await tester.pump();
    expect(doc.renders, [3, 2, 5, 6]);
    window.dispose();
    await session.close();
  });

  testWidgets('prefetch waits, reuses raster and promotes exact geometry', (tester) async {
    final doc = _LazyDocument(count: 20, size: const ui.Size(800, 600));
    final session = ExternalPageSession(_FixedReader(doc), request(101));
    await session.initialPageSizes();
    final published = <int, ui.Size>{};
    final window = ExternalRasterWindow(session,
      onPageMeasured: (page, size) => published[page] = size);
    window.show([4], maxEdges: {4: 512}, prefetch: {5: 512, 6: 512, 3: 512});
    await tester.pump();
    expect(doc.renders, [4]);
    await tester.pump(const Duration(milliseconds: 119));
    expect(doc.renders, [4]);
    await tester.pump(const Duration(milliseconds: 1));
    await tester.pump();
    expect(doc.renders, [4, 5, 6, 3]);
    expect(published.keys, [4]);
    expect(window.retainedPrefetchCount, 3);
    final prefetched = window.imageFor(5);
    expect(prefetched, isNotNull);
    window.show([5], maxEdges: {5: 512}, prefetch: {6: 512, 7: 512, 4: 512});
    await tester.pump();
    expect(window.imageFor(5), same(prefetched));
    expect(published[5], const ui.Size(800, 600));
    expect(doc.renders.where((page) => page == 5).length, 1);
    window.show([]);
    await tester.pump(ExternalRasterWindow.prefetchDelay);
    expect(window.retainedCount, 0);
    expect(doc.renders, [4, 5, 6, 3]);
    window.dispose();
    await session.close();
  });

  testWidgets('a jump discards stale prefetch and prioritizes the new visible page', (tester) async {
    final reader = _Reader(count: 1000);
    final session = ExternalPageSession(reader, request(101));
    await session.pageCount();
    final doc = reader.documents.single;
    final window = ExternalRasterWindow(session);
    window.show([1], maxEdges: {1: 512}, prefetch: {2: 512, 3: 512});
    await tester.pump();
    doc.pending = Completer<ui.Image>();
    await tester.pump(ExternalRasterWindow.prefetchDelay);
    expect(doc.renders, [1, 2]);
    window.show([731], maxEdges: {731: 512}, prefetch: {732: 512, 733: 512});
    final pending = doc.pending!;
    doc.pending = null;
    pending.complete(sampleImage());
    await tester.pump();
    expect(doc.renders, [1, 2, 731]);
    expect(window.imageFor(2), isNull);
    expect(window.imageFor(731), isNotNull);
    await tester.pump(ExternalRasterWindow.prefetchDelay);
    await tester.pump();
    expect(doc.renders, [1, 2, 731, 732, 733]);
    expect(window.retainedCount, 3);
    window.dispose();
    await session.close();
    expect(doc.closes, 1);
  });

  testWidgets('memory pressure trims predictions until visible pages change', (tester) async {
    final reader = _Reader(count: 20);
    final session = ExternalPageSession(reader, request(101));
    await session.pageCount();
    final doc = reader.documents.single;
    final window = ExternalRasterWindow(session);
    window.show([1], prefetch: {2: 512, 3: 512});
    await tester.pump();
    await tester.pump(ExternalRasterWindow.prefetchDelay);
    await tester.pump();
    expect(window.retainedPrefetchCount, 2);
    final visible = window.imageFor(1);
    expect(visible, isNotNull);
    window.trimPrefetch();
    expect(window.retainedCount, 1);
    expect(window.imageFor(1), same(visible));
    window.show([1], prefetch: {2: 512});
    await tester.pump(ExternalRasterWindow.prefetchDelay);
    expect(doc.renders, [1, 2, 3]);
    window.show([4], prefetch: {5: 512});
    await tester.pump();
    await tester.pump(ExternalRasterWindow.prefetchDelay);
    await tester.pump();
    expect(doc.renders, [1, 2, 3, 4, 5]);
    window.dispose();
    await session.close();
  });

  testWidgets('hidden window drops thumbnails and late prefetch together', (tester) async {
    final reader = _Reader(count: 20);
    final session = ExternalPageSession(reader, request(101));
    await session.pageCount();
    final doc = reader.documents.single;
    final window = ExternalRasterWindow(session);
    window.show([1], prefetch: {2: 512, 3: 512});
    await tester.pump();
    window.showThumbnails([6]);
    await tester.pump();
    expect(window.retainedThumbnailCount, 1);
    final pending = Completer<ui.Image>();
    doc.pending = pending;
    await tester.pump(ExternalRasterWindow.prefetchDelay);
    expect(doc.renders, [1, 6, 2]);
    var notifications = 0;
    window.addListener(() => notifications++);
    window.hide();
    expect(notifications, 1);
    expect(window.retainedThumbnailCount, 0);
    expect(window.retainedCount, 0);
    doc.pending = null;
    pending.complete(sampleImage());
    await tester.pump();
    expect(window.retainedCount, 0);
    expect(doc.renders, [1, 6, 2]);
    window.show([7]);
    await tester.pump();
    expect(window.imageFor(7), isNotNull);
    expect(reader.documents, hasLength(1));
    window.dispose();
    await session.close();
  });

  testWidgets('zoom changes during measurement decode only the final size', (tester) async {
    final doc = _LazyDocument(count: 20, size: const Size(600, 800));
    final session = ExternalPageSession(_FixedReader(doc), request(101));
    final window = ExternalRasterWindow(session);
    final gate = Completer<ui.Size>();
    doc.pendingMeasure = gate;
    window.show([1], maxEdges: {1: 512});
    await tester.pump();
    expect(doc.measured, [1]);
    window.show([1], maxEdges: {1: 1024});
    window.show([1], maxEdges: {1: 2048});
    gate.complete(doc.size);
    await tester.pump();
    expect(doc.measured, [1]);
    expect(doc.edges, [2048]);
    expect(window.failed(1), isFalse);
    window.dispose();
    await session.close();
  });

  testWidgets('hide and return ignores an earlier failure for the same page', (tester) async {
    final doc = _Document(count: 20, size: const Size(600, 800));
    final session = ExternalPageSession(_FixedReader(doc), request(101));
    final window = ExternalRasterWindow(session);
    final gate = Completer<ui.Image>();
    doc.pending = gate;
    window.show([4]);
    await tester.pump();
    window.hide();
    window.show([4]);
    doc.pending = null;
    gate.completeError(StateError('old viewport'));
    await tester.pump();
    expect(doc.renders, [4, 4]);
    expect(window.failed(4), isFalse);
    expect(window.imageFor(4), isNotNull);
    window.dispose();
    await session.close();
  });

  testWidgets('failed prefetch cannot poison a promoted page', (tester) async {
    final doc = _Document(count: 20, size: const Size(600, 800));
    final session = ExternalPageSession(_FixedReader(doc), request(101));
    final window = ExternalRasterWindow(session);
    window.show([1], prefetch: {2: 512});
    await tester.pump();
    final gate = Completer<ui.Image>();
    doc.pending = gate;
    await tester.pump(ExternalRasterWindow.prefetchDelay);
    expect(doc.renders, [1, 2]);
    window.show([2], maxEdges: {2: 512});
    doc.pending = null;
    gate.completeError(StateError('prefetch failed'));
    await tester.pump();
    expect(doc.renders, [1, 2, 2]);
    expect(window.imageFor(2), isNotNull);
    expect(window.failed(2), isFalse);
    window.dispose();
    await session.close();
  });

  testWidgets('session release drains measurement without starting a decode', (tester) async {
    final doc = _LazyDocument(count: 20, size: const Size(600, 800));
    final session = ExternalPageSession(_FixedReader(doc), request(101));
    final window = ExternalRasterWindow(session);
    final gate = Completer<ui.Size>();
    doc.pendingMeasure = gate;
    window.show([1, 2]);
    window.showThumbnails([3]);
    await tester.pump();
    expect(doc.measured, [1]);
    final closing = session.close();
    expect(doc.closes, 0);
    gate.complete(doc.size);
    await tester.pump();
    await closing;
    expect(doc.renders, isEmpty);
    expect(doc.closes, 1);
    expect(window.failed(1), isFalse);
    expect(window.retainedCount, 0);
    window.dispose();
  });

  testWidgets('closing a session during prefetch never publishes a late raster', (tester) async {
    final reader = _Reader(count: 20);
    final session = ExternalPageSession(reader, request(101));
    await session.pageCount();
    final doc = reader.documents.single;
    final window = ExternalRasterWindow(session);
    window.show([1], prefetch: {2: 512, 3: 512});
    await tester.pump();
    doc.pending = Completer<ui.Image>();
    await tester.pump(ExternalRasterWindow.prefetchDelay);
    expect(doc.renders, [1, 2]);
    final closing = session.close();
    final pending = doc.pending!;
    doc.pending = null;
    pending.complete(sampleImage());
    await tester.pump();
    await closing;
    expect(window.imageFor(2), isNull);
    expect(doc.renders, [1, 2]);
    expect(doc.closes, 1);
    window.show([]);
    expect(window.retainedCount, 0);
    window.dispose();
  });

  testWidgets('queued windows follow the latest jump and discard hidden work', (tester) async {
    final docs = List.generate(4, (_) => _Document(count: 20, size: const Size(600, 800)));
    final sessions = [
      for (final doc in docs) ExternalPageSession(_FixedReader(doc), request(101)),
    ];
    final windows = [for (final session in sessions) ExternalRasterWindow(session)];
    final gate = Completer<ui.Image>();
    docs[0].pending = gate;
    docs[1].pending = Completer<ui.Image>();
    final second = docs[1].pending!;
    for (final window in windows) {
      window.show([1]);
    }
    await tester.pump();
    expect(docs[0].renders, [1]);
    expect(docs[1].renders, [1]);
    expect(docs[2].renders, isEmpty);
    expect(docs[3].renders, isEmpty);
    windows[2].hide();
    windows[3].show([17]);
    gate.complete(sampleImage());
    await tester.pump();
    expect(docs[2].renders, isEmpty);
    expect(docs[3].renders, [17]);
    second.complete(sampleImage());
    await tester.pump();
    for (final window in windows) {
      window.dispose();
    }
    for (final session in sessions) {
      await session.close();
    }
  });

  testWidgets('a missing page outranks a queued upgrade across readers', (tester) async {
    final docs = List.generate(4, (_) => _Document(count: 20, size: const Size(600, 800)));
    final sessions = [
      for (final doc in docs) ExternalPageSession(_FixedReader(doc), request(101)),
    ];
    final windows = [for (final session in sessions) ExternalRasterWindow(session)];
    windows[2].show([3], maxEdges: {3: 512});
    await tester.pump();
    final initial = windows[2].imageFor(3);
    expect(initial, isNotNull);
    for (final i in [0, 1, 3]) {
      docs[i].pending = Completer<ui.Image>();
    }
    windows[0].show([1]);
    windows[1].show([2]);
    await tester.pump();
    windows[2].show([3], maxEdges: {3: 2048});
    windows[3].show([4]);
    await tester.pump();
    expect(docs[3].renders, isEmpty);
    docs[0].pending!.complete(sampleImage());
    await tester.pump();
    expect(docs[3].renders, [4]);
    expect(docs[2].edges, [512]);
    expect(windows[2].imageFor(3), same(initial));
    docs[3].pending!.complete(sampleImage());
    docs[1].pending!.complete(sampleImage());
    await tester.pump();
    expect(docs[2].edges, [512, 2048]);
    for (final window in windows) {
      window.dispose();
    }
    for (final session in sessions) {
      await session.close();
    }
  });

  testWidgets('background work leaves a slot for another reader', (tester) async {
    final docs = List.generate(3, (_) => _Document(count: 20, size: const Size(600, 800)));
    final sessions = [
      for (final doc in docs) ExternalPageSession(_FixedReader(doc), request(101)),
    ];
    final windows = [for (final session in sessions) ExternalRasterWindow(session)];
    windows[0].show([1]);
    windows[1].show([2]);
    await tester.pump();
    final gate = Completer<ui.Image>();
    docs[0].pending = gate;
    windows[0].showThumbnails([6]);
    windows[1].showThumbnails([7]);
    windows[2].show([8]);
    await tester.pump();
    expect(docs[0].renders, [1, 6]);
    expect(docs[1].renders, [2]);
    expect(docs[2].renders, [8]);
    windows[1].dispose();
    gate.complete(sampleImage());
    await tester.pump();
    expect(docs[1].renders, [2]);
    windows[0].dispose();
    windows[2].dispose();
    for (final session in sessions) {
      await session.close();
    }
  });

  testWidgets('tight budgets preserve focus and upgrade on focus change', (tester) async {
    final budget = ExternalRasterBudget(readingLimit: 0, thumbnailLimit: 0);
    final doc = _Document(count: 10, size: const Size(600, 800));
    final session = ExternalPageSession(_FixedReader(doc), request(101));
    final window = ExternalRasterWindow(session, budget: budget);
    window.show([1, 2], focusPage: 2);
    window.showThumbnails([3]);
    await tester.pump();
    expect(doc.renders, [2, 1, 3]);
    expect(doc.edges, [2048, 1024, 96]);
    const bytes = 6 * 8 * 4;
    expect(budget.readingBytes, 2 * bytes);
    expect(budget.thumbnailBytes, bytes);
    final focused = window.imageFor(2);
    window.show([1, 2], focusPage: 1);
    await tester.pump();
    expect(doc.renders, [2, 1, 3, 1]);
    expect(doc.edges.last, 2048);
    expect(window.imageFor(2), same(focused));
    expect(budget.readingBytes, 2 * bytes);
    window.showThumbnails(const []);
    expect(budget.thumbnailBytes, 0);
    window.hide();
    expect(budget.readingBytes, 0);
    window.dispose();
    await session.close();
  });

  testWidgets('overflow drops only speculative images in the new window', (tester) async {
    const bytes = 6 * 8 * 4;
    final budget = ExternalRasterBudget(prefetchLimit: bytes);
    final first = ExternalPageSession(_Reader(count: 20), request(101));
    final second = ExternalPageSession(_Reader(count: 20), request(102));
    final a = ExternalRasterWindow(first, budget: budget);
    final b = ExternalRasterWindow(second, budget: budget);
    a.show([1], prefetch: {2: 512});
    await tester.pump();
    await tester.pump(ExternalRasterWindow.prefetchDelay);
    expect(budget.prefetchBytes, bytes);
    b.show([3], prefetch: {4: 512});
    await tester.pump();
    await tester.pump(ExternalRasterWindow.prefetchDelay);
    expect(a.imageFor(2), isNotNull);
    expect(b.imageFor(3), isNotNull);
    expect(b.imageFor(4), isNull);
    expect(budget.readingBytes, 2 * bytes);
    expect(budget.prefetchBytes, bytes);
    a.show([2], maxEdges: {2: 512});
    expect(budget.prefetchBytes, 0);
    expect(budget.readingBytes, 2 * bytes);
    b.dispose();
    expect(budget.readingBytes, bytes);
    a.dispose();
    expect(budget.readingBytes, 0);
    await first.close();
    await second.close();
  });

  testWidgets('shared speculative bytes track promotion, hide and disposal', (tester) async {
    final first = ExternalPageSession(_Reader(count: 20), request(101));
    final second = ExternalPageSession(_Reader(count: 20), request(102));
    final a = ExternalRasterWindow(first);
    final b = ExternalRasterWindow(second);
    final baseline = ExternalRasterWindow.sharedPrefetchBytes;
    const bytes = 6 * 8 * 4;
    a.show([1], prefetch: {2: 512});
    b.show([3], prefetch: {4: 512});
    await tester.pump();
    await tester.pump(ExternalRasterWindow.prefetchDelay);
    expect(ExternalRasterWindow.sharedPrefetchBytes, baseline + 2 * bytes);
    a.show([2], maxEdges: {2: 512});
    expect(ExternalRasterWindow.sharedPrefetchBytes, baseline + bytes);
    b.hide();
    expect(ExternalRasterWindow.sharedPrefetchBytes, baseline);
    a.dispose();
    b.dispose();
    expect(ExternalRasterWindow.sharedPrefetchBytes, baseline);
    await first.close();
    await second.close();
  });

  testWidgets('sidebar waits for focus and only the focused frame counts', (tester) async {
    final reader = _Reader(count: 20);
    final session = ExternalPageSession(reader, request(101));
    await session.pageCount();
    final doc = reader.documents.single;
    var frames = 0;
    final window = ExternalRasterWindow(session, onFirstFrame: () => frames++);
    window.showThumbnails([1, 2]);
    await tester.pump();
    expect(doc.renders, isEmpty);
    window.show([9, 10], focusPage: 10);
    await tester.pump();
    expect(doc.renders, [10, 9, 1, 2]);
    window.confirmFrame(9, window.imageFor(9)!);
    expect(frames, 0);
    await tester.pumpWidget(ExternalRasterPage(window: window, page: 10));
    expect(frames, 1);
    await tester.pumpWidget(ExternalRasterPage(window: window, page: 10));
    expect(frames, 1);
    await tester.pumpWidget(const SizedBox.shrink());
    window.dispose();
    await session.close();
  });

  testWidgets('thumbnails share the render pump and yield to the reader', (tester) async {
    final reader = _Reader(count: 20);
    final session = ExternalPageSession(reader, request(101));
    await session.pageCount();
    final doc = reader.documents.single;
    final window = ExternalRasterWindow(session);
    window.show([9]);
    await tester.pump();
    doc.pending = Completer<ui.Image>();
    window.showThumbnails([1, 2, 3]);
    await tester.pump();
    expect(doc.renders, [9, 1]);
    expect(doc.edges.last, ExternalRasterWindow.thumbnailEdge);
    window.show([10], maxEdges: {10: 512});
    window.showThumbnails([2, 3]);
    final pending = doc.pending!;
    doc.pending = null;
    pending.complete(sampleImage());
    await tester.pump();
    await tester.pump();
    expect(doc.renders, [9, 1, 10, 2, 3]);
    expect(window.thumbnailFor(1), isNull);
    expect(window.imageFor(10), isNotNull);
    expect(window.retainedThumbnailCount, 2);
    expect(() => window.showThumbnails(List.generate(7, (i) => i + 1)), throwsArgumentError);
    window.showThumbnails(const []);
    expect(window.retainedThumbnailCount, 0);
    expect(window.imageFor(10), isNotNull);
    window.dispose();
    await session.close();
    expect(doc.closes, 1);
  });

  testWidgets('raster window discards stale renders and limits retained pages', (tester) async {
    final reader = _Reader();
    final session = ExternalPageSession(reader, request(101));
    await session.pageCount();
    final document = reader.documents.single;
    final window = ExternalRasterWindow(session);
    document.pending = Completer<ui.Image>();
    window.show([1]);
    await tester.pump();
    expect(document.renders, [1]);
    window.show([2, 3]);
    final pending = document.pending!;
    document.pending = null;
    pending.complete(sampleImage());
    await tester.pump();
    await tester.pump();
    expect(window.imageFor(1), isNull);
    expect(window.imageFor(2), isNotNull);
    expect(window.imageFor(3), isNotNull);
    expect(window.retainedCount, 2);
    expect(() => window.show([1, 2, 3, 4]), throwsArgumentError);
    window.dispose();
    await session.close();
    expect(document.closes, 1);
  });

  testWidgets('large book jumps and scrolls without rasterizing the full book', (tester) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(1200, 800);
    addTearDown(tester.view.reset);
    final reader = _Reader(count: 1000);
    final registry = ExternalPageReaderRegistry()
      ..register(readerId: 'test.reader', provider: 'otzar', reader: reader);
    final tab = ExternalReaderTab(
      readerId: 'test.reader',
      request: request(101),
      pageNumber: 731,
    );
    await tester.pumpWidget(MaterialApp(
      home: Directionality(
        textDirection: TextDirection.rtl,
        child: ExternalReaderScreen(tab: tab, registry: registry),
      ),
    ));
    await tester.pumpAndSettle();
    final doc = reader.documents.single;
    expect(tab.pageNumber, 731);
    expect(doc.metrics.length, 1000);
    expect(doc.renders, contains(731));
    expect(doc.renders.length, lessThanOrEqualTo(
      ExternalRasterWindow.maxPages + ExternalRasterWindow.maxPrefetchPages));

    await tester.drag(
      find.byKey(const ValueKey('external-reader-vertical-scroll')),
      const Offset(0, -900),
    );
    await tester.pumpAndSettle();
    expect(tab.pageNumber, greaterThan(731));
    expect(doc.renders.length, lessThan(20));
    final currentPage = tab.pageNumber;
    final menu = find.byType(AppPopupMenuButton<ExternalReaderLayoutMode>);
    tester.widget<AppPopupMenuButton<ExternalReaderLayoutMode>>(menu)
        .onSelected!(ExternalReaderLayoutMode.book);
    await tester.pumpAndSettle();
    expect(tab.pageNumber, currentPage);
    expect(find.byType(ExternalContinuousView), findsNothing);
    expect(find.byType(RawImage), findsNWidgets(2));

    tester.widget<AppPopupMenuButton<ExternalReaderLayoutMode>>(menu)
        .onSelected!(ExternalReaderLayoutMode.continuous);
    await tester.pumpAndSettle();
    expect(tab.pageNumber, currentPage);
    expect(find.byType(ExternalContinuousView), findsOneWidget);
    expect(reader.documents.length, 1);
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump();
    expect(doc.closes, 1);
    expect(tester.takeException(), isNull);
  });

  testWidgets('inactive tabs open lazily and release viewport images', (tester) async {
    final reader = _Reader();
    final registry = ExternalPageReaderRegistry()
      ..register(readerId: 'test.reader', provider: 'otzar', reader: reader);
    final tab = ExternalReaderTab(readerId: 'test.reader', request: request(101));
    final active = ValueNotifier(false);
    addTearDown(active.dispose);
    await tester.pumpWidget(MaterialApp(
      home: ValueListenableBuilder<bool>(
        valueListenable: active,
        builder: (context, visible, child) => TickerMode(
          enabled: visible,
          child: child!,
        ),
        child: ExternalReaderScreen(tab: tab, registry: registry),
      ),
    ));
    await tester.pump();
    expect(reader.requests, isEmpty);
    active.value = true;
    await tester.pumpAndSettle();
    expect(reader.requests.length, 1);
    expect(find.byType(RawImage), findsOneWidget);
    active.value = false;
    await tester.pumpAndSettle();
    expect(find.byType(RawImage), findsNothing);
    expect(tab.pageNumber, 1);
    expect(reader.documents.single.closes, 0);
    active.value = true;
    await tester.pumpAndSettle();
    expect(find.byType(RawImage), findsOneWidget);
    expect(reader.requests.length, 1);
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump();
    expect(reader.documents.single.closes, 1);
  });

  for (final (error, message) in <(Object, String)>[
    (
      ExternalReaderOpenFailure(ExternalReaderOpenFailureReason.accessDenied),
      'אין הרשאה לקרוא את הספר במיקום שנבחר.',
    ),
    (
      ExternalReaderOpenFailure(ExternalReaderOpenFailureReason.bookUnavailable),
      'הספר לא נמצא או אינו נגיש בכונן שנבחר.',
    ),
    (
      StateError('private-source-path'),
      'לא ניתן לפתוח את הספר',
    ),
  ]) {
    testWidgets('open failure shows safe message: $message', (tester) async {
      final reader = _PendingReader();
      final registry = ExternalPageReaderRegistry()
        ..register(readerId: 'local', provider: 'otzar', reader: reader);
      addTearDown(registry.dispose);
      final tab = ExternalReaderTab(
        readerId: 'local', request: request(101), pageNumber: 3,
      );
      await tester.pumpWidget(MaterialApp(
        home: ExternalReaderScreen(tab: tab, registry: registry),
      ));
      reader.opened.completeError(error);
      await tester.pumpAndSettle();
      expect(find.text(message), findsOneWidget);
      expect(find.textContaining('private-source-path'), findsNothing);
      expect(find.byType(RawImage), findsNothing);
      expect(tab.pageNumber, 3);
      expect(tab.wasRead, isFalse);
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
    });
  }

  testWidgets('storage recovery preserves tab and requires explicit retry', (tester) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(1200, 800);
    addTearDown(tester.view.reset);
    final reader = _RecoveryReader();
    final unrelated = _RecoveryReader();
    final registry = ExternalPageReaderRegistry()
      ..register(readerId: 'local', provider: 'otzar', reader: reader)
      ..register(readerId: 'local', provider: 'hebrewbooks', reader: unrelated);
    addTearDown(registry.dispose);
    final tab = ExternalReaderTab(
      readerId: 'local', request: request(101), pageNumber: 3,
    );
    await tester.pumpWidget(MaterialApp(
      home: ExternalReaderScreen(tab: tab, registry: registry),
    ));
    await tester.pumpAndSettle();
    expect(find.text('הכונן שוחרר. יש לחבר אותו מחדש בהגדרות.'), findsOneWidget);
    await tester.tap(find.text('הגדרות כונן'));
    await tester.pumpAndSettle();
    expect(find.text('אחסון ספרים מקומי (otzar)'), findsOneWidget);
    expect(find.text('אחסון ספרים מקומי (hebrewbooks)'), findsNothing);
    await tester.tap(find.text('חבר כונן שמור'));
    await tester.pumpAndSettle();
    expect(reader.resumes, 1);
    expect(unrelated.resumes, 0);
    expect(reader.requests, isEmpty);
    tester.state<NavigatorState>(find.byType(Navigator)).pop();
    await tester.pumpAndSettle();
    expect(reader.requests, isEmpty);
    await tester.tap(find.text('נסה לפתוח שוב'));
    await tester.pumpAndSettle();
    expect(reader.requests, hasLength(1));
    expect(tab.pageNumber, 3);
    expect(find.byType(RawImage), findsOneWidget);
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pumpAndSettle();
    expect(reader.documents.single.closes, 1);
    expect(tester.takeException(), isNull);
  });

  testWidgets('restored tab waits for registration and explicit retry', (tester) async {
    final tab = ExternalReaderTab(readerId: 'missing', request: request(101));
    final registry = ExternalPageReaderRegistry();
    addTearDown(registry.dispose);
    await tester.pumpWidget(MaterialApp(
      home: Scaffold(body: ExternalReaderScreen(tab: tab, registry: registry)),
    ));
    await tester.pumpAndSettle();
    expect(find.text('קורא הספר אינו זמין'), findsOneWidget);
    expect(find.byType(RawImage), findsNothing);
    final retry = find.widgetWithText(TextButton, 'נסה לפתוח שוב');
    expect(tester.widget<TextButton>(retry).onPressed, isNull);
    final reader = _Reader();
    registry.register(readerId: 'missing', provider: 'otzar', reader: reader);
    await tester.pumpAndSettle();
    expect(reader.requests, isEmpty);
    expect(tester.widget<TextButton>(retry).onPressed, isNotNull);
    await tester.tap(retry);
    await tester.pumpAndSettle();
    expect(reader.requests, hasLength(1));
    expect(find.byType(RawImage), findsOneWidget);
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pumpAndSettle();
    expect(reader.documents.single.closes, 1);
  });
}
