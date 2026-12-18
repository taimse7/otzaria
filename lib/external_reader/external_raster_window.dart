import 'dart:async';
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';
import 'package:otzaria/external_reader/external_page_reader.dart';

/// Quantize physical pixel demand to avoid rerendering for every zoom tick.
/// Never request beyond the original session's maximum raster edge.
int externalRasterEdge(ui.Size logicalSize, double devicePixelRatio) {
  final pixels = math.max(logicalSize.width, logicalSize.height) * devicePixelRatio;
  if (!pixels.isFinite || pixels <= 0) return 512;
  return (pixels.clamp(1.0, ExternalPageSession.maxRasterEdge.toDouble()) /
          512).ceil() * 512;
}

/// Return the next two pages in the reading direction and one behind it.
/// The visible range is excluded and the result is always book-bounded.
List<int> externalPrefetchPages(List<int> visible, int count, {required bool forward}) {
  if (visible.isEmpty || count < 1) return const [];
  final first = visible.reduce(math.min);
  final last = visible.reduce(math.max);
  return [
    for (final page in forward
        ? [last + 1, last + 2, first - 1]
        : [first - 1, first - 2, last + 1])
      if (page >= 1 && page <= count) page,
  ];
}

/// A missing page outranks a sharper copy of an already readable page.
enum _RasterPriority {
  reading,
  upgrade,
  prefetch,
  thumbnail;

  bool get isBackground => this == prefetch || this == thumbnail;
}

typedef _RasterJob = ({int page, int edge, _RasterPriority priority});

/// Shared by reader windows in this isolate. Queue windows, not snapshots of
/// their requests: a jump or tab switch supersedes queued work immediately.
final class _RasterScheduler {
  final _waiting = <ExternalRasterWindow>{};
  int _active = 0;
  bool _backgroundBusy = false;

  void schedule(ExternalRasterWindow window) {
    if (window._running) return;
    if (window._nextJob() == null) {
      _waiting.remove(window);
      return;
    }
    _waiting.add(window);
    _dispatch();
  }

  void cancel(ExternalRasterWindow window) => _waiting.remove(window);

  void _dispatch() {
    // At most two decodes, only one speculative. Equal priorities use FIFO.
    while (_active < 2 && _waiting.isNotEmpty) {
      ExternalRasterWindow? selected;
      _RasterJob? best;
      _waiting.removeWhere((window) => window._nextJob() == null);
      for (final window in _waiting) {
        final job = window._nextJob();
        if (job == null) continue;
        if (_backgroundBusy && job.priority.isBackground) continue;
        if (best == null || job.priority.index < best.priority.index) {
          selected = window;
          best = job;
          if (job.priority == _RasterPriority.reading) break;
        }
      }
      if (selected == null || best == null) return;
      _waiting.remove(selected);
      unawaited(_run(selected, best));
    }
  }

  Future<void> _run(ExternalRasterWindow window, _RasterJob job) async {
    final background = job.priority.isBackground;
    if (background) _backgroundBusy = true;
    _active++;
    window._running = true;
    try {
      await window._renderJob(job);
    } finally {
      window._running = false;
      _active--;
      if (background) _backgroundBusy = false;
      if (window._nextJob() != null) _waiting.add(window);
      _dispatch();
    }
  }
}

/// Estimated retained RGBA bytes in one isolate. No image handles are held
/// here. Reading and sidebar limits guide new decodes, never evict live UI.
final class ExternalRasterBudget {
  ExternalRasterBudget({
    this.readingLimit = 96 * 1024 * 1024,
    this.thumbnailLimit = 4 * 1024 * 1024,
    this.prefetchLimit = 24 * 1024 * 1024,
  }) : assert(readingLimit >= 0 && thumbnailLimit >= 0 && prefetchLimit >= 0);

  final int readingLimit;
  final int thumbnailLimit;
  final int prefetchLimit;
  int _reading = 0;
  int _thumbnails = 0;
  int _prefetch = 0;

  int get readingBytes => _reading;
  int get thumbnailBytes => _thumbnails;
  int get prefetchBytes => _prefetch;

  static int _bytes(ui.Image image) => image.width * image.height * 4;
}

/// Three visible rasters and up to three small speculative rasters; speculative
/// work waits for a stable viewport and never starts ahead of visible work.
class ExternalRasterWindow extends ChangeNotifier {
  ExternalRasterWindow(
    this._session, {
    this.onPageMeasured,
    VoidCallback? onFirstFrame,
    ExternalRasterBudget? budget,
  }) : _onFirstFrame = onFirstFrame,
       _budget = budget ?? _sharedBudget;

