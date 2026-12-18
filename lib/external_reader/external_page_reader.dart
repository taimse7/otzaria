import 'dart:async';
import 'dart:collection';
import 'dart:developer' show TimelineTask;
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';

import 'package:otzaria/models/books.dart';
import 'package:otzaria/printing/direct_print_source.dart';
import 'package:otzaria/printing/pdf_export_cancellation.dart';
import 'package:otzaria/plugins/models/plugin_book_identity.dart';

/// Logical page metrics are bounded before layout arithmetic.
bool validExternalPageSize(ui.Size size) =>
    size.width.isFinite &&
    size.height.isFinite &&
    size.width >= 1 &&
    size.height >= 1 &&
    size.width <= 1000000 &&
    size.height <= 1000000;

/// Immutable snapshot. Reader callbacks use page numbers, layout uses indices.
final class ExternalEstimatedPageSizes extends ListBase<ui.Size> {
  ExternalEstimatedPageSizes._(this._count, this.estimate, this.overrides);

  final int _count;
  final ui.Size estimate;
  final Map<int, ui.Size> overrides;

  ExternalEstimatedPageSizes refined(Map<int, ui.Size> pages) {
    final next = Map<int, ui.Size>.of(overrides);
    for (final entry in pages.entries) {
      final index = RangeError.checkValidIndex(entry.key - 1, this);
      if (!validExternalPageSize(entry.value)) {
        throw const FormatException('Invalid measured page dimensions');
      }
      if (entry.value == estimate) {
        next.remove(index);
      } else {
        next[index] = entry.value;
      }
    }
    return ExternalEstimatedPageSizes._(
      length, estimate, UnmodifiableMapView(next),
    );
  }

  @override
  int get length => _count;

  @override
  set length(int value) => throw UnsupportedError('Read-only page sizes');

  @override
  ui.Size operator [](int index) {
    RangeError.checkValidIndex(index, this);
    return overrides[index] ?? estimate;
  }

  @override
  void operator []=(int index, ui.Size value) =>
      throw UnsupportedError('Read-only page sizes');
}

/// Catalog identity only. Neither a filesystem path nor an authorization token.
class ExternalReaderRequest {
  final String provider;
  final String catalogId;
  final String bookUid;
  final String title;

  ExternalReaderRequest({
    required this.provider,
    required this.catalogId,
    required this.bookUid,
    required this.title,
  }) {
    if (!const {'otzar', 'hebrewbooks'}.contains(provider) ||
        catalogId.trim().isEmpty ||
        bookUid.trim().isEmpty ||
        title.trim().isEmpty) {
      throw const FormatException('Invalid external reader identity');
    }
  }

  factory ExternalReaderRequest.fromBook(ExternalLibraryBook book) {
    final external = PluginBookIdentity.externalOf(book);
    if (external == null || book.link.isEmpty) {
      throw const FormatException('Book has no supported external identity');
    }
    return ExternalReaderRequest(
      provider: external.provider,
      catalogId: external.id.toString(),
      bookUid: PluginBookIdentity.uidOf(book),
      title: book.title,
    );
  }

  factory ExternalReaderRequest.fromJson(Map<String, dynamic> json) =>
      ExternalReaderRequest(
        provider: json['provider'] as String,
        catalogId: json['catalogId'] as String,
        bookUid: json['bookUid'] as String,
        title: json['title'] as String,
      );

  Map<String, dynamic> toJson() => {
    'provider': provider,
    'catalogId': catalogId,
    'bookUid': bookUid,
    'title': title,
  };
}

/// Trusted host adapter, not a JavaScript API. Implementations must independently
/// authorize every open (including restored tabs), resolve the catalog identity
/// and open the original source read-only. No intermediate document is required.
abstract interface class ExternalPageReader {
  Future<ExternalPageDocument> open(ExternalReaderRequest request);
}

/// Stable, path-free failure categories from trusted host adapters.
enum ExternalReaderOpenFailureReason {
  storageUnavailable,
  storageReleased,
  accessDenied,
  bookUnavailable,
  invalidIdentity,
  busy,
  selectionChanged,
}

/// Preserve the StateError contract for callers of the existing adapter.
final class ExternalReaderOpenFailure extends StateError {
  ExternalReaderOpenFailure(this.reason) : super(reason.name);

  final ExternalReaderOpenFailureReason reason;
}

