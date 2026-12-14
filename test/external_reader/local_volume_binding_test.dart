import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:otzaria/external_reader/local_volume_binding.dart';
import 'package:otzaria/external_reader/windows_local_volume_identity_source.dart';
import 'package:path/path.dart' as p;

class _Volumes implements LocalVolumeIdentitySource {
  final mounted = <LocalVolumeMount>[];

  @override
  Future<LocalVolumeMount?> identify(String canonicalDirectory) async {
    for (final mount in mounted) {
      if (p.equals(mount.root, canonicalDirectory) ||
          p.isWithin(mount.root, canonicalDirectory)) {
        return mount;
      }
    }
    return null;
  }

  @override
  Future<List<LocalVolumeMount>> mountsFor(String identity) async => [
    for (final mount in mounted)
      if (mount.identity == identity) mount,
  ];
}

void main() {
  late Directory temp;
  late String first;
  late String second;
  late _Volumes source;

  setUp(() async {
    temp = await Directory.systemTemp.createTemp('volume-binding-');
    final root = await temp.resolveSymbolicLinks();
    first = (await Directory(p.join(root, 'first')).create()).path;
    second = (await Directory(p.join(root, 'second')).create()).path;
    await Directory(p.join(first, 'books')).create();
    await Directory(p.join(second, 'books')).create();
    source = _Volumes()..mounted.add((identity: 'volume-A', root: first));
  });

  tearDown(() async {
    await temp.delete(recursive: true);
  });

  Future<LocalVolumeBinding> capture() async {
    final binding = await LocalVolumeBinding.capture(
      source: source,
      selection: first,
      books: p.join(first, 'books'),
      isDriveRoot: true,
    );
    expect(binding, isNotNull);
    return binding!;
  }

  test('restores same identity at changed mount root', () async {
    final binding = await capture();
    final restored = LocalVolumeBinding.fromJson(binding.toJson())!;
    source.mounted
      ..clear()
      ..add((identity: 'volume-A', root: second))
      ..add((identity: 'volume-B', root: first));
    expect(await restored.resolve(source), (
      selection: second,
      books: p.join(second, 'books'),
    ));
  });

  test('same path and different identity cannot restore', () async {
    final binding = await capture();
    source.mounted
      ..clear()
      ..add((identity: 'volume-B', root: first));
    expect(await binding.resolve(source), isNull);
  });

  test('missing or ambiguous volume cannot restore', () async {
    final binding = await capture();
    source.mounted.clear();
    expect(await binding.resolve(source), isNull);
    source.mounted.addAll([
      (identity: 'volume-A', root: first),
      (identity: 'volume-A', root: second),
    ]);
    expect(await binding.resolve(source), isNull);
  });

  test('duplicate identity remains ambiguous without a second books folder', () async {
    final binding = await capture();
    await Directory(p.join(second, 'books')).delete();
    source.mounted.add((identity: 'volume-A', root: second));
    expect(await binding.resolve(source), isNull);
  });

  test('candidate paths cannot be relative to a Windows drive', () {
    final malformed = LocalVolumeBinding.fromJson({
      'version': 1,
      'identity': 'volume-A',
      'relativeSelection': 'C:books',
      'relativeBooks': 'C:books',
      'isDriveRoot': false,
    });
    expect(malformed, isNull);
  }, skip: !Platform.isWindows);

  test('explicit folder round trip and missing folder', () async {
    final directory = p.join(first, 'books');
    final binding = await LocalVolumeBinding.capture(
      source: source, selection: directory, books: directory, isDriveRoot: false,
    );
    expect(binding, isNotNull);
    final verified = binding!;
    expect(await verified.resolve(source), (selection: directory, books: directory));
    await Directory(directory).delete();
    expect(await verified.resolve(source), isNull);
  });

  test('malformed saved paths and versions fail closed', () async {
    final binding = await capture();
    for (final invalid in [
      {...binding.toJson(), 'relativeBooks': p.join('..', 'books')},
      {...binding.toJson(), 'relativeSelection': first},
      {...binding.toJson(), 'relativeBooks': 'other'},
      {...binding.toJson(), 'version': 2},
      {...binding.toJson(), 'identity': ''},
    ]) {
      expect(LocalVolumeBinding.fromJson(invalid), isNull);
    }
  });

  test('Windows actual local volume identity and mount lookup', () async {
    final directory = await temp.resolveSymbolicLinks();
    final windows = WindowsLocalVolumeIdentitySource();
    final mount = await windows.identify(directory);
    expect(mount, isNotNull, reason: 'Identify existing directory');
    final identified = mount!;
    final mounts = await windows.mountsFor(identified.identity);
    expect(mounts, isNotEmpty, reason: 'Native lookup of persisted volume GUID');
    expect(
      mounts.any((candidate) => p.equals(candidate.root, identified.root)),
      isTrue,
      reason: 'Native lookup must include the identified mount root',
    );
    final selected = await LocalVolumeBinding.capture(
      source: windows, selection: directory, books: directory, isDriveRoot: false,
    );
    expect(selected, isNotNull);
    final resolved = await selected!.resolve(windows);
    expect(resolved, isNotNull, reason: 'Resolve binding against mounted volume');
    expect(p.equals(resolved!.books, directory), isTrue);
  }, skip: !Platform.isWindows);
}