  VoidCallback? _onFirstFrame;

  bool get awaitingFirstFrame => _onFirstFrame != null && !_closed;

  /// Called after the frame containing the focused reading image.
  void confirmFrame(int page, ui.Image image) {
    if (!awaitingFirstFrame || _wanted.isEmpty || _wanted.keys.first != page ||
        !identical(imageFor(page), image)) return;
    final callback = _onFirstFrame;
    _onFirstFrame = null;
    callback?.call();
  }

  final void Function(int page, ui.Size size)? onPageMeasured;

  static const int maxPages = 3;
  static const int maxPrefetchPages = 3;
  static const int prefetchEdge = 1024;
  static const prefetchDelay = Duration(milliseconds: 120);
  static const int maxThumbnails = 6;
  static const int thumbnailEdge = 192;
  static const int rasterEdge = ExternalPageSession.maxRasterEdge;
  final ExternalPageSession _session;
  final _images = <int, ({ui.Image image, int edge})>{};
  final _failures = <int, int>{};
  Map<int, int> _wanted = const {};
  Map<int, int> _prefetch = const {};
  Timer? _prefetchTimer;
  bool _prefetchReady = false;
  bool _prefetchPaused = false;

  int? _desiredEdge(int page) => _wanted[page] ?? _prefetch[page];
  final _thumbnails = <int, ui.Image>{};
  final _thumbnailFailures = <int>{};
  List<int> _thumbnailWanted = const [];
  static final _scheduler = _RasterScheduler();

  static final _sharedBudget = ExternalRasterBudget();
  final ExternalRasterBudget _budget;
  int _readingBytes = 0;
  int _thumbnailBytes = 0;
  int _prefetchBytes = 0;

  @visibleForTesting
  static int get sharedPrefetchBytes => _sharedBudget.prefetchBytes;

  // Recount the bounded window after each ownership change, including
  // promotion of a speculative image without a new decode.
  void _refreshBudget() {
    var reading = 0;
    var prefetch = 0;
    var thumbnails = 0;
    for (final entry in _images.entries) {
      final bytes = ExternalRasterBudget._bytes(entry.value.image);
      if (_wanted.containsKey(entry.key)) {
        reading += bytes;
      } else {
        prefetch += bytes;
      }
    }
    for (final image in _thumbnails.values) {
      thumbnails += ExternalRasterBudget._bytes(image);
    }
    if (prefetch > 0 &&
        _budget.prefetchBytes - _prefetchBytes + prefetch > _budget.prefetchLimit) {
      _discardPrefetch();
      prefetch = 0;
    }
    _budget._reading += reading - _readingBytes;
    _budget._thumbnails += thumbnails - _thumbnailBytes;
    _budget._prefetch += prefetch - _prefetchBytes;
    _readingBytes = reading;
    _thumbnailBytes = thumbnails;
    _prefetchBytes = prefetch;
  }

  int _readingEdge(int page, int requested) {
    if (page == _wanted.keys.first || requested <= prefetchEdge) return requested;
    final old = _images[page]?.image;
    final retained = _budget.readingBytes -
        (old == null ? 0 : ExternalRasterBudget._bytes(old));
    return retained + requested * requested * 4 > _budget.readingLimit
        ? prefetchEdge
        : requested;
  }

  int _generation = 0;
  bool _running = false;
  bool _closed = false;

  ui.Image? imageFor(int page) => _images[page]?.image;
  bool failed(int page) => _failures[page] == _wanted[page] && wanted(page);
  bool wanted(int page) => _wanted.containsKey(page);

  @visibleForTesting
  int get retainedCount => _images.length;

  @visibleForTesting
  int get retainedPrefetchCount =>
      _images.keys.where((page) => _prefetch.containsKey(page)).length;

  ui.Image? thumbnailFor(int page) => _thumbnails[page];
  bool thumbnailFailed(int page) => _thumbnailFailures.contains(page);

  @visibleForTesting
  int get retainedThumbnailCount => _thumbnails.length;

