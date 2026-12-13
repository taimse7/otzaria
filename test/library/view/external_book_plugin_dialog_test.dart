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

class _LocalReader implements ExternalLocalPageReader {
  _LocalReader(this.probe);

  final Future<bool> Function(ExternalReaderRequest) probe;

  @override
  Future<bool> isLocallyAvailable(ExternalReaderRequest request) => probe(request);

  @override
  Future<ExternalPageDocument> open(ExternalReaderRequest request) =>
      throw StateError('Dialog must not open the document');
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
