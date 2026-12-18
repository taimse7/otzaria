import 'dart:async';
import 'dart:collection';
import 'dart:io';

import 'package:path/path.dart' as p;

/// Presence is only a filesystem hint, not proof that a reader can open a
/// document or that the caller is authorized to read its contents.
enum LocalBookPresence { present, absent, unavailable, busy }

/// Host-only lookup of catalog IDs in a user-selected local directory.
/// No directory enumeration, catalog duplication, or book content reads.
final class LocalBookLocator {
  static const int maxConcurrentProbes = 4;
  static const int maxPendingProbes = 64;
  static const int maxCachedEntries = 512;
  static const _presentTtl = Duration(seconds: 10);
  static const _absentTtl = Duration(seconds: 3);

  final _clock = Stopwatch()..start();
  // Non-const map literals preserve insertion order (LRU eviction).
  final _cache = <int, ({LocalBookPresence value, Duration expires})>{};
  final _pending = <int, _Probe>{};
  final _queue = Queue<_Probe>();
  String? _directory;
  int _generation = 0;
  int _active = 0;
  Completer<void>? _idle;

  String? get selectedDirectory => _directory;

  /// Select a drive root (look only for books/Books), or a directory selected
  /// explicitly by the user. A failed or superseded selection clears no newer
  /// selection and never falls back to another drive.
  Future<bool> select(String absolutePath, {bool isDriveRoot = true}) async {
    clear();
    final generation = _generation;
    if (!p.isAbsolute(absolutePath) || absolutePath.contains('\u0000')) {
      return false;
    }
    try {
      final root = await Directory(absolutePath).resolveSymbolicLinks();
      if (!await Directory(root).exists()) return false;
      final candidates = isDriveRoot
          ? [p.join(root, 'books'), p.join(root, 'Books')]
          : [root];
      for (final candidate in candidates) {
        if (generation != _generation) return false;
        if (!await Directory(candidate).exists()) continue;
        final directory = await Directory(candidate).resolveSymbolicLinks();
        if (isDriveRoot && !p.isWithin(root, directory)) continue;
        if (generation != _generation) return false;
        _directory = directory;
        return true;
      }
    } on FileSystemException {
      return false;
    }
    return false;
  }

  /// Call on explicit deselection or known volume removal. Old results cannot
  /// populate the new selection's cache.
  void clear() {
    _generation++;
    _directory = null;
    _cache.clear();
    // Detach callers immediately even when the operating system still has
    // a filesystem request in flight. The bounded slots remain occupied
    // until those requests return; no unbounded replacement work is started.
    for (final probe in _pending.values) {
      if (!probe.result.isCompleted) {
        probe.result.complete(LocalBookPresence.unavailable);
      }
    }
    _pending.clear();
    _queue.clear();
  }

  /// Call after clear() to wait for physical filesystem probes, not only
  /// for their detached callers. New work must remain disabled by the host.
  Future<void> drain() {
    if (_active == 0 && _queue.isEmpty) {
      return Future<void>.value();
    }
    return (_idle ??= Completer<void>()).future;
  }

  Future<LocalBookPresence> presence(int id) {
    final directory = _directory;
    if (id <= 0 || directory == null) {
      return Future.value(LocalBookPresence.unavailable);
    }
    final existing = _pending[id];
    if (existing != null) return existing.result.future;
    final cached = _cache.remove(id);
    if (cached != null && _clock.elapsed < cached.expires) {
      _cache[id] = cached;
      return Future.value(cached.value);
    }
    if (_queue.length + _active >= maxPendingProbes) {
      return Future.value(LocalBookPresence.busy);
    }
    final probe = _Probe(id, directory, _generation);
    _pending[id] = probe;
    _queue.add(probe);
    _pump();
    return probe.result.future;
  }

  void _pump() {
    while (_active < maxConcurrentProbes && _queue.isNotEmpty) {
      final probe = _queue.removeFirst();
      _active++;
      unawaited(_run(probe));
    }
  }

  Future<void> _run(_Probe probe) async {
    try {
      var result = await _probe(probe.directory, probe.id);
      if (probe.generation != _generation) {
        result = LocalBookPresence.unavailable;
      } else if (result == LocalBookPresence.present ||
          result == LocalBookPresence.absent) {
        final ttl = result == LocalBookPresence.present
            ? _presentTtl
            : _absentTtl;
        _cache[probe.id] = (value: result, expires: _clock.elapsed + ttl);
        while (_cache.length > maxCachedEntries) {
          _cache.remove(_cache.keys.first);
        }
      }
      if (!probe.result.isCompleted) probe.result.complete(result);
    } catch (error, stack) {
      if (!probe.result.isCompleted) probe.result.completeError(error, stack);
    } finally {
      if (identical(_pending[probe.id], probe)) _pending.remove(probe.id);
      _active--;
      _pump();
      if (_active == 0 && _queue.isEmpty) {
        _idle?.complete();
        _idle = null;
      }
    }
  }

  static String _file(String directory, int id) => p.join(directory, '$id.book');

  static Future<LocalBookPresence> _probe(String directory, int id) async {
    try {
      final type = await FileSystemEntity.type(_file(directory, id),
          followLinks: false);
      if (type == FileSystemEntityType.file) return LocalBookPresence.present;
      return await Directory(directory).exists()
          ? LocalBookPresence.absent
          : LocalBookPresence.unavailable;
    } on FileSystemException {
      return LocalBookPresence.unavailable;
    }
  }

  /// Fresh resolution for a trusted host. Never uses a positive cache entry.
  /// Caller must independently authorize and validate the source at open.
  /// A path is not a durable volume identity or an open file handle.
  Future<String?> resolveForOpen(int id) async {
    final directory = _directory;
    final generation = _generation;
    if (directory == null || id <= 0) return null;
    try {
      final candidate = _file(directory, id);
      if (await FileSystemEntity.type(candidate, followLinks: false) !=
          FileSystemEntityType.file) {
        return null;
      }
      if (generation != _generation) return null;
      // Resolve both fresh paths concurrently after rejecting file links.
      final paths = await Future.wait<String>([
        Directory(directory).resolveSymbolicLinks(),
        File(candidate).resolveSymbolicLinks(),
      ]);
      final currentDirectory = paths[0];
      final canonical = paths[1];
      if (generation != _generation ||
          !p.equals(directory, currentDirectory) ||
          !p.equals(candidate, canonical)) {
        return null;
      }
      return canonical;
    } on FileSystemException {
      return null;
    }
  }
}

final class _Probe {
  _Probe(this.id, this.directory, this.generation);
  final int id;
  final String directory;
  final int generation;
  final result = Completer<LocalBookPresence>();
}