  /// The pane requests only its visible rows. All work shares the same pump;
  /// a visible reading page always takes precedence over thumbnail work.
  void showThumbnails(List<int> pages) {
    if (_closed) return;
    if (pages.length > maxThumbnails || pages.any((page) => page < 1) ||
        pages.toSet().length != pages.length) {
      throw ArgumentError('Invalid thumbnail window');
    }
    if (listEquals(_thumbnailWanted, pages)) return;
    _thumbnailWanted = List<int>.unmodifiable(pages);
    for (final page in _thumbnails.keys.toList(growable: false)) {
      if (!pages.contains(page)) _thumbnails.remove(page)?.dispose();
    }
    _refreshBudget();
    _thumbnailFailures.removeWhere((page) => !pages.contains(page));
    notifyListeners();
    _scheduler.schedule(this);
  }

  /// The requested edge is a cap, not a promise that the adapter can produce
  /// that much detail. Do not repeatedly request a higher edge if the source
  /// returned fewer pixels. A later larger bucket may still improve quality.
  void show(
    List<int> pages, {
    int? focusPage,
    Map<int, int>? maxEdges,
    Map<int, int> prefetch = const {},
  }) {
    if (_closed) return;
    final next = {
      // Map iteration is render order. Keep the caller's visual order intact.
      if (focusPage != null && pages.contains(focusPage))
        focusPage: maxEdges?[focusPage] ?? rasterEdge,
      for (final page in pages)
        if (page != focusPage) page: maxEdges?[page] ?? rasterEdge,
    };
    if (pages.length > maxPages || next.length != pages.length ||
        next.entries.any((entry) =>
            entry.key < 1 || entry.value < 1 || entry.value > rasterEdge) ||
        prefetch.length > maxPrefetchPages ||
        prefetch.entries.any((entry) => entry.key < 1 ||
            entry.value < 1 || entry.value > prefetchEdge ||
            next.containsKey(entry.key)) ||
        (next.isEmpty && prefetch.isNotEmpty)) {
      throw ArgumentError('Invalid external reader viewport window');
    }
    // Rebuilds, zoom and a different prediction must not immediately
    // refill speculative images discarded under memory pressure.
    if (_prefetchPaused && !setEquals(next.keys.toSet(), _wanted.keys.toSet())) {
      _prefetchPaused = false;
    }
    final predictions = _prefetchPaused ? const <int, int>{} : prefetch;
    if (mapEquals(next, _wanted) &&
        listEquals(next.keys.toList(), _wanted.keys.toList()) &&
        mapEquals(predictions, _prefetch) &&
        listEquals(predictions.keys.toList(), _prefetch.keys.toList())) {
      return;
    }
    final previous = _wanted;
    _wanted = next;
    _prefetch = Map<int, int>.of(predictions);
    _prefetchTimer?.cancel();
    _prefetchTimer = null;
    _prefetchReady = false;

    for (final page in _images.keys.toList(growable: false)) {
      final entry = _images[page]!;
      if (_desiredEdge(page) == null ||
          (!_wanted.containsKey(page) &&
              math.max(entry.image.width, entry.image.height) > prefetchEdge)) {
        _images.remove(page)?.image.dispose();
      }
    }
    _failures.removeWhere((page, edge) =>
        _desiredEdge(page) != edge ||
        (next.containsKey(page) && !previous.containsKey(page)));

    _refreshBudget();
    // An already-prefetched page can become visible without another render.
    // Publish its exact geometry at promotion, not during speculative work.
    for (final page in next.keys) {
      if (!previous.containsKey(page)) {
        final size = _session.measuredPageSize(page);
        if (size != null) onPageMeasured?.call(page, size);
      }
    }
    if (_prefetch.isNotEmpty) {
      _prefetchTimer = Timer(prefetchDelay, () {
        _prefetchTimer = null;
        if (_closed || _session.isClosed) return;
        _prefetchReady = true;
        _scheduler.schedule(this);
      });
    }
    notifyListeners();
    _scheduler.schedule(this);
  }