/// Optional capability for trusted host readers backed by local storage.
/// Availability is a UI hint only, never a grant or a successful open.
/// Implementations must check the current configuration and authorization,
/// use bounded lookup, and revalidate independently in [ExternalPageReader.open].
abstract interface class ExternalLocalPageReader implements ExternalPageReader {
  Future<bool> isLocallyAvailable(ExternalReaderRequest request);
}

/// Ready means a selected location is reachable, not that each document
/// is authorized or readable.
enum ExternalStorageStatus { unconfigured, unavailable, ready, released }

typedef ExternalStorageState = ({
  ExternalStorageStatus status,
  String? label,
});

/// Optional settings capability for a trusted native reader only.
/// A selection is a read-only preference, not a plugin filesystem grant.
/// Implementations own persistence, restore, authorization and serialization
/// across windows. Reject stale operations after revocation and notify the
/// registry when availability changes.
abstract interface class ExternalStoragePageReader
    implements ExternalLocalPageReader {
  Future<ExternalStorageState> storageState();
  Future<ExternalStorageState> selectStorage(
    String absolutePath, {
    required bool isDriveRoot,
  });
  Future<ExternalStorageState> clearStorage();
}

/// Optional safe-release capability. Release does not erase the preference
/// or eject a system volume. Resume must verify the saved volume identity.
abstract interface class ExternalDetachableStorageReader
    implements ExternalStoragePageReader {
  Future<ExternalStorageState> releaseStorage();
  Future<ExternalStorageState> resumeStorage();
}

/// One document per session. Page numbers are 1-based. Returned images belong
/// to the caller; the adapter must bound rasterization before allocating memory.
abstract interface class ExternalPageDocument {
  int get pageCount;

  /// Original page dimensions, available after open without rasterizing pages.
  ui.Size pageSize(int pageNumber);
  Future<ui.Image> renderPage(int pageNumber, {required int maxEdge});
  Future<void> close();
}

/// Trusted, optional export capability. The caller owns the staging file.
abstract interface class ExternalPrintablePageDocument implements ExternalPageDocument {
  Future<void> writePdfRange({
    required int startPage,
    required int endPage,
    required DirectPrintQuality quality,
    required String outputPath,
    required PdfExportCancellationToken cancellation,
  });
}

/// Optional geometry capability for native documents whose exact dimensions
/// require reading an individual page. The estimate is for layout only.
abstract interface class ExternalLazyPageDocument implements ExternalPageDocument {
  ui.Size get estimatedPageSize;
  Future<ui.Size> measurePage(int pageNumber);
}

/// Admission state for a reader registration, not storage authorization.
enum ExternalReaderAdmission { available, unavailable, draining, closeFailed }

/// Optional synchronous host lifecycle capability. This gate covers work
/// outside viewer sessions, including selection changes and rejected opens.
/// Notify the registry when admission changes. It never grants book access.
abstract interface class ExternalReaderAdmissionSource implements ExternalPageReader {
  ExternalReaderAdmission get sessionAdmission;
}

/// Host-only registration. A restored tab does not install or authorize a reader.
class ExternalPageReaderRegistry extends ChangeNotifier {
  ExternalPageReaderRegistry();

  static final instance = ExternalPageReaderRegistry();

  final _readers =
      <(String, String), ({ExternalPageReader reader, Object token})>{};

  // All windows share the host registry. Track ownership by reader/provider,
  // including sessions whose tabs have been removed but close is still pending.
  final _sessions = <(String, String), Set<ExternalPageSession>>{};
  final _releases = <(String, String), Future<void>>{};
  final _retirements = <(String, String), Future<void>>{};

  final _failedRetirements = <(String, String)>{};

  ExternalReaderAdmission admission(String readerId, String provider) {
    final key = (readerId, provider);
    if (_releases.containsKey(key)) return ExternalReaderAdmission.draining;
    if (_failedRetirements.contains(key) ||
        (_sessions[key]?.any((session) => session._closeFailed) ?? false)) {
      return ExternalReaderAdmission.closeFailed;
    }
    if (_retirements.containsKey(key)) return ExternalReaderAdmission.draining;
    final reader = _readers[key]?.reader;
    if (reader == null) return ExternalReaderAdmission.unavailable;
    if (reader is ExternalReaderAdmissionSource) return reader.sessionAdmission;
    return ExternalReaderAdmission.available;
  }

  bool _isBlocked((String, String) key) =>
      admission(key.$1, key.$2) != ExternalReaderAdmission.available;

  // Async drain/close completion can outlive a consumer of the registry.
  void _notifyAdmissionChanged() {
    if (hasListeners) notifyListeners();
  }

