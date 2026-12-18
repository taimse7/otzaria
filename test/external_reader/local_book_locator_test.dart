import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:otzaria/external_reader/local_book_locator.dart';
import 'package:path/path.dart' as p;

void main() {
  late Directory root;
  late LocalBookLocator locator;

  setUp(() async {
    root = await Directory.systemTemp.createTemp('local-book-locator-');
    locator = LocalBookLocator();
  });

  tearDown(() async {
    locator.clear();
    await root.delete(recursive: true);
  });

  Future<Directory> folder(String name) =>
      Directory(p.join(root.path, name)).create();

  Future<File> book(Directory directory, int id) =>
      File(p.join(directory.path, '$id.book')).writeAsString('synthetic');

  test('root selection resolves exact catalog ID without scanning', () async {
    final books = await folder('books');
    final file = await book(books, 500001);
    await folder('unrelated');
    expect(await locator.select(root.path), isTrue);
    expect(await locator.presence(500001), LocalBookPresence.present);
    expect(await locator.presence(500002), LocalBookPresence.absent);
    expect(await locator.resolveForOpen(500001), await file.resolveSymbolicLinks());
    expect(await locator.resolveForOpen(-1), isNull);
    expect(await locator.presence(0), LocalBookPresence.unavailable);
  });

  test('an open cannot outlive its selection or reuse a deleted file', () async {
    final books = await folder('books');
    final file = await book(books, 42);
    expect(await locator.select(root.path), isTrue);
    final pending = locator.resolveForOpen(42);
    locator.clear();
    expect(await pending, isNull);
    expect(await locator.select(root.path), isTrue);
    expect(await locator.resolveForOpen(42), await file.resolveSymbolicLinks());
    await file.delete();
    expect(await locator.resolveForOpen(42), isNull);
  });

  test('explicit directory and Books spelling work on local storage', () async {
    final capitalized = await folder('Books');
    await book(capitalized, 12);
    expect(await locator.select(root.path), isTrue);
    expect(await locator.presence(12), LocalBookPresence.present);
    final custom = await folder('custom');
    await book(custom, 13);
    expect(await locator.select(custom.path, isDriveRoot: false), isTrue);
    expect(await locator.presence(12), LocalBookPresence.absent);
    expect(await locator.presence(13), LocalBookPresence.present);
  });

  test('fresh open rejects stale positive presence after removal', () async {
    final books = await folder('books');
    final file = await book(books, 1);
    expect(await locator.select(root.path), isTrue);
    expect(await locator.presence(1), LocalBookPresence.present);
    await file.delete();
    expect(await locator.resolveForOpen(1), isNull);
    locator.clear();
    expect(await locator.presence(1), LocalBookPresence.unavailable);
    expect(await locator.select(root.path), isTrue);
    expect(await locator.presence(1), LocalBookPresence.absent);
  });

  test('missing directory and relative selection fail closed', () async {
    expect(await locator.select(root.path), isFalse);
    expect(await locator.select('relative'), isFalse);
    expect(locator.selectedDirectory, isNull);
    expect(await locator.resolveForOpen(1), isNull);
  });

  test('coalesces requests and bounds pending work', () async {
    final books = await folder('books');
    await book(books, 1);
    expect(await locator.select(root.path), isTrue);
    final first = locator.presence(1);
    expect(identical(first, locator.presence(1)), isTrue);
    final pending = [
      for (var id = 2; id <= LocalBookLocator.maxPendingProbes; id++)
        locator.presence(id),
    ];
    expect(await locator.presence(1000), LocalBookPresence.busy);
    expect(await first, LocalBookPresence.present);
    expect(await Future.wait(pending), everyElement(LocalBookPresence.absent));
  });

  test('changing selection invalidates queued and cached results', () async {
    final old = await folder('old');
    final next = await folder('next');
    await book(old, 7);
    expect(await locator.select(old.path, isDriveRoot: false), isTrue);
    final pending = [for (var id = 1; id <= 20; id++) locator.presence(id)];
    final changed = locator.select(next.path, isDriveRoot: false);
    expect(await Future.wait(pending), everyElement(LocalBookPresence.unavailable));
    expect(await changed, isTrue);
    expect(await locator.presence(7), LocalBookPresence.absent);
  });

  test('clear and drain detach callers and finish pending filesystem work', () async {
    final books = await folder('books');
    await book(books, 1);
    expect(await locator.select(root.path), isTrue);
    final pending = [for (var id = 1; id <= 20; id++) locator.presence(id)];
    locator.clear();
    await locator.drain();
    expect(await Future.wait(pending), everyElement(LocalBookPresence.unavailable));
    expect(locator.selectedDirectory, isNull);
    expect(await locator.select(root.path), isTrue);
    expect(await locator.presence(1), LocalBookPresence.present);
  });

  test('removed directory is not treated as an absent book', () async {
    final books = await folder('books');
    expect(await locator.select(root.path), isTrue);
    await books.delete();
    expect(await locator.presence(1), LocalBookPresence.unavailable);
  });
}
