import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:bloc_test/bloc_test.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/material.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:otzaria/core/windowing/app_window_keys.dart';
import 'package:otzaria/bookmarks/models/bookmark.dart';
import 'package:otzaria/bookmarks/utils/bookmark_from_tab.dart';
import 'package:otzaria/history/view/external_history_actions_button.dart';
import 'package:otzaria/history/bloc/history_bloc.dart';
import 'package:otzaria/history/bloc/history_event.dart';
import 'package:otzaria/history/bloc/history_state.dart';
import 'package:otzaria/navigation/bloc/navigation_bloc.dart';
import 'package:otzaria/navigation/bloc/navigation_event.dart';
import 'package:otzaria/navigation/bloc/navigation_state.dart';
import 'package:otzaria/tabs/bloc/tabs_bloc.dart';
import 'package:otzaria/tabs/bloc/tabs_event.dart';
import 'package:otzaria/tabs/bloc/tabs_state.dart';
import 'package:otzaria/library/view/otzar_book_dialog.dart';
import 'package:otzaria/external_reader/external_page_reader.dart';
import 'package:otzaria/tabs/models/external_reader_tab.dart';
import 'package:otzaria/models/books.dart';
import 'package:otzaria/plugins/services/context_menu_registry.dart';
import 'package:otzaria/plugins/services/plugin_page_launcher.dart';
import 'package:otzaria/settings/engine/app_settings_store.dart';
import 'package:otzaria/settings/engine/settings_bloc.dart';
import 'package:otzaria/settings/engine/settings_event.dart';
import 'package:otzaria/settings/engine/settings_state.dart';
import 'package:otzaria/theme/app_seed_colors.dart';
import 'package:otzaria/theme/app_theme_data.dart';
import 'package:path/path.dart' as p;

import '../../support/golden_fonts.dart';

import '../../test_helpers/memory_cache_provider.dart';

class _MockSettingsBloc extends MockBloc<SettingsEvent, SettingsState>
    implements SettingsBloc {}

class _MockHistoryBloc extends MockBloc<HistoryEvent, HistoryState>
    implements HistoryBloc {}

class _RecordingTabsBloc extends MockBloc<TabsEvent, TabsState>
    implements TabsBloc {
  final events = <TabsEvent>[];

  @override
  void add(TabsEvent event) => events.add(event);
}

class _RecordingNavigationBloc extends MockBloc<NavigationEvent, NavigationState>
    implements NavigationBloc {
  final events = <NavigationEvent>[];

  @override
  void add(NavigationEvent event) => events.add(event);
}

class _LocalReader implements ExternalLocalPageReader {
  _LocalReader(this.probe);

  final Future<bool> Function(ExternalReaderRequest) probe;

  @override
  Future<bool> isLocallyAvailable(ExternalReaderRequest request) => probe(request);

  @override
  Future<ExternalPageDocument> open(ExternalReaderRequest request) =>
      throw StateError('Dialog must not open the document');
}

Bookmark _historyBook(ExternalLibraryBook book, {String readerId = 'local'}) {
  final tab = ExternalReaderTab(
    readerId: readerId,
    request: ExternalReaderRequest.fromBook(book),
    pageNumber: 23,
    zoom: 2.25,
    scrollAnchor: (page: 23, fraction: .4),
    continuousHorizontalFraction: .25,
  )..historySlot = 'saved-slot';
  final bookmark = externalBookmarkFromTab(tab);
  tab.dispose();
  return bookmark;
}

Future<void> _mountHistoryDialog(
  WidgetTester tester, {
  required Bookmark bookmark,
  required ExternalHistoryBookLookup lookup,
}) async {
  final settings = _MockSettingsBloc();
  whenListen(
    settings,
    const Stream<SettingsState>.empty(),
    initialState: SettingsState.initial(),
  );
  addTearDown(() async {
    await tester.pumpWidget(const SizedBox.shrink());
    await settings.close();
  });
  await tester.pumpWidget(
    BlocProvider<SettingsBloc>.value(
      value: settings,
      child: MaterialApp(
        home: Scaffold(
          body: Center(
            child: InkWell(
              onTap: () => fail('Book actions must not open the history row'),
              child: ExternalHistoryActionsButton(
                bookmark: bookmark,
                lookupForTesting: lookup,
              ),
            ),
          ),
        ),
      ),
    ),
  );
  await tester.tap(find.byTooltip('פעולות ספר'));
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 300));
}

