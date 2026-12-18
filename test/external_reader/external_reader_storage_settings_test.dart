import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:otzaria/external_reader/external_page_reader.dart';
import 'package:otzaria/external_reader/external_reader_storage_settings.dart';
import 'package:otzaria/settings/engine/app_settings_store.dart';

import '../helpers/memory_settings_cache.dart';

class _Reader implements ExternalStoragePageReader {
  ExternalStorageState state = (
    status: ExternalStorageStatus.unconfigured,
    label: null,
  );
  final selections = <(String, bool)>[];
  int clears = 0;

  @override
  Future<ExternalStorageState> storageState() async => state;

  @override
  Future<ExternalStorageState> selectStorage(
    String absolutePath, {
    required bool isDriveRoot,
  }) async {
    selections.add((absolutePath, isDriveRoot));
    state = (status: ExternalStorageStatus.ready, label: absolutePath);
    return state;
  }

  @override
  Future<ExternalStorageState> clearStorage() async {
    clears++;
    state = (status: ExternalStorageStatus.unconfigured, label: null);
    return state;
  }

  @override
  Future<bool> isLocallyAvailable(ExternalReaderRequest request) async => false;

  @override
  Future<ExternalPageDocument> open(ExternalReaderRequest request) =>
      throw StateError('Settings must not open books');
}

class _DetachableReader extends _Reader implements ExternalDetachableStorageReader {
  int releases = 0;
  bool failRelease = false;
  Completer<void>? releaseGate;
  Completer<void>? resumeGate;
  int resumes = 0;

  @override
  Future<ExternalStorageState> releaseStorage() async {
    releases++;
    final gate = releaseGate;
    if (gate != null) await gate.future;
    if (failRelease) throw StateError('private-drive-path');
    state = (status: ExternalStorageStatus.released, label: null);
    return state;
  }

  @override
  Future<ExternalStorageState> resumeStorage() async {
    resumes++;
    final gate = resumeGate;
    if (gate != null) await gate.future;
    state = (status: ExternalStorageStatus.ready, label: '/saved');
    return state;
  }
}

