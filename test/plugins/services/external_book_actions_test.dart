import 'package:flutter_test/flutter_test.dart';
import 'package:otzaria/models/books.dart';
import 'package:otzaria/plugins/models/plugin_book_identity.dart';
import 'package:otzaria/plugins/models/plugin_context_menu_item.dart';
import 'package:otzaria/plugins/services/context_menu_registry.dart';

ExternalLibraryBook externalBook(
  String identity, {
  String link = 'https://example.invalid/book',
}) => ExternalLibraryBook(
  id: 123,
  title: 'Example book',
  volume: 'Volume 2',
  link: link,
  externalLibraryId: identity,
);

Map<String, dynamic> action({String id = 'open'}) => {
  'id': id,
  'title': 'Open with plugin',
  'contexts': ['external-book'],
  'openPlugin': true,
};

void main() {
  late ContextMenuRegistry registry;

  setUp(() => registry = ContextMenuRegistry.forTesting());
  tearDown(() => registry.dispose());

  test('external actions are opt-in, and filter providers', () {
    registry.registerPayload('legacy', {'id': 'legacy', 'title': 'Legacy'});
    registry.registerPayload('library', {
      'id': 'library',
      'title': 'Library',
      'contexts': ['library-book'],
      'openPlugin': true,
    });
    registry.registerPayload('all', action());
    registry.registerPayload('otzar', {
      ...action(),
      'externalProviders': ['otzar'],
    });
    registry.registerPayload('hebrewbooks', {
      ...action(),
      'externalProviders': ['hebrewbooks'],
    });
    expect(
      registry.externalBookActions(externalBook('oh:123')).map(
        (entry) => entry.$1,
      ),
      ['all', 'otzar'],
    );
    expect(
      registry.externalBookActions(externalBook('hb:123')).map(
        (entry) => entry.$1,
      ),
      ['all', 'hebrewbooks'],
    );
  });

  test('ordinary books and unknown external providers are excluded', () {
    registry.registerPayload('reader', action());
    final books = <Book>[
      TextBook(title: 'Text', id: 123),
      PdfBook(title: 'PDF', path: 'sample.pdf', id: 123),
      PdfBook(
        title: 'Downloaded PDF',
        path: 'sample.pdf',
        id: 123,
        externalLibraryId: 'hb:123',
      ),
      externalBook('unknown:123'),
      externalBook('oh:123', link: ''),
    ];
    for (final book in books) {
      expect(registry.externalBookActions(book), isEmpty);
      expect(PluginBookIdentity.externalSelectionOf(book), isNull);
    }
  });

  test('selection contains only external catalog identity and no content', () {
    final selection = PluginBookIdentity.externalSelectionOf(
      externalBook('oh:123'),
    )!;
    expect(selection, {
      'id': 123,
      'type': 'external',
      'bookId': 'Example book',
      'source': 'external',
      'external': {'provider': 'otzar', 'id': 123},
      'bookUid': 'ext:oh:123',
      'bookTitle': 'Example book – Volume 2',
      'categoryPath': null,
      'text': '',
    });
  });

  test('only standalone top-level opening items are accepted', () {
    final invalid = <Map<String, dynamic>>[
      {'contexts': ['external-book', 'library-book']},
      {'openPlugin': false},
      {'type': 'submenu', 'children': [action()]},
      {'type': 'separator'},
      {'children': [action()]},
      {'colors': []},
      {'action': {}},
      {'externalProviders': ['unknown']},
      {'externalProviders': ['otzar', 'otzar']},
      {'externalProviders': 'otzar'},
      {'contexts': ['library-book'], 'externalProviders': ['otzar']},
    ];
    for (final patch in invalid) {
      expect(
        () => registry.registerPayload('reader', {...action(), ...patch}),
        throwsA(isA<PluginContextMenuException>()),
        reason: '$patch',
      );
    }
  });

  test('provider filters survive updates and removal hides actions', () {
    registry.registerPayload('reader', {
      ...action(),
      'externalProviders': ['otzar'],
    });
    registry.update('reader', 'open', {'title': 'Updated'});
    expect(
      registry.externalBookActions(externalBook('oh:123')).single.$2.label,
      'Updated',
    );
    expect(registry.externalBookActions(externalBook('hb:123')), isEmpty);
    registry.update('reader', 'open', {'externalProviders': []});
    expect(registry.externalBookActions(externalBook('hb:123')), hasLength(1));
    registry.removeAll('reader');
    expect(registry.externalBookActions(externalBook('oh:123')), isEmpty);
  });
}
