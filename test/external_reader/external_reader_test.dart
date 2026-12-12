import 'dart:async';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:otzaria/external_reader/external_page_reader.dart';
import 'package:otzaria/external_reader/external_reader_screen.dart';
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
    return picture.toImageSync(8, 8);
  } finally {
    picture.dispose();
  }
}

class _Document implements ExternalPageDocument {
  final renders = <int>[];
  int closes = 0;
  Completer<ui.Image>? pending;

  @override
  int get pageCount => 3;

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
  final requests = <ExternalReaderRequest>[];
  final documents = <_Document>[];

  @override
  Future<ExternalPageDocument> open(ExternalReaderRequest request) async {
    requests.add(request);
    final document = _Document();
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