  _RasterJob? _nextJob() {
    if (_closed || _session.isClosed || _wanted.isEmpty) return null;
    _RasterJob? upgrade;
    for (final entry in _wanted.entries) {
      final image = _images[entry.key];
      final edge = _readingEdge(entry.key, entry.value);
      if ((image?.edge ?? 0) >= edge ||
          _failures[entry.key] == entry.value) continue;
      if (image == null) {
        return (page: entry.key, edge: edge, priority: _RasterPriority.reading);
      }
      upgrade ??= (page: entry.key, edge: edge, priority: _RasterPriority.upgrade);
    }
    if (upgrade != null) return upgrade;
    if (_prefetchReady) {
      for (final entry in _prefetch.entries) {
        if ((_images[entry.key]?.edge ?? 0) < entry.value &&
            _failures[entry.key] != entry.value) {
          return (page: entry.key, edge: entry.value, priority: _RasterPriority.prefetch);
        }
      }
    }
    for (final page in _thumbnailWanted) {
      if (!_thumbnails.containsKey(page) && !_thumbnailFailures.contains(page)) {
        final projected = _budget.thumbnailBytes + thumbnailEdge * thumbnailEdge * 4;
        final edge = projected > _budget.thumbnailLimit ? thumbnailEdge ~/ 2 : thumbnailEdge;
        return (page: page, edge: edge, priority: _RasterPriority.thumbnail);
      }
    }
    return null;
  }

  Future<void> _renderJob(_RasterJob job) async {
    final generation = _generation;
    bool current() => !_closed && !_session.isClosed && generation == _generation;
    bool stillNeeded() => current() && _nextJob() == job;

    final page = job.page;
    final edge = job.edge;
    final thumbnail = job.priority == _RasterPriority.thumbnail;
    final reading = !job.priority.isBackground;
    final requested = _desiredEdge(page);
    try {
      final image = await _session.renderPage(
        page,
        maxEdge: edge,
        stillNeeded: stillNeeded,
        onPageMeasured: thumbnail ? null : (measuredPage, size) {
          if (!_closed && _wanted.containsKey(measuredPage)) {
            onPageMeasured?.call(measuredPage, size);
          }
        },
      );
      if (!current()) {
        image.dispose();
        return;
      }
      if (thumbnail) {
        if (!_thumbnailWanted.contains(page)) {
          image.dispose();
          return;
        }
        _thumbnails.remove(page)?.dispose();
        _thumbnails[page] = image;
      } else if (_desiredEdge(page) == null ||
          (!_wanted.containsKey(page) &&
              math.max(image.width, image.height) > prefetchEdge)) {
        image.dispose();
        return;
      } else {
        final previous = _images[page];
        _images[page] = (image: image, edge: edge);
        previous?.image.dispose();
      }
      _refreshBudget();
      notifyListeners();
    } on ExternalRasterSuperseded {
      // The scheduler reads the latest viewport after this job returns.
      return;
    } catch (_) {
      if (!current()) return;
      if (thumbnail) {
        if (!_thumbnailWanted.contains(page)) return;
        _thumbnailFailures.add(page);
      } else {
        // A speculative failure must not block a newly visible page.
        if (requested == null || _desiredEdge(page) != requested ||
            reading != _wanted.containsKey(page)) return;
        _failures[page] = requested;
      }
      notifyListeners();
    }
  }

  void retry(int page) {
    if (_closed || !failed(page)) return;
    _failures.remove(page);
    notifyListeners();
    _scheduler.schedule(this);
  }

  /// Keep visible pages and the visible thumbnail strip usable. Late
  /// speculative renders are discarded by the existing desired-edge check.
  void trimPrefetch() {
    if (_closed) return;
    _discardPrefetch();
    _refreshBudget();
    _scheduler.schedule(this);
  }

  void _discardPrefetch() {
    _prefetchPaused = true;
    _prefetchTimer?.cancel();
    _prefetchTimer = null;
    _prefetchReady = false;
    for (final page in _prefetch.keys) {
      _images.remove(page)?.image.dispose();
      _failures.remove(page);
    }
    _prefetch = const {};
  }

  /// Drop all demand before notifying listeners. Clearing thumbnails and
  /// pages separately can otherwise start work between the two updates.
  void hide() {
    if (_closed) return;
    _clearWindow();
    notifyListeners();
  }

  void _clearWindow() {
    _generation++;
    _scheduler.cancel(this);
    _onFirstFrame = null;
    _prefetchPaused = false;
    _prefetchReady = false;
    _prefetchTimer?.cancel();
    _prefetchTimer = null;
    _prefetch = const {};
    _wanted = const {};
    for (final entry in _images.values) {
      entry.image.dispose();
    }
    _images.clear();
    _failures.clear();
    _thumbnailWanted = const [];
    for (final image in _thumbnails.values) {
      image.dispose();
    }
    _thumbnails.clear();
    _thumbnailFailures.clear();
    _refreshBudget();
  }

  @override
  void dispose() {
    _closed = true;
    _clearWindow();
    super.dispose();
  }
}