  void register({
    required String readerId,
    required String provider,
    required ExternalPageReader reader,
  }) {
    if (readerId.trim().isEmpty ||
        !const {'otzar', 'hebrewbooks'}.contains(provider)) {
      throw ArgumentError('Invalid reader registration');
    }
    final key = (readerId, provider);
    if (_readers.containsKey(key) || _releases.containsKey(key) ||
        _retirements.containsKey(key) ||
        (_sessions[key]?.isNotEmpty ?? false)) {
      throw StateError('Reader is already registered or still draining');
    }
    _readers[key] = (reader: reader, token: Object());
    notifyListeners();
  }

  void unregister({
    required String readerId,
    required String provider,
    required ExternalPageReader reader,
  }) {
    final key = (readerId, provider);
    if (identical(_readers[key]?.reader, reader)) {
      _readers.remove(key);
      notifyListeners();
    }
  }

  /// Retire one registration without allowing a replacement to race its
  /// shutdown. Failed shutdown reserves the key until process restart or an
  /// explicit recovery mechanism can prove native ownership was released.
  Future<void> retireReader({
    required String readerId,
    required String provider,
    required ExternalPageReader reader,
    required Future<void> Function() shutdown,
  }) {
    final key = (readerId, provider);
    if (!identical(_readers[key]?.reader, reader)) {
      return Future<void>.error(StateError('Reader no longer owns registration'));
    }
    final completion = Completer<void>();
    _retirements[key] = completion.future;
    unregister(readerId: readerId, provider: provider, reader: reader);
    unawaited(_finishRetirement(key, shutdown, completion));
    return completion.future;
  }

  Future<void> _finishRetirement(
    (String, String) key,
    Future<void> Function() shutdown,
    Completer<void> completion,
  ) async {
    try {
      await shutdown();
      _retirements.remove(key);
      completion.complete();
    } catch (error, stack) {
      _failedRetirements.add(key);
      completion.completeError(error, stack);
    } finally {
      _notifyAdmissionChanged();
    }
  }

  /// Trusted host notification when selected storage or authorization changes.
  /// Invalidate pending hints as well as notifying visible consumers.
  void localAvailabilityChanged({
    required String readerId,
    required String provider,
    required ExternalLocalPageReader reader,
  }) {
    final key = (readerId, provider);
    if (!identical(_readers[key]?.reader, reader)) return;
    _readers[key] = (reader: reader, token: Object());
    notifyListeners();
  }

  /// Settings are opt-in and scoped to a host registration whose reader ID
  /// equals the owning installed plugin ID.
  List<String> storageProviders(String pluginId) => List<String>.unmodifiable([
    for (final entry in _readers.entries)
      if (entry.key.$1 == pluginId && entry.value.reader is ExternalStoragePageReader)
        entry.key.$2,
  ]);

  /// Opaque snapshot for a pending host settings operation. A changed
  /// registration or availability invalidates the snapshot.
  Object? storageRevision(String pluginId, String provider) =>
      _readers[(pluginId, provider)]?.token;

  ExternalStoragePageReader? storageReader(String pluginId, String provider) {
    final reader = _readers[(pluginId, provider)]?.reader;
    return reader is ExternalStoragePageReader ? reader : null;
  }

  /// Only enumerate registered local capabilities for the selected provider.
  /// No paths, filesystem traversal, or plugin-defined input is accepted.
  List<String> localReaderIds(String provider) => List<String>.unmodifiable([
    for (final entry in _readers.entries)
      if (entry.key.$2 == provider && entry.value.reader is ExternalLocalPageReader)
        entry.key.$1,
  ]);

  /// Do not publish a result from a removed or replaced registration, even
  /// when the very same reader instance has been registered again.
  Future<bool> isLocallyAvailable(
    String readerId,
    ExternalReaderRequest request,
  ) async {
    final key = (readerId, request.provider);
    final registration = _readers[key];
    final reader = registration?.reader;
    if (registration == null || reader is! ExternalLocalPageReader ||
        _isBlocked(key)) {
      return false;
    }
    try {
      final available = await reader.isLocallyAvailable(request);
      return available && !_isBlocked(key) &&
          identical(_readers[key]?.token, registration.token);
    } on Exception {
      return false;
    }
  }

  ExternalPageSession? createSession(
    String readerId,
    ExternalReaderRequest request,
  ) {
    final key = (readerId, request.provider);
    final reader = _readers[key]?.reader;
    if (reader == null || _isBlocked(key)) {
      return null;
    }
    final session = ExternalPageSession._tracked(
      reader,
      request,
      (closed) {
        final sessions = _sessions[key];
        sessions?.remove(closed);
        if (sessions != null && sessions.isEmpty) {
          _sessions.remove(key);
        }
      },
      _notifyAdmissionChanged,
    );
    (_sessions[key] ??= <ExternalPageSession>{}).add(session);
    return session;
  }