void main() {
  const owner = 'test.reader';
  late ExternalPageReaderRegistry registry;
  late _Reader reader;
  setUpAll(() => Settings.init(cacheProvider: MemorySettingsCache()));

  setUp(() {
    reader = _Reader();
    registry = ExternalPageReaderRegistry()
      ..register(readerId: owner, provider: 'otzar', reader: reader);
  });

  Future<void> show(
    WidgetTester tester, {
    required StoragePicker picker,
    String pluginId = owner,
    String? provider,
    bool authorized = true,
  }) async {
    await tester.pumpWidget(MaterialApp(
      home: Scaffold(
        body: ExternalReaderStorageSettings(
          pluginId: pluginId,
          provider: provider,
          registry: registry,
          pickerForTesting: picker,
          authorizeForTesting: (_) async => authorized,
        ),
      ),
    ));
    await tester.pumpAndSettle();
  }

  Future<void> finish(WidgetTester tester) async {
    await tester.pumpWidget(const SizedBox.shrink());
    registry.dispose();
  }

  testWidgets('owner can choose drive or folder, refresh and clear', (tester) async {
    await show(tester, picker: (_, {required isDriveRoot}) async =>
        isDriveRoot ? '/drive' : '/custom');
    expect(find.text('לא נבחר כונן'), findsOneWidget);
    await tester.tap(find.text('בחר כונן'));
    await tester.pumpAndSettle();
    expect(reader.selections, [('/drive', true)]);
    expect(find.text('הכונן זוהה בהצלחה'), findsOneWidget);
    await tester.tap(find.text('בחר תיקייה'));
    await tester.pumpAndSettle();
    expect(reader.selections.last, ('/custom', false));
    reader.state = (status: ExternalStorageStatus.unavailable, label: '/custom');
    await tester.tap(find.text('בדוק שוב'));
    await tester.pumpAndSettle();
    expect(find.text('תיקיית הספרים אינה זמינה'), findsOneWidget);
    await tester.tap(find.text('הסר בחירה'));
    await tester.pumpAndSettle();
    expect(reader.clears, 1);
    expect(find.text('לא נבחר כונן'), findsOneWidget);
    await finish(tester);
  });

  testWidgets('release and resume are distinct from erasing selection', (tester) async {
    registry.unregister(readerId: owner, provider: 'otzar', reader: reader);
    final detachable = _DetachableReader()
      ..state = (status: ExternalStorageStatus.ready, label: '/saved');
    registry.register(readerId: owner, provider: 'otzar', reader: detachable);
    await show(tester, picker: (_, {required isDriveRoot}) async => null);
    await tester.tap(find.text('שחרר כונן'));
    await tester.pumpAndSettle();
    expect(detachable.releases, 1);
    expect(detachable.clears, 0);
    expect(find.text('הכונן שוחרר על ידי אוצריא'), findsOneWidget);
    await tester.tap(find.text('חבר כונן שמור'));
    await tester.pumpAndSettle();
    expect(detachable.resumes, 1);
    expect(detachable.selections, isEmpty);
    expect(find.text('הכונן זוהה בהצלחה'), findsOneWidget);
    await finish(tester);
  });

  testWidgets('slow release waits for confirmation and resume hides eject advice', (tester) async {
    registry.unregister(readerId: owner, provider: 'otzar', reader: reader);
    final gate = Completer<void>();
    final resume = Completer<void>();
    final detachable = _DetachableReader()
      ..state = (status: ExternalStorageStatus.ready, label: '/saved')
      ..releaseGate = gate
      ..resumeGate = resume;
    registry.register(readerId: owner, provider: 'otzar', reader: detachable);
    await show(tester, picker: (_, {required isDriveRoot}) async => null);
    final advice = find.text('כעת אפשר לבקש הוצאה בטוחה במערכת ההפעלה.');
    await tester.tap(find.text('שחרר כונן'));
    await tester.pump();
    expect(find.text('משחרר את הכונן…'), findsOneWidget);
    expect(find.text('הכונן זוהה בהצלחה'), findsNothing);
    await tester.pump(const Duration(seconds: 6));
    expect(find.textContaining('שחרור הכונן עדיין נמשך'), findsOneWidget);
    expect(advice, findsNothing);
    gate.complete();
    await tester.pumpAndSettle();
    expect(advice, findsOneWidget);
    await tester.tap(find.text('חבר כונן שמור'));
    await tester.pump();
    expect(advice, findsNothing);
    expect(find.text('הכונן שוחרר על ידי אוצריא'), findsNothing);
    resume.complete();
    await tester.pumpAndSettle();
    expect(find.text('הכונן זוהה בהצלחה'), findsOneWidget);
    await finish(tester);
  });

  testWidgets('recovery settings are scoped to one provider', (tester) async {
    final other = _Reader();
    registry.register(readerId: owner, provider: 'hebrewbooks', reader: other);
    await show(tester, provider: 'otzar', picker: (_, {required isDriveRoot}) async => '/drive');
    expect(find.text('אחסון ספרים מקומי (otzar)'), findsOneWidget);
    expect(find.text('אחסון ספרים מקומי (hebrewbooks)'), findsNothing);
    await tester.tap(find.text('בחר כונן'));
    await tester.pumpAndSettle();
    expect(reader.selections, [('/drive', true)]);
    expect(other.selections, isEmpty);
    await finish(tester);
  });

  testWidgets('failed native release stays visible without exposing error text', (tester) async {
    registry.unregister(readerId: owner, provider: 'otzar', reader: reader);
    final detachable = _DetachableReader()
      ..state = (status: ExternalStorageStatus.ready, label: null)
      ..failRelease = true;
    registry.register(readerId: owner, provider: 'otzar', reader: detachable);
    await show(tester, picker: (_, {required isDriveRoot}) async => null);
    await tester.tap(find.text('שחרר כונן'));
    await tester.pumpAndSettle();
    expect(find.text('לא ניתן לבצע את פעולת הכונן'), findsOneWidget);
    expect(find.textContaining('private-drive-path'), findsNothing);
    expect(find.text('כעת אפשר לבקש הוצאה בטוחה במערכת ההפעלה.'), findsNothing);
    expect(tester.takeException(), isNull);
    detachable.failRelease = false;
    await tester.tap(find.text('שחרר כונן'));
    await tester.pumpAndSettle();
    expect(detachable.releases, 2);
    expect(find.text('הכונן שוחרר על ידי אוצריא'), findsOneWidget);
    await finish(tester);
  });

  testWidgets('other plugin cannot configure a registered reader', (tester) async {
    await show(tester, pluginId: 'other', picker: (_, {required isDriveRoot}) async => '/drive');
    expect(find.text('בחר כונן'), findsNothing);
    expect(reader.selections, isEmpty);
    await finish(tester);
  });

  testWidgets('denied protection does not invoke picker', (tester) async {
    var picks = 0;
    await show(tester, authorized: false, picker: (_, {required isDriveRoot}) async {
      picks++;
      return '/drive';
    });
    await tester.tap(find.text('בחר כונן'));
    await tester.pumpAndSettle();
    expect(picks, 0);
    expect(reader.selections, isEmpty);
    await finish(tester);
  });

  testWidgets('cancelling picker preserves selection', (tester) async {
    reader.state = (status: ExternalStorageStatus.ready, label: '/old');
    await show(tester, picker: (_, {required isDriveRoot}) async => null);
    await tester.tap(find.text('בחר כונן'));
    await tester.pumpAndSettle();
    expect(find.text('/old'), findsOneWidget);
    expect(reader.selections, isEmpty);
    await finish(tester);
  });

  testWidgets('registration replacement invalidates pending picker result', (tester) async {
    final pending = Completer<String?>();
    await show(tester, picker: (_, {required isDriveRoot}) => pending.future);
    await tester.tap(find.text('בחר כונן'));
    await tester.pump();
    registry.unregister(readerId: owner, provider: 'otzar', reader: reader);
    registry.register(readerId: owner, provider: 'otzar', reader: reader);
    pending.complete('/drive');
    await tester.pumpAndSettle();
    expect(reader.selections, isEmpty);
    expect(find.text('לא נבחר כונן'), findsOneWidget);
    await finish(tester);
  });

  testWidgets('closing settings discards pending picker result', (tester) async {
    final pending = Completer<String?>();
    await show(tester, picker: (_, {required isDriveRoot}) => pending.future);
    await tester.tap(find.text('בחר כונן'));
    await tester.pump();
    await tester.pumpWidget(const SizedBox.shrink());
    pending.complete('/drive');
    await tester.pumpAndSettle();
    expect(reader.selections, isEmpty);
    expect(tester.takeException(), isNull);
    registry.dispose();
  });
}
