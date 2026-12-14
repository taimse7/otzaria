import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:otzaria/external_reader/external_page_reader.dart';
import 'package:otzaria/external_reader/external_storage_preferences.dart';
import 'package:otzaria/external_reader/local_volume_binding.dart';
import 'package:otzaria/external_reader/selected_local_book_reader.dart';
import 'package:otzaria/plugins/repository/plugin_registry_repository.dart';

/// Owns one installed host reader and its revocation/drain lifecycle.
/// This is not a plugin-facing factory. In particular, [LocalBookAccessPolicy]
/// and [AuthorizedDocumentOpener] must be supplied by the trusted host.
final class RegisteredLocalBookReader {
  RegisteredLocalBookReader._(
    this._registry,
    this._pluginId,
    this._provider,
    this._reader,
  );

  final ExternalPageReaderRegistry _registry;
  final String _pluginId;
  final String _provider;
  final SelectedLocalBookReader _reader;
  void Function()? _removeRevocation;
  Future<void>? _closing;
  bool _stopping = false;

  bool get isStopping => _stopping;

  /// Register an enabled installation, then try restoring its saved volume.
  /// A missing disk is not a startup failure. Never use a path-only fallback.
  static Future<RegisteredLocalBookReader> attach({
    required ExternalPageReaderRegistry registry,
    required PluginRegistryRepository repository,
    required String pluginId,
    required String provider,
    required LocalVolumeIdentitySource volumeSource,
    required LocalBookAccessPolicy access,
    required AuthorizedDocumentOpener openAuthorized,
    required int? Function(ExternalReaderRequest) catalogId,
    required Future<void> Function() releaseOtherResources,
  }) async {
    final generation = PluginRegistryRepository.fileAccessGenerationForPlugin(pluginId);
    final policy = _InstalledAccessPolicy(repository, pluginId, generation, access);
    if (!await policy.enabled()) {
      throw StateError('External reader installation is not enabled');
    }
    late final SelectedLocalBookReader reader;
    reader = SelectedLocalBookReader(
      preferences: ExternalStoragePreferences(
        repository, pluginId: pluginId, provider: provider,
      ),
      volumeSource: volumeSource,
      access: policy,
      openAuthorized: openAuthorized,
      catalogId: (request) => request.provider == provider ? catalogId(request) : null,
      releaseDocuments: () async {
        // Attempt both drains even if one fails; neither may be silently ignored.
        try {
          await registry.releaseSessions(readerId: pluginId, provider: provider);
        } finally {
          await releaseOtherResources();
        }
      },
      onAvailabilityChanged: () => registry.localAvailabilityChanged(
        readerId: pluginId, provider: provider, reader: reader,
      ),
    );
    final owner = RegisteredLocalBookReader._(registry, pluginId, provider, reader);
    // No asynchronous gap between the final generation check and installing
    // the revocation listener. Register can notify listeners synchronously.
    if (!policy.current) {
      reader.dispose();
      throw StateError('External reader authorization changed');
    }
    owner._removeRevocation = PluginRegistryRepository.onPendingFileAccessRevoked(
      pluginId, owner._revoked,
    );
    var registered = false;
    try {
      registry.register(readerId: pluginId, provider: provider, reader: reader);
      registered = true;
      if (owner.isStopping || !await policy.enabled()) {
        throw StateError('External reader authorization changed');
      }
      await reader.restoreStorageIfNeeded();
      if (owner.isStopping || !await policy.enabled()) {
        throw StateError('External reader authorization changed during restore');
      }
      return owner;
    } catch (_) {
      if (registered || owner.isStopping) {
        await owner.close();
      } else {
        owner._removeRevocation?.call();
        reader.dispose();
      }
      rethrow;
    }
  }

  /// Called by the trusted host after a mount event, never on a polling loop.
  /// The selected reader independently suppresses reconnect after manual release.
  Future<ExternalStorageState> storageConnected() {
    if (_stopping) {
      return Future.value((status: ExternalStorageStatus.unavailable, label: null));
    }
    return _reader.restoreStorageIfNeeded();
  }

  /// Called by the host after confirmed removal of this reader's storage.
  /// No automatic reconnect is attempted until a later mount notification.
  Future<void> storageDisconnected() =>
      _stopping ? close() : _reader.suspendStorage();

  void _revoked() {
    // The synchronous revocation callback must block new work immediately.
    // Keep the failed close future for the host to inspect/await.
    unawaited(close().catchError((Object error, StackTrace stack) {
      debugPrint('External reader shutdown failed: ${error.runtimeType}');
    }));
  }

  /// Unregister immediately, then await all outstanding source operations.
  /// The registry reserves the registration key until all shutdown work drains.
  Future<void> close() {
    final closing = _closing;
    if (closing != null) {
      return closing;
    }
    final completion = Completer<void>();
    _closing = completion.future;
    _stopping = true;
    _removeRevocation?.call();
    _removeRevocation = null;
    // Stop the reader before notifying any registry listeners.
    _reader.dispose();
    unawaited(_finishClose(completion));
    return completion.future;
  }

  Future<void> _finishClose(Completer<void> completion) async {
    try {
      await _registry.retireReader(
        readerId: _pluginId,
        provider: _provider,
        reader: _reader,
        shutdown: _reader.shutdown,
      );
      completion.complete();
    } catch (error, stack) {
      completion.completeError(error, stack);
    }
  }
}

/// Bind all host policy calls to the installation generation. The delegate
/// still owns actual book rights, source identity and native authorization.
final class _InstalledAccessPolicy implements LocalBookAccessPolicy {
  _InstalledAccessPolicy(this._repository, this._pluginId, this._generation, this._delegate);

  final PluginRegistryRepository _repository;
  final String _pluginId;
  final int _generation;
  final LocalBookAccessPolicy _delegate;

  bool get current =>
      PluginRegistryRepository.fileAccessGenerationForPlugin(_pluginId) == _generation;

  Future<bool> enabled() async =>
      current && await _repository.getIsEnabled(_pluginId) && current;

  Future<bool> _check(Future<bool> Function() operation) async =>
      await enabled() && await operation() && await enabled();

  @override
  Future<bool> confirmSelection(String directory) =>
      _check(() => _delegate.confirmSelection(directory));

  @override
  Future<String?> restoreSelection(ExternalStoragePreference preference) async {
    if (!await enabled()) {
      return null;
    }
    final restored = await _delegate.restoreSelection(preference);
    return await enabled() ? restored : null;
  }

  @override
  Future<bool> isSelectionCurrent(String directory) =>
      _check(() => _delegate.isSelectionCurrent(directory));

  @override
  Future<bool> canRead(String directory, ExternalReaderRequest request) =>
      _check(() => _delegate.canRead(directory, request));
}