  /// Host-only drain, called while the corresponding reader blocks new opens.
  /// Close all affected sessions, including in-flight and hidden tabs. A
  /// failed close remains tracked and prevents a false safe-release result.
  /// The host must separately drain resources not owned by these sessions.
  Future<void> releaseSessions({
    required String readerId,
    required String provider,
  }) {
    final key = (readerId, provider);
    final existing = _releases[key];
    if (existing != null) {
      return existing;
    }
    final completion = Completer<void>();
    _releases[key] = completion.future;
    final registration = _readers[key];
    if (registration != null) {
      _readers[key] = (reader: registration.reader, token: Object());
    }
    unawaited(_releaseSessions(key, completion));
    return completion.future;
  }

  Future<void> _releaseSessions(
    (String, String) key,
    Completer<void> completion,
  ) async {
    try {
      final sessions = _sessions[key]?.toList(growable: false) ?? [];
      final closes = [
        for (final session in sessions) session.close(),
      ];
      // Sessions are marked closed synchronously. Existing views can clear
      // rasters and present retry without deleting their tab or history.
      if (sessions.isNotEmpty || _readers.containsKey(key)) {
        notifyListeners();
      }
      await Future.wait<void>(closes);
      completion.complete();
    } catch (error, stack) {
      completion.completeError(error, stack);
    } finally {
      _releases.remove(key);
      _notifyAdmissionChanged();
    }
  }
}

/// Lazy, single-document session. No cache, no whole-book render and no PDF
/// conversion. Only one render can be in flight; closing waits for that render
/// and disposes any result that has not been delivered.
class ExternalPageSession {
  ExternalPageSession(this._reader, this.request)
      : _onClosed = null,
        _onCloseFailed = null;

  ExternalPageSession._tracked(
    this._reader, this.request, this._onClosed, this._onCloseFailed,
  );

  static const int maxRasterEdge = 2048;
  static const int maxPageCount = 100000;
  final ExternalPageReader _reader;
  final ExternalReaderRequest request;
  final void Function(ExternalPageSession)? _onClosed;
  final VoidCallback? _onCloseFailed;
  Future<ExternalPageDocument>? _opening;
  int? _pageCount;
  Future<ui.Image>? _rendering;
  Future<void>? _printOperation;
  bool _supportsPrinting = false;
  bool get supportsPrinting => !_closed && _supportsPrinting;
  Future<void>? _closing;
  final _measured = <int, ui.Size>{};
  bool _closed = false;
  bool _closeFailed = false;
  bool get isClosed => _closed;

  /// Exact geometry of a previously measured lazy page; no source access.
  ui.Size? measuredPageSize(int page) => _closed ? null : _measured[page];

  Future<ExternalPageDocument> _open() async {
    if (_closed) throw StateError('Reader session is closed');
    // Keep the raw open future so close retains ownership even if metadata fails.
    final document = await (_opening ??= Future<ExternalPageDocument>.sync(
      () => _reader.open(request),
    ));
    if (_closed) throw StateError('Reader session is closed');
    if (_pageCount == null) {
      final count = document.pageCount;
      if (count < 1 || count > maxPageCount) {
        throw const FormatException('Unsupported external page count');
      }
      _pageCount = count;
      _supportsPrinting = document is ExternalPrintablePageDocument;
    }
    return document;
  }

  Future<int> pageCount() async {
    await _open();
    if (_closed) throw StateError('Reader session is closed');
    return _pageCount!;
  }

  /// Lazy sources supply an initial layout without reading every page.
  /// Existing eager sources preserve the exact original behavior.
  Future<List<ui.Size>> initialPageSizes() async {
    final document = await _open();
    if (_closed) {
      throw StateError('Reader session is closed');
    }
    if (document is! ExternalLazyPageDocument) {
      return _readPageSizes(document);
    }
    final count = _pageCount!;
    final estimate = document.estimatedPageSize;
    if (!validExternalPageSize(estimate)) {
      throw const FormatException('Invalid external page layout estimate');
    }
    return ExternalEstimatedPageSizes._(count, estimate, const {});
  }

