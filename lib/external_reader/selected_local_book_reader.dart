import 'dart:async';
import 'dart:developer' show TimelineTask;
import 'dart:io';

import 'package:otzaria/external_reader/external_page_reader.dart';
import 'package:otzaria/external_reader/external_storage_preferences.dart';
import 'package:otzaria/external_reader/local_book_locator.dart';
import 'package:otzaria/external_reader/local_volume_binding.dart';
import 'package:path/path.dart' as p;

/// Trusted host policy, not a plugin bridge. Implementations must check the
/// active installation, read authorization and selected volume identity.
/// A saved path or matching filename alone is never sufficient.
abstract interface class LocalBookAccessPolicy {
  Future<bool> confirmSelection(String directory);

  /// Resolve a saved preference only against a durable, previously approved
  /// volume binding. Return the current path in the saved selection mode
  /// (drive root or explicit folder), or null. Never grant from a path alone.
  Future<String?> restoreSelection(ExternalStoragePreference preference);

  /// Check the existing authorization and volume identity without granting it.
  Future<bool> isSelectionCurrent(String directory);
  Future<bool> canRead(String directory, ExternalReaderRequest request);
}

/// The implementation must authorize the actual opened source (not just
/// a pathname), open read-only, and close resources on failure.
typedef AuthorizedDocumentOpener = Future<ExternalPageDocument> Function(
  ExternalReaderRequest request,
  String sourcePath,
);

// Only identical in-flight UI hints from the same selection may share
// work. Include all request fields, not merely a numeric catalog ID.
typedef _AvailabilityKey = ({
  int generation,
  String directory,
  int id,
  String provider,
  String catalogId,
  String bookUid,
  String title,
});

