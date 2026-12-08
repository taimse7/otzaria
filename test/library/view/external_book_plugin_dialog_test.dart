import 'package:bloc_test/bloc_test.dart';
import 'package:flutter/material.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:otzaria/core/windowing/app_window_keys.dart';
import 'package:otzaria/library/view/otzar_book_dialog.dart';
import 'package:otzaria/models/books.dart';
import 'package:otzaria/plugins/services/context_menu_registry.dart';
import 'package:otzaria/plugins/services/plugin_page_launcher.dart';
import 'package:otzaria/settings/engine/app_settings_store.dart';
import 'package:otzaria/settings/engine/settings_bloc.dart';
import 'package:otzaria/settings/engine/settings_event.dart';
import 'package:otzaria/settings/engine/settings_state.dart';

import '../../test_helpers/memory_cache_provider.dart';

class _MockSettingsBloc extends MockBloc<SettingsEvent, SettingsState>
    implements SettingsBloc {}

void main() {
  const pluginId = 'test.external-reader';
  final registry = ContextMenuRegistry.instance;

  setUpAll(() async {
    await Settings.init(cacheProvider: MemoryCacheProvider());
  });

  tearDown(() => registry.removeAll(pluginId));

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