void main() {
  const pluginId = 'test.external-reader';
  final registry = ContextMenuRegistry.instance;

  setUpAll(() async {
    await Settings.init(cacheProvider: MemoryCacheProvider());
    await loadGoldenFonts();
  });

  tearDown(() => registry.removeAll(pluginId));

  testWidgets('Otzar dialog retains original actions and captures the actual button', (
    tester,
  ) async {
    final output = Platform.environment['OTZARIA_EXTERNAL_PREVIEW_DIR'];
    final previousPlatform = debugDefaultTargetPlatformOverride;
    debugDefaultTargetPlatformOverride = goldenPlatform;
    addTearDown(() {
      debugDefaultTargetPlatformOverride = previousPlatform;
      tester.view.reset();
    });
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(1100, 760);
    final settings = _MockSettingsBloc();
    whenListen(
      settings,
      const Stream<SettingsState>.empty(),
      initialState: SettingsState.initial(),
    );
    addTearDown(() async {
      await tester.pumpWidget(const SizedBox.shrink());
      await settings.close();
    });
    final captureKey = GlobalKey();
    final seed = AppSeedColors.defaultLight;
    final theme = AppThemeData.light(
      AppThemeData.createColorScheme(seed, Brightness.light),
      compactMenuMode: false,
      variant: AppThemeVariant.ofSeed(seed),
    );
    final book = ExternalLibraryBook(
      id: 123,
      title: 'ספר לדוגמה – חלק א',
      link: 'https://tablet.otzar.org/book/book.php?book=123',
      externalLibraryId: 'oh:123',
      topics: 'ספר לדוגמה',
    );
    // Capture the actual demo declaration instead of a duplicate button spec.
    final manifest = jsonDecode(
      File('test/fixtures/external_book_demo/manifest.json').readAsStringSync(),
    ) as Map<String, dynamic>;
    final contributes = manifest['contributes'] as Map<String, dynamic>;
    final startup = contributes['startup'] as Map<String, dynamic>;
    final items = startup['contextMenuItems'] as List<dynamic>;
    registry.registerPayload(
      pluginId,
      Map<String, dynamic>.from(items.single as Map),
    );
    await tester.pumpWidget(
      RepaintBoundary(
        key: captureKey,
        child: BlocProvider<SettingsBloc>.value(
          value: settings,
          child: MaterialApp(
            theme: theme.copyWith(
              platform: goldenPlatform,
              textTheme: theme.textTheme.apply(fontFamily: goldenUiFontFamily),
            ),
            builder: (context, child) =>
                Directionality(textDirection: TextDirection.rtl, child: child!),
            home: Builder(
              builder: (context) => Scaffold(
                body: Center(
                  child: TextButton(
                    onPressed: () => showDialog<void>(
                      context: context,
                      builder: (_) => OtzarBookDialog(
                        book: book,
                        localAvailabilityForTesting: Future.value((true, true)),
                      ),
                    ),
                    child: const Text('Open dialog'),
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('Open dialog'));
    await tester.pumpAndSettle();
    expect(find.text('פתח באתר'), findsOneWidget);
    expect(find.text('פתח מקומית'), findsOneWidget);
    expect(find.text('פתח באוצריא'), findsOneWidget);
    final actionCenters = [
      for (final label in ['סגור', 'פתח באתר', 'פתח באוצריא', 'פתח מקומית'])
        tester.getCenter(find.text(label)),
    ];
    for (final center in actionCenters.skip(1)) {
      expect(center.dy, closeTo(actionCenters.first.dy, 1));
    }
    expect(
      tester.getCenter(find.text('פתח באתר')).dx,
      greaterThan(tester.getCenter(find.text('פתח באוצריא')).dx),
    );
    expect(
      tester.getCenter(find.text('פתח באוצריא')).dx,
      greaterThan(tester.getCenter(find.text('פתח מקומית')).dx),
    );
    expect(tester.takeException(), isNull);

    if (output != null) {
      final boundary =
          captureKey.currentContext!.findRenderObject()! as RenderRepaintBoundary;
      await tester.runAsync(() async {
        final image = await boundary.toImage();
        try {
          final data = (await image.toByteData(format: ui.ImageByteFormat.png))!;
          final bytes = data.buffer.asUint8List(
            data.offsetInBytes,
            data.lengthInBytes,
          );
          await Directory(output).create(recursive: true);
          await File(p.join(output, 'external-book-dialog.png')).writeAsBytes(bytes);
          await File(p.join(output, 'external-book-dialog.html')).writeAsString(
            '<!doctype html><html lang="he" dir="rtl"><meta charset="utf-8">'
            '<title>Otzaria Flutter render</title><body style="margin:0">'
            '<img alt="Actual Flutter dialog render, golden test font" '
            'width="1100" height="760" style="max-width:100%;height:auto" '
            'src="data:image/png;base64,${base64Encode(bytes)}">'
            '</body></html>',
          );
        } finally {
          image.dispose();
        }
      });
    }

    // A narrow window must retain every action, even when wrapping is needed.
    tester.view.physicalSize = const Size(480, 760);
    await tester.pumpAndSettle();
    for (final label in ['סגור', 'פתח באתר', 'פתח באוצריא', 'פתח מקומית']) {
      expect(find.text(label).hitTestable(), findsOneWidget);
    }
    expect(tester.takeException(), isNull);
  });

  testWidgets('native opening is independent of the legacy executable and rechecks availability', (tester) async {
    final settings = _MockSettingsBloc();
    whenListen(
      settings,
      const Stream<SettingsState>.empty(),
      initialState: SettingsState.initial(),
    );
    final local = ExternalPageReaderRegistry();
    final legacy = Completer<(bool, bool)>();
    final opened = <ExternalReaderTab>[];
    final ids = <String>[];
    var available = true;
    final reader = _LocalReader((request) async {
      ids.add(request.catalogId);
      return available;
    });
    local.register(readerId: 'local', provider: 'otzar', reader: reader);
    addTearDown(() async {
      await tester.pumpWidget(const SizedBox.shrink());
      local.dispose();
      await settings.close();
    });
    final book = ExternalLibraryBook(
      id: 123,
      title: 'Example',
      link: 'https://tablet.otzar.org/book/book.php?book=123',
      externalLibraryId: 'oh:123',
    );
    await tester.pumpWidget(
      BlocProvider<SettingsBloc>.value(
        value: settings,
        child: MaterialApp(
          home: Builder(
            builder: (context) => Scaffold(
              body: TextButton(
                onPressed: () => showDialog<void>(
                  context: context,
                  builder: (_) => OtzarBookDialog(
                    book: book,
                    localAvailabilityForTesting: legacy.future,
                    readerRegistryForTesting: local,
                    openNativeTabForTesting: opened.add,
                  ),
                ),
                child: const Text('Open dialog'),
              ),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('Open dialog'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    final action = find.text('פתח באוצריא מקומית');
    expect(action, findsOneWidget);
    expect(find.text('פתח באתר'), findsOneWidget);
    expect(find.text('פתח מקומית'), findsNothing);
    expect(ids, ['123']);

    available = false;
    await tester.tap(action);
    await tester.pump();
    expect(action, findsNothing);
    expect(opened, isEmpty);

    available = true;
    local.localAvailabilityChanged(
      readerId: 'local', provider: 'otzar', reader: reader,
    );
    await tester.pump();
    await tester.pump();
    expect(action, findsOneWidget);
    local.unregister(readerId: 'local', provider: 'otzar', reader: reader);
    await tester.pump();
    expect(action, findsNothing);
    local.register(readerId: 'local', provider: 'otzar', reader: reader);
    legacy.complete((false, false));
    await tester.pumpAndSettle();
    expect(action, findsOneWidget);
    await tester.tap(action);
    await tester.pumpAndSettle();
    expect(opened.single.readerId, 'local');
    expect(opened.single.request.catalogId, '123');
    expect(opened.single.request.bookUid, 'ext:oh:123');
    expect(opened.single.pageNumber, 1);
    expect(find.byType(OtzarBookDialog), findsNothing);
  });

  for (final sameReader in [true, false]) {
    testWidgets(
      'history native action restores only matching reader (same=$sameReader)',
      (tester) async {
        final settings = _MockSettingsBloc();
        whenListen(
          settings,
          const Stream<SettingsState>.empty(),
          initialState: SettingsState.initial(),
        );
        final local = ExternalPageReaderRegistry();
        final reader = _LocalReader((_) async => true);
        local.register(readerId: 'local', provider: 'otzar', reader: reader);
        final opened = <ExternalReaderTab>[];
        var callbacks = 0;
        addTearDown(() async {
          await tester.pumpWidget(const SizedBox.shrink());
          for (final tab in opened) {
            tab.dispose();
          }
          local.dispose();
          await settings.close();
        });
        final book = ExternalLibraryBook(
          id: 123,
          title: 'Example',
          link: 'https://tablet.otzar.org/book/book.php?book=123',
          externalLibraryId: 'oh:123',
        );
        final saved = _historyBook(
          book,
          readerId: sameReader ? 'local' : 'other-reader',
        );
        await tester.pumpWidget(
          BlocProvider<SettingsBloc>.value(
            value: settings,
            child: MaterialApp(
              home: Builder(
                builder: (context) => Scaffold(
                  body: TextButton(
                    onPressed: () => showDialog<void>(
                      context: context,
                      builder: (_) => OtzarBookDialog(
                        book: book,
                        historyEntry: saved,
                        onNativeOpened: () => callbacks++,
                        localAvailabilityForTesting: Future.value((false, false)),
                        readerRegistryForTesting: local,
                        openNativeTabForTesting: opened.add,
                      ),
                    ),
                    child: const Text('Open dialog'),
                  ),
                ),
              ),
            ),
          ),
        );
        await tester.tap(find.text('Open dialog'));
        await tester.pumpAndSettle();
        await tester.tap(find.text('פתח באוצריא מקומית'));
        await tester.pumpAndSettle();
        final tab = opened.single;
        expect(tab.pageNumber, sameReader ? 23 : 1);
        expect(tab.zoom, sameReader ? 2.25 : 1);
        expect(tab.continuousHorizontalFraction, sameReader ? .25 : .5);
        expect(tab.historySlot, sameReader ? 'saved-slot' : null);
        expect(tab.readerId, 'local');
        expect(callbacks, 1);
        expect(find.byType(OtzarBookDialog), findsNothing);
        expect(tester.takeException(), isNull);
      },
    );
  }

  testWidgets('history lookup happens once and reuses the canonical book dialog', (
    tester,
  ) async {
    final book = ExternalLibraryBook(
      id: 42,
      title: 'Catalog book',
      link: 'https://hebrewbooks.org/42',
      externalLibraryId: 'hb:42',
    );
    final saved = _historyBook(book);
    final pending = Completer<ExternalLibraryBook?>();
    var lookups = 0;
    await _mountHistoryDialog(
      tester,
      bookmark: saved,
      lookup: (request) {
        lookups++;
        expect(request.provider, 'hebrewbooks');
        expect(request.catalogId, '42');
        expect(request.bookUid, 'ext:hb:42');
        return pending.future;
      },
    );
    expect(find.text('טוען פרטי ספר'), findsOneWidget);
    expect(find.byType(OtzarBookDialog), findsNothing);
    pending.complete(book);
    await tester.pumpAndSettle();
    final dialog = tester.widget<OtzarBookDialog>(find.byType(OtzarBookDialog));
    expect(dialog.book, same(book));
    expect(dialog.historyEntry, same(saved));
    expect(find.text('פתח באתר'), findsOneWidget);
    expect(find.text('הורדת הקובץ'), findsOneWidget);
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(360, 760);
    addTearDown(tester.view.reset);
    await tester.pumpAndSettle();
    expect(find.text('פתח באתר').hitTestable(), findsOneWidget);
    expect(find.text('הורדת הקובץ').hitTestable(), findsOneWidget);
    expect(lookups, 1);
    expect(tester.takeException(), isNull);
  });

  for (final failure in ['missing', 'wrong-provider', 'wrong-id', 'error']) {
    testWidgets(
      'history refuses unresolved catalog actions ($failure)',
      (tester) async {
        final book = ExternalLibraryBook(
          id: 42,
          title: 'Catalog book',
          link: 'https://hebrewbooks.org/42',
          externalLibraryId: 'hb:42',
        );
        await _mountHistoryDialog(
          tester,
          bookmark: _historyBook(book),
          lookup: (_) async => switch (failure) {
            'missing' => null,
            'wrong-provider' => ExternalLibraryBook(
              id: 42,
              title: book.title,
              link: 'https://tablet.otzar.org/book/book.php?book=42',
              externalLibraryId: 'oh:42',
            ),
            'wrong-id' => ExternalLibraryBook(
              id: 43,
              title: book.title,
              link: 'https://hebrewbooks.org/43',
              externalLibraryId: 'hb:43',
            ),
            _ => throw StateError('private diagnostic path'),
          },
        );
        await tester.pumpAndSettle();
        expect(find.byType(OtzarBookDialog), findsNothing);
        expect(find.text('לא ניתן לטעון את פרטי הספר מהקטלוג'), findsOneWidget);
        expect(find.text('פתח באתר'), findsNothing);
        expect(find.textContaining('private diagnostic'), findsNothing);
        expect(tester.takeException(), isNull);
      },
    );
  }

  testWidgets('native history action closes both dialogs and navigates once', (
    tester,
  ) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(1100, 760);
    addTearDown(tester.view.reset);
    final book = ExternalLibraryBook(
      id: 42,
      title: 'Catalog book',
      link: 'https://hebrewbooks.org/42',
      externalLibraryId: 'hb:42',
    );
    final reader = _LocalReader((_) async => true);
    final local = ExternalPageReaderRegistry.instance;
    const readerId = 'test.history.native';
    local.register(readerId: readerId, provider: 'hebrewbooks', reader: reader);
    final saved = _historyBook(book, readerId: readerId);
    final settings = _MockSettingsBloc();
    final history = _MockHistoryBloc();
    final tabs = _RecordingTabsBloc();
    final navigation = _RecordingNavigationBloc();
    whenListen(settings, const Stream<SettingsState>.empty(),
        initialState: SettingsState.initial());
    whenListen(history, const Stream<HistoryState>.empty(),
        initialState: HistoryLoaded([]));
    whenListen(tabs, const Stream<TabsState>.empty(),
        initialState: TabsState.initial());
    whenListen(navigation, const Stream<NavigationState>.empty(),
        initialState: const NavigationState(currentScreen: Screen.reading));
    addTearDown(() async {
      await tester.pumpWidget(const SizedBox.shrink());
      local.unregister(readerId: readerId, provider: 'hebrewbooks', reader: reader);
      for (final event in tabs.events.whereType<OpenOrFocusTab>()) {
        event.tab.dispose();
      }
      await settings.close();
      await history.close();
      await tabs.close();
      await navigation.close();
    });
    await tester.pumpWidget(
      MultiBlocProvider(
        providers: [
          BlocProvider<SettingsBloc>.value(value: settings),
          BlocProvider<HistoryBloc>.value(value: history),
          BlocProvider<TabsBloc>.value(value: tabs),
          BlocProvider<NavigationBloc>.value(value: navigation),
        ],
        child: MaterialApp(
          builder: (context, child) =>
              Directionality(textDirection: TextDirection.rtl, child: child!),
          home: Builder(
            builder: (context) => Scaffold(
              body: TextButton(
                onPressed: () => showDialog<void>(
                  context: context,
                  builder: (_) => AlertDialog(
                    title: const Text('History parent'),
                    content: ExternalHistoryActionsButton(
                      bookmark: saved,
                      lookupForTesting: (_) async => book,
                    ),
                  ),
                ),
                child: const Text('Open history'),
              ),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('Open history'));
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('פעולות ספר'));
    await tester.pumpAndSettle();
    final nativeAction = find.text('פתח באוצריא מקומית');
    expect(nativeAction, findsOneWidget);
    final y = tester.getCenter(nativeAction).dy;
    for (final label in ['סגור', 'פתח באתר', 'הורדת הקובץ']) {
      expect(tester.getCenter(find.text(label)).dy, closeTo(y, 1));
    }
    expect(tabs.events, isEmpty);
    await tester.tap(nativeAction);
    await tester.pumpAndSettle();
    expect(find.text('History parent'), findsNothing);
    expect(find.byType(ExternalHistoryBookDialog), findsNothing);
    final event = tabs.events.single as OpenOrFocusTab;
    expect(event.matchBookOnly, isTrue);
    expect(event.navigateToPositionIfReused, isTrue);
    expect((event.tab as ExternalReaderTab).pageNumber, 23);
    expect(navigation.events.single, isA<NavigateToScreen>());
    expect(tester.takeException(), isNull);
  });

  testWidgets('closing history actions during lookup ignores late results', (
    tester,
  ) async {
    final book = ExternalLibraryBook(
      id: 42,
      title: 'Catalog book',
      link: 'https://hebrewbooks.org/42',
      externalLibraryId: 'hb:42',
    );
    final pending = Completer<ExternalLibraryBook?>();
    await _mountHistoryDialog(
      tester,
      bookmark: _historyBook(book),
      lookup: (_) => pending.future,
    );
    await tester.tap(find.text('סגור'));
    await tester.pumpAndSettle();
    pending.complete(book);
    await tester.pumpAndSettle();
    expect(find.byType(OtzarBookDialog), findsNothing);
    expect(find.byType(ExternalHistoryBookDialog), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('external action is opt-in and opens the owning plugin', (
    tester,
  ) async {
    final settings = _MockSettingsBloc();
    whenListen(
      settings,
      const Stream<SettingsState>.empty(),
      initialState: SettingsState.initial(),
    );
    final book = ExternalLibraryBook(
      id: 123,
      title: 'Example',
      link: 'https://hebrewbooks.org/123',
      externalLibraryId: 'hb:123',
    );
    final opened = <String>[];
    final keys = AppWindowKeys.current;
    final launcher = PluginPageLauncher.instance;
    void navigate(String id) => opened.add(id);
    launcher.register(keys, navigate);
    addTearDown(() async {
      launcher.unregister(keys, navigate);
      launcher.markPageClosed(pluginId, viewId: tester.view.viewId);
      await tester.pumpWidget(const SizedBox.shrink());
      await settings.close();
    });

    await tester.pumpWidget(
      BlocProvider<SettingsBloc>.value(
        value: settings,
        child: MaterialApp(
          home: Builder(
            builder: (context) => Scaffold(
              body: TextButton(
                onPressed: () => showDialog<void>(
                  context: context,
                  builder: (_) => OtzarBookDialog(book: book),
                ),
                child: const Text('Open dialog'),
              ),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('Open dialog'));
    await tester.pumpAndSettle();
    expect(find.text('פתח באתר'), findsOneWidget);
    expect(find.text('Open with plugin'), findsNothing);

    registry.registerPayload(pluginId, {
      'id': 'open',
      'title': 'Open with plugin',
      'contexts': ['external-book'],
      'externalProviders': ['otzar'],
      'openPlugin': true,
    });
    await tester.pumpAndSettle();
    expect(find.text('Open with plugin'), findsNothing);

    registry.update(pluginId, 'open', {
      'externalProviders': ['hebrewbooks'],
    });
    await tester.pumpAndSettle();
    expect(find.text('Open with plugin'), findsOneWidget);
    expect(find.text('פתח באתר'), findsOneWidget);

    registry.removeAll(pluginId);
    await tester.pumpAndSettle();
    expect(find.text('Open with plugin'), findsNothing);
    registry.registerPayload(pluginId, {
      'id': 'open',
      'title': 'Open with plugin',
      'contexts': ['external-book'],
      'externalProviders': ['hebrewbooks'],
      'openPlugin': true,
    });
    await tester.pumpAndSettle();
    await tester.tap(find.text('Open with plugin'));
    await tester.pumpAndSettle();
    expect(opened, [pluginId]);
    expect(launcher.hasPendingFor(pluginId), isTrue);
    expect(find.byType(OtzarBookDialog), findsNothing);
  });
}