/// Composes the host storage UI with the existing bounded locator. No private
/// format implementation, decoding, or JavaScript access lives here.
final class SelectedLocalBookReader implements
    ExternalDetachableStorageReader, ExternalReaderAdmissionSource {
  factory SelectedLocalBookReader({
    required ExternalStoragePreferences preferences,
    required LocalBookAccessPolicy access,
    required AuthorizedDocumentOpener openAuthorized,
    required Future<void> Function() releaseDocuments,
    required void Function() onAvailabilityChanged,
    required int? Function(ExternalReaderRequest) catalogId,
    LocalVolumeIdentitySource? volumeSource,
  }) => SelectedLocalBookReader._(
    preferences,
    access,
    openAuthorized,
    releaseDocuments,
    onAvailabilityChanged,
    catalogId,
    volumeSource,
  );

  SelectedLocalBookReader._(
    this._preferences,
    this._access,
    this._openAuthorized,
    this._releaseDocuments,
    this._onAvailabilityChanged,
    this._catalogId,
    this._volumeSource,
  );

  final ExternalStoragePreferences _preferences;
  final LocalBookAccessPolicy _access;
  final AuthorizedDocumentOpener _openAuthorized;
  // Host closes all its affected viewer sessions, preserving tab/history state,
  // and drains their native handles and any policy-owned volume resources.
  final Future<void> Function() _releaseDocuments;
  final void Function() _onAvailabilityChanged;
  final int? Function(ExternalReaderRequest) _catalogId;
  final LocalVolumeIdentitySource? _volumeSource;
  final _locator = LocalBookLocator();
  // Documents rejected before ownership reaches a viewer session. Keep failed
  // closes reachable until a subsequent drain proves their handles are closed.
  final _failedRejectedCloses = Set<ExternalPageDocument>.identity();
  LocalVolumeBinding? _binding;

  // Bound host policy work as well as the underlying filesystem probes.
  static const maxConcurrentAvailabilityChecks = 4;
  static const maxConcurrentOpens = 2;
  final _availabilityInFlight = <_AvailabilityKey, Future<bool>>{};
  int _activeChecks = 0;
  int _activeOpens = 0;
  int _generation = 0;
  bool _changing = false;
  bool _disposed = false;
  bool _released = false;
  bool _manualReleaseRequested = false;
  bool _drainFailed = false;
  Completer<void>? _idle;
  Completer<void>? _transition;
  Future<void>? _shutdown;
  Future<void>? _suspension;

  static const ExternalStorageState _unconfigured = (
    status: ExternalStorageStatus.unconfigured,
    label: null,
  );
  static const ExternalStorageState _unavailable = (
    status: ExternalStorageStatus.unavailable,
    label: null,
  );

  bool _current(int generation) =>
      !_disposed && generation == _generation;

  @override
  ExternalReaderAdmission get sessionAdmission {
    if (_disposed) return ExternalReaderAdmission.unavailable;
    if (_changing || _suspension != null) return ExternalReaderAdmission.draining;
    if (_drainFailed || _failedRejectedCloses.isNotEmpty) {
      return ExternalReaderAdmission.closeFailed;
    }
    return ExternalReaderAdmission.available;
  }

  bool _active(int generation) =>
      _current(generation) && !_released &&
      sessionAdmission == ExternalReaderAdmission.available;

  Future<bool> _volumeMatches(String directory) async {
    final source = _volumeSource;
    if (source == null) {
      return true;
    }
    final binding = _binding;
    return binding != null && await binding.matchesBooks(source, directory);
  }

  // Both checks remain authoritative and fresh. They are independent,
  // and overlapping identity probes can share work in the platform source.
  Future<ExternalReaderOpenFailureReason?> _authorizationFailure(
    String directory, ExternalReaderRequest request, int generation,
  ) async {
    if (!_active(generation)) {
      return ExternalReaderOpenFailureReason.selectionChanged;
    }
    final results = await Future.wait<bool>([
      _access.canRead(directory, request),
      _volumeMatches(directory),
    ]);
    if (!_active(generation)) {
      return ExternalReaderOpenFailureReason.selectionChanged;
    }
    if (!results[1]) return ExternalReaderOpenFailureReason.storageUnavailable;
    if (!results[0]) return ExternalReaderOpenFailureReason.accessDenied;
    return null;
  }

  Future<void> _requireAuthorization(
    String directory, ExternalReaderRequest request, int generation,
  ) async {
    final failure = await _authorizationFailure(directory, request, generation);
    if (failure != null) throw ExternalReaderOpenFailure(failure);
  }

  void _clearLocator() {
    _binding = null;
    _locator.clear();
  }

  void _signalIdle() {
    if (_activeChecks == 0 && _activeOpens == 0) {
      _idle?.complete();
      _idle = null;
    }
  }

  void _beginTransition() {
    _changing = true;
    _transition = Completer<void>();
    _onAvailabilityChanged();
  }

  void _endTransition() {
    _changing = false;
    final transition = _transition;
    _transition = null;
    transition?.complete();
  }

  /// Permanently stop this reader. Unlike dispose(), this is a resource
  /// boundary: wait for an in-flight selection/restore and all owned work.
  /// A failure must propagate to the host; never claim a successful drain.
  Future<void> shutdown() {
    dispose();
    return _shutdown ??= _finishShutdown();
  }

  /// Invalidate synchronously on confirmed removal, then drain. Preserve
  /// the saved preference and manual release suspension.
  Future<void> suspendStorage() {
    if (_disposed) {
      return _shutdown ?? Future<void>.value();
    }
    final existing = _suspension;
    if (existing != null) {
      return existing;
    }
    final completion = Completer<void>();
    _suspension = completion.future;
    invalidate();
    unawaited(_finishSuspension(completion));
    return completion.future;
  }

  Future<void> _finishSuspension(Completer<void> completion) async {
    try {
      final transition = _transition;
      if (transition != null) {
        await transition.future;
      }
      await _drain();
      completion.complete();
    } catch (error, stack) {
      completion.completeError(error, stack);
    } finally {
      _suspension = null;
      if (!_disposed) {
        _onAvailabilityChanged();
      }
    }
  }

  Future<void> _finishShutdown() async {
    final suspension = _suspension;
    if (suspension != null) {
      try {
        await suspension;
      } catch (_) {
        // Retry the full drain below; a remaining close failure propagates.
      }
    }
    final transition = _transition;
    if (transition != null) {
      await transition.future;
    }
    await _drain();
  }

  Future<void> _drain() async {
    if (_activeChecks != 0 || _activeOpens != 0) {
      await (_idle ??= Completer<void>()).future;
    }
    await _locator.drain();
    try {
      try {
        await Future.wait<void>([
          for (final document in _failedRejectedCloses.toList(growable: false))
            _retryRejectedClose(document),
        ]);
      } finally {
        // Even if a rejected open still owns a handle, drain the viewer sessions.
        await _releaseDocuments();
      }
      _drainFailed = false;
    } catch (_) {
      _drainFailed = true;
      rethrow;
    }
  }

  Future<void> _retryRejectedClose(ExternalPageDocument document) async {
    await document.close();
    _failedRejectedCloses.remove(document);
  }

  Future<void> _closeRejectedDocument(
    ExternalPageDocument document, int generation,
  ) async {
    try {
      await document.close();
    } catch (_) {
      final wasActive = _active(generation);
      _failedRejectedCloses.add(document);
      if (wasActive) {
        invalidate();
      } else if (!_disposed) {
        _onAvailabilityChanged();
      }
      rethrow;
    }
  }

  /// Call on disable, revocation or confirmed storage removal. Existing
  /// document lifetimes remain the responsibility of the trusted opener.
  void invalidate() {
    if (_disposed) {
      return;
    }
    _generation++;
    _clearLocator();
    _onAvailabilityChanged();
  }

  void dispose() {
    if (_disposed) {
      return;
    }
    _disposed = true;
    _generation++;
    _clearLocator();
  }

  @override
  Future<ExternalStorageState> storageState() async {
    if (sessionAdmission != ExternalReaderAdmission.available) {
      return _unavailable;
    }
    if (_released) {
      return (status: ExternalStorageStatus.released, label: null);
    }
    final generation = _generation;
    final directory = _locator.selectedDirectory;
    if (directory != null) {
      if (_activeChecks >= maxConcurrentAvailabilityChecks) {
        return _unavailable;
      }
      _activeChecks++;
      var valid = false;
      try {
        valid = await Directory(directory).exists() &&
            _active(generation) &&
            await _access.isSelectionCurrent(directory) &&
            _active(generation) &&
            await _volumeMatches(directory);
      } on Exception {
        // A failed identity or accessibility check cannot publish ready.
      } finally {
        _activeChecks--;
        _signalIdle();
      }
      if (!_active(generation)) {
        return _unavailable;
      }
      if (valid) {
        return (status: ExternalStorageStatus.ready, label: directory);
      }
      invalidate();
      return (status: ExternalStorageStatus.unavailable, label: directory);
    }
    final saved = await _preferences.load();
    if (!_active(generation)) {
      return _unavailable;
    }
    // The host invokes restoreStorageIfNeeded once at startup and on a
    // verified reconnect. A status query must never silently resume released storage.
    return saved == null
        ? _unconfigured
        : (status: ExternalStorageStatus.unavailable, label: saved.path);
  }

  @override
  Future<ExternalStorageState> selectStorage(
    String absolutePath, {
    required bool isDriveRoot,
  }) async {
    if (_disposed || _changing || _suspension != null) {
      return _unavailable;
    }
    _beginTransition();
    final generation = ++_generation;
    _clearLocator();
    var committed = false;
    try {
      await _drain();
      if (!_current(generation)) {
        return _unavailable;
      }
      _released = false;
      final found = await _locator.select(absolutePath, isDriveRoot: isDriveRoot);
      final directory = _locator.selectedDirectory;
      if (!_current(generation) || !found || directory == null) {
        return _unavailable;
      }
      if (!await _access.confirmSelection(directory) || !_current(generation)) {
        return _unavailable;
      }
      final preference = (path: absolutePath, isDriveRoot: isDriveRoot);
      final source = _volumeSource;
      final binding = source == null ? null : await LocalVolumeBinding.capture(
        source: source,
        selection: absolutePath,
        books: directory,
        isDriveRoot: isDriveRoot,
      );
      if (!_current(generation) || (source != null && binding == null)) {
        return _unavailable;
      }
      final saved = binding == null
          ? await _preferences.save(preference)
          : await _preferences.saveBound(preference, binding);
      if (!saved || !_current(generation)) {
        return _unavailable;
      }
      _binding = binding;
      if (!await _access.isSelectionCurrent(directory) ||
          !_current(generation) || !await _volumeMatches(directory) ||
          !_current(generation)) {
        return _unavailable;
      }
      committed = true;
      _manualReleaseRequested = false;
      return (status: ExternalStorageStatus.ready, label: directory);
    } finally {
      _endTransition();
      // A failed selection may have resolved a path before authorization.
      // Only the committed ready state may become visible to book probes.
      if (!committed || !_current(generation)) {
        _clearLocator();
      }
      if (!_disposed) {
        _onAvailabilityChanged();
      }
    }
  }

  @override
  Future<ExternalStorageState> clearStorage() async {
    if (_disposed || _changing || _suspension != null) {
      return _unavailable;
    }
    _beginTransition();
    final generation = ++_generation;
    _clearLocator();
    try {
      await _drain();
      if (!_current(generation)) {
        return _unavailable;
      }
      await _preferences.clear();
      _released = false;
      _manualReleaseRequested = false;
      return _current(generation) ? _unconfigured : _unavailable;
    } finally {
      _endTransition();
      if (!_disposed) {
        _onAvailabilityChanged();
      }
    }
  }

  @override
  Future<ExternalStorageState> releaseStorage() async {
    if (_disposed || _changing || _suspension != null) {
      return _unavailable;
    }
    _beginTransition();
    final generation = ++_generation;
    _clearLocator();
    _manualReleaseRequested = true;
    _released = false;
    try {
      await _drain();
      if (!_current(generation)) {
        return _unavailable;
      }
      _released = true;
      return (status: ExternalStorageStatus.released, label: null);
    } finally {
      _endTransition();
      if (!_disposed) {
        _onAvailabilityChanged();
      }
    }
  }

  /// Host entry point for startup or a verified reconnect event. Do not
  /// reopen storage after explicit release (even if release failed), and do
  /// not tear down live documents on duplicate connection notifications.
  Future<ExternalStorageState> restoreStorageIfNeeded() async {
    if (_disposed || _changing || _suspension != null || _manualReleaseRequested) {
      return _released
          ? (status: ExternalStorageStatus.released, label: null)
          : _unavailable;
    }
    if (_locator.selectedDirectory != null) {
      return storageState();
    }
    return _resumeStorage();
  }

  @override
  Future<ExternalStorageState> resumeStorage() => _resumeStorage();

  Future<ExternalStorageState> _resumeStorage() async {
    if (_disposed || _changing || _suspension != null) {
      return _unavailable;
    }
    _beginTransition();
    final generation = ++_generation;
    _clearLocator();
    var committed = false;
    try {
      await _drain();
      if (!_current(generation)) {
        return _unavailable;
      }
      _released = false;
      final saved = await _preferences.load();
      if (!_current(generation)) {
        return _unavailable;
      }
      if (saved == null) {
        return _unconfigured;
      }
      final source = _volumeSource;
      final bound = source == null ? null : await _preferences.loadBound();
      if (!_current(generation) ||
          (source != null && (bound == null || bound.preference != saved))) {
        return _unavailable;
      }
      final resolved = source == null || bound == null
          ? null : await bound.binding.resolve(source);
      if (!_current(generation) || (source != null && resolved == null)) {
        return _unavailable;
      }
      final effective = resolved == null ? saved
          : (path: resolved.selection, isDriveRoot: saved.isDriveRoot);
      // A verified volume does not grant access. The host must separately
      // approve restoration at the current location.
      final path = await _access.restoreSelection(effective);
      if (path == null || !_current(generation) ||
          (resolved != null && !p.equals(path, resolved.selection))) {
        return _unavailable;
      }
      final found = await _locator.select(path, isDriveRoot: saved.isDriveRoot);
      final directory = _locator.selectedDirectory;
      if (!found || directory == null || !_current(generation) ||
          (resolved != null && !p.equals(directory, resolved.books))) {
        return _unavailable;
      }
      _binding = bound?.binding;
      if (!await _access.isSelectionCurrent(directory) ||
          !_current(generation) || !await _volumeMatches(directory) ||
          !_current(generation)) {
        return _unavailable;
      }
      committed = true;
      _manualReleaseRequested = false;
      return (status: ExternalStorageStatus.ready, label: directory);
    } finally {
      _endTransition();
      if (!committed || !_current(generation)) {
        _clearLocator();
      }
      if (!_disposed) {
        _onAvailabilityChanged();
      }
    }
  }

  @override
  Future<bool> isLocallyAvailable(ExternalReaderRequest request) async {
    final generation = _generation;
    final directory = _locator.selectedDirectory;
    final id = _catalogId(request);
    if (!_active(generation) || directory == null || id == null || id <= 0) {
      return false;
    }
    final key = (
      generation: generation,
      directory: directory,
      id: id,
      provider: request.provider,
      catalogId: request.catalogId,
      bookUid: request.bookUid,
      title: request.title,
    );
    final existing = _availabilityInFlight[key];
    if (existing != null) {
      return existing;
    }
    if (_activeChecks >= maxConcurrentAvailabilityChecks) {
      return false;
    }
    _activeChecks++;
    final work = _checkAvailability(key, request);
    _availabilityInFlight[key] = work;
    return work;
  }

  Future<bool> _checkAvailability(
    _AvailabilityKey key,
    ExternalReaderRequest request,
  ) async {
    try {
      if (await _authorizationFailure(
        key.directory, request, key.generation,
      ) != null) {
        return false;
      }
      final result = await _locator.presence(key.id);
      return _active(key.generation) && result == LocalBookPresence.present;
    } on Exception {
      return false;
    } finally {
      // No completed authorization result is cached. New requests revalidate.
      // Entries from an invalidated generation keep their bounded slot until
      // the physical check completes and can never serve a newer selection.
      _availabilityInFlight.remove(key);
      _activeChecks--;
      _signalIdle();
    }
  }

  @override
  Future<ExternalPageDocument> open(ExternalReaderRequest request) async {
    final generation = _generation;
    final directory = _locator.selectedDirectory;
    final id = _catalogId(request);
    if (id == null || id <= 0) {
      throw ExternalReaderOpenFailure(
        ExternalReaderOpenFailureReason.invalidIdentity,
      );
    }
    if (_released) {
      throw ExternalReaderOpenFailure(
        ExternalReaderOpenFailureReason.storageReleased,
      );
    }
    if (_changing || _suspension != null || _activeOpens >= maxConcurrentOpens) {
      throw ExternalReaderOpenFailure(
        ExternalReaderOpenFailureReason.busy,
      );
    }
    if (!_active(generation) || directory == null) {
      throw ExternalReaderOpenFailure(
        ExternalReaderOpenFailureReason.storageUnavailable,
      );
    }
    final trace = TimelineTask()..start('Local reader: open');
    _activeOpens++;
    try {
      return await _openCurrent(request, id, directory, generation, trace);
    } finally {
      trace.finish();
      _activeOpens--;
      _signalIdle();
    }
  }

  Future<ExternalPageDocument> _openCurrent(
    ExternalReaderRequest request,
    int id,
    String directory,
    int generation,
    TimelineTask trace,
  ) async {
    await _requireAuthorization(directory, request, generation);
    if (!_active(generation)) {
      throw ExternalReaderOpenFailure(
        ExternalReaderOpenFailureReason.selectionChanged,
      );
    }
    trace.instant('Locate file');
    final path = await _locator.resolveForOpen(id);
    trace.instant('Recheck access');
    if (!_active(generation)) {
      throw ExternalReaderOpenFailure(
        ExternalReaderOpenFailureReason.selectionChanged,
      );
    }
    if (path == null) {
      throw ExternalReaderOpenFailure(
        ExternalReaderOpenFailureReason.bookUnavailable,
      );
    }
    await _requireAuthorization(directory, request, generation);
    if (!_active(generation)) {
      throw ExternalReaderOpenFailure(
        ExternalReaderOpenFailureReason.selectionChanged,
      );
    }
    trace.instant('Open engine');
    final document = await _openAuthorized(request, path);
    trace.instant('Verify opened source');
    if (!_active(generation)) {
      await _closeRejectedDocument(document, generation);
      throw ExternalReaderOpenFailure(
        ExternalReaderOpenFailureReason.selectionChanged,
      );
    }
    final ExternalReaderOpenFailureReason? failure;
    try {
      failure = await _authorizationFailure(directory, request, generation);
    } catch (_) {
      await _closeRejectedDocument(document, generation);
      rethrow;
    }
    if (failure == null && _active(generation)) return document;
    await _closeRejectedDocument(document, generation);
    throw ExternalReaderOpenFailure(
      failure ?? ExternalReaderOpenFailureReason.selectionChanged,
    );
  }
}