  Future<List<ui.Size>> pageSizes() async {
    final document = await _open();
    if (_closed) throw StateError('Reader session is closed');
    if (document is ExternalLazyPageDocument) {
      throw StateError('Lazy document requires viewport geometry');
    }
    return _readPageSizes(document);
  }

  List<ui.Size> _readPageSizes(ExternalPageDocument document) {
    return UnmodifiableListView<ui.Size>(
      List<ui.Size>.generate(_pageCount!, (index) {
        final size = document.pageSize(index + 1);
        if (!validExternalPageSize(size)) {
          throw const FormatException('Invalid external page dimensions');
        }
        return size;
      }, growable: false),
    );
  }

  bool _firstRasterPending = true;

  Future<ui.Image> renderPage(
    int pageNumber, {
    int maxEdge = maxRasterEdge,
    void Function(int page, ui.Size size)? onPageMeasured,
    bool Function()? stillNeeded,
  }) async {
    if (_closed) throw StateError('Reader session is closed');
    if (_rendering != null || _printOperation != null) {
      throw StateError('Reader operation already in flight');
    }
    if (pageNumber < 1 || maxEdge < 1 || maxEdge > maxRasterEdge) {
      throw ArgumentError('Invalid page or raster bound');
    }
    final trace = _firstRasterPending ? TimelineTask() : null;
    trace?.start('Local reader: first raster');
    final work = _render(pageNumber, maxEdge, onPageMeasured, stillNeeded, trace);
    _rendering = work;
    try {
      final image = await work;
      _firstRasterPending = false;
      return image;
    } finally {
      trace?.finish();
      _rendering = null;
    }
  }

  Future<ui.Image> _render(
    int pageNumber,
    int maxEdge,
    void Function(int page, ui.Size size)? onPageMeasured,
    bool Function()? stillNeeded,
    TimelineTask? trace,
  ) async {
    void checkDemand() {
      if (_closed) throw StateError('Reader session is closed');
      if (stillNeeded != null && !stillNeeded()) {
        throw const ExternalRasterSuperseded();
      }
    }

    final document = await _open();
    checkDemand();
    final count = _pageCount!;
    if (pageNumber > count) {
      throw RangeError.range(pageNumber, 1, count);
    }
    if (document is ExternalLazyPageDocument) {
      final size = _measured[pageNumber] ?? await document.measurePage(pageNumber);
      if (_closed) {
        throw StateError('Reader session is closed');
      }
      if (!validExternalPageSize(size)) {
        throw const FormatException('Invalid external page dimensions');
      }
      _measured[pageNumber] = size;
      // Keep valid metrics even when navigation supersedes this decode.
      checkDemand();
      onPageMeasured?.call(pageNumber, size);
      checkDemand();
    }
    trace?.instant('Render page');
    final image = await document.renderPage(pageNumber, maxEdge: maxEdge);
    if (_closed || image.width > maxEdge || image.height > maxEdge) {
      image.dispose();
      throw StateError('Render cancelled or exceeded raster bound');
    }
    return image;
  }

  /// Run one operation on a dedicated, registry-tracked print session.
  Future<T> withPrintDocument<T>(
    Future<T> Function(ExternalPrintablePageDocument) operation,
  ) async {
    if (_closed || _rendering != null || _printOperation != null) {
      throw StateError('Print session is not available');
    }
    final drained = Completer<void>();
    _printOperation = drained.future;
    try {
      final document = await _open();
      if (_closed || document is! ExternalPrintablePageDocument) {
        throw StateError('External document does not support printing');
      }
      final result = await operation(document);
      if (_closed) throw StateError('Print session was closed');
      return result;
    } finally {
      _printOperation = null;
      drained.complete();
    }
  }

  Future<void> close() {
    _closed = true;
    _measured.clear();
    return _closing ??= _close().then<void>((_) {
      _onClosed?.call(this);
    }, onError: (Object error, StackTrace stack) {
      _closeFailed = true;
      _onCloseFailed?.call();
      Error.throwWithStackTrace(error, stack);
    });
  }

  Future<void> _close() async {
    await _printOperation;
    final rendering = _rendering;
    if (rendering != null) {
      try {
        await rendering;
      } catch (_) {
        // The render caller receives the error; closing must still proceed.
      }
    }
    final opening = _opening;
    if (opening == null) return;
    final ExternalPageDocument document;
    try {
      document = await opening;
    } catch (_) {
      // A failed open has not transferred document ownership to this session.
      return;
    }
    await document.close();
  }
}

/// The viewport changed before the native raster operation started.
final class ExternalRasterSuperseded implements Exception {
  const ExternalRasterSuperseded();
}
