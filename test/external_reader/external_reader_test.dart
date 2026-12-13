import 'dart:async';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:otzaria/external_reader/external_page_reader.dart';
import 'package:otzaria/external_reader/external_reader_screen.dart';
import 'package:otzaria/external_reader/external_reader_layout.dart';
import 'package:otzaria/external_reader/external_raster_window.dart';
import 'package:otzaria/external_reader/external_continuous_view.dart';
import 'package:otzaria/widgets/misc/app_menu_exports.dart';
import 'package:otzaria/models/books.dart';
import 'package:otzaria/navigation/view/tab_visuals.dart';
import 'package:otzaria/tabs/models/external_reader_tab.dart';
import 'package:otzaria/tabs/models/tab.dart';
import 'package:otzaria/widgets/navigation/app_top_bar.dart';
import 'package:otzaria/widgets/navigation/reader_nav_center.dart';
import 'package:otzaria/widgets/navigation/reader_page_number_field.dart';
import 'package:otzaria/widgets/navigation/responsive_action_bar.dart';
import 'package:otzaria/pdf_book/view/pdf_zoom_bar.dart';
import 'package:otzaria_icons/otzaria_icons.dart';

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
  final metrics = <int>[];
  int closes = 0;
  Completer<ui.Image>? pending;

  @override
  int get pageCount => count;

  @override
  ui.Size pageSize(int pageNumber) {
    metrics.add(pageNumber);
    return size;
  }

  @override
  Future<ui.Image> renderPage(int pageNumber, {required int maxEdge}) async {
    renders.add(pageNumber);
    final work = pending;
    return work == null ? sampleImage() : await work.future;
  }

  @override
  Future<void> close() async {
    closes++;
  }
}

class _Reader implements ExternalPageReader {
  _Reader({this.count = 3, this.size = const ui.Size(600, 800)});

  final int count;
  final ui.Size size;
  final requests = <ExternalReaderRequest>[];
  final documents = <_Document>[];

  @override
  Future<ExternalPageDocument> open(ExternalReaderRequest request) async {
    requests.add(request);
    final document = _Document(count: count, size: size);
    documents.add(document);
    return document;
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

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
    restored.layoutMode = ExternalReaderLayoutMode.bookNoCover;
    expect(restored.clone().layoutMode, ExternalReaderLayoutMode.bookNoCover);
    expect(restored.isPinned, isTrue);
    expect(clone.pageNumber, 2);
    expect(tabTypeIconData(restored), OtzariaIcons.document_pdf_24_regular);
    expect(tabContentIconData(restored), isNull);
    expect(restored.toJson(), isNot(contains('path')));
    expect(restored.request.toJson(), isNot(contains('path')));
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

  testWidgets('native screen renders one page and navigates without PDF', (tester) async {
    final reader = _Reader();
    final registry = ExternalPageReaderRegistry()
      ..register(readerId: 'test.reader', provider: 'otzar', reader: reader);
    final tab = ExternalReaderTab(readerId: 'test.reader', request: request(101));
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
    expect(reader.documents.single.renders, [1]);
    await tester.tap(find.byTooltip('הבא'));
    await tester.pumpAndSettle();
    expect(find.text('2/3'), findsOneWidget);
    expect(tab.pageNumber, 2);
    expect(reader.documents.single.renders, [1, 2]);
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
    expect(reader.documents.single.renders, [1, 2, 3]);
    await tester.pump(const Duration(seconds: 3));
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(360, 640);
    addTearDown(tester.view.reset);
    await tester.pumpAndSettle();
    expect(find.byType(AppTopBar), findsOneWidget);
    expect(find.byType(RawImage), findsOneWidget);
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump();
    expect(reader.documents.single.closes, 1);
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
    expect(doc.renders.length, lessThanOrEqualTo(3));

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

  testWidgets('restored tab without a registered reader fails closed', (tester) async {
    final tab = ExternalReaderTab(readerId: 'missing', request: request(101));
    await tester.pumpWidget(MaterialApp(
      home: Scaffold(body: ExternalReaderScreen(
        tab: tab,
        registry: ExternalPageReaderRegistry(),
      )),
    ));
    await tester.pumpAndSettle();
    expect(find.text('קורא הספר אינו זמין'), findsOneWidget);
    expect(find.byType(RawImage), findsNothing);
  });
}
