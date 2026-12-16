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

/// A single session's bounded viewport cache. One render at a time, at most
/// three retained rasters. Upgrades replace a lower-resolution image only
/// after the new one arrives. Stale work cannot publish to an evicted page.
class ExternalRasterWindow extends ChangeNotifier {
  ExternalRasterWindow(this._session, {this.onPageMeasured});

  final void Function(int page, ui.Size size)? onPageMeasured;

  static const int maxPages = 3;
  static const int maxThumbnails = 6;
  static const int thumbnailEdge = 192;
  static const int rasterEdge = ExternalPageSession.maxRasterEdge;
  final ExternalPageSession _session;
  final _images = <int, ({ui.Image image, int edge})>{};
  final _failures = <int, int>{};
  Map<int, int> _wanted = const {};
  final _thumbnails = <int, ui.Image>{};
  final _thumbnailFailures = <int>{};
  List<int> _thumbnailWanted = const [];
  bool _running = false;
  bool _closed = false;

  ui.Image? imageFor(int page) => _images[page]?.image;
  bool failed(int page) => _failures[page] == _wanted[page] && wanted(page);
  bool wanted(int page) => _wanted.containsKey(page);

  @visibleForTesting
  int get retainedCount => _images.length;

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
    _thumbnailFailures.removeWhere((page) => !pages.contains(page));
    notifyListeners();
    if (!_closed && !_running) unawaited(_pump());
  }

  /// The requested edge is a cap, not a promise that the adapter can produce
  /// that much detail. Do not repeatedly request a higher edge if the source
  /// returned fewer pixels. A later larger bucket may still improve quality.
  void show(List<int> pages, {Map<int, int>? maxEdges}) {
    if (_closed) return;
    final next = {
      for (final page in pages) page: maxEdges?[page] ?? rasterEdge,
    };
    if (next.length > maxPages ||
        next.entries.any((entry) =>
            entry.key < 1 || entry.value < 1 || entry.value > rasterEdge)) {
      throw ArgumentError('Invalid external reader viewport window');
    }
    if (mapEquals(next, _wanted)) return;
    _wanted = next;
    for (final page in _images.keys.toList(growable: false)) {
      if (!next.containsKey(page)) _images.remove(page)?.image.dispose();
    }
    _failures.removeWhere((page, edge) => next[page] != edge);
    notifyListeners();
    if (!_closed && !_running) unawaited(_pump());
  }

  Future<void> _pump() async {
    _running = true;
    try {
      while (!_closed) {
        MapEntry<int, int>? pending;
        for (final entry in _wanted.entries) {
          if ((_images[entry.key]?.edge ?? 0) >= entry.value ||
              _failures[entry.key] == entry.value) {
            continue;
          }
          pending ??= entry;
          if (!_images.containsKey(entry.key)) {
            pending = entry;
            break;
          }
        }
        if (pending == null) {
          int? thumbnail;
          for (final page in _thumbnailWanted) {
            if (!_thumbnails.containsKey(page) && !_thumbnailFailures.contains(page)) {
              thumbnail = page;
              break;
            }
          }
          if (thumbnail == null) return;
          await _renderThumbnail(thumbnail);
          continue;
        }
        final page = pending.key;
        final edge = pending.value;
        try {
          final image = await _session.renderPage(
            page,
            maxEdge: edge,
            onPageMeasured: (measuredPage, size) {
              if (!_closed && _wanted.containsKey(measuredPage)) {
                onPageMeasured?.call(measuredPage, size);
              }
            },
          );
          if (_closed || !_wanted.containsKey(page)) {
            image.dispose();
          } else {
            final previous = _images[page];
            _images[page] = (image: image, edge: edge);
            previous?.image.dispose();
            notifyListeners();
          }
        } catch (_) {
          if (!_closed && _wanted[page] == edge) {
            _failures[page] = edge;
            notifyListeners();
          }
        }
      }
    } finally {
      _running = false;
    }
  }

  Future<void> _renderThumbnail(int page) async {
    try {
      final image = await _session.renderPage(page, maxEdge: thumbnailEdge);
      if (_closed || !_thumbnailWanted.contains(page)) {
        image.dispose();
        return;
      }
      _thumbnails.remove(page)?.dispose();
      _thumbnails[page] = image;
      notifyListeners();
    } catch (_) {
      if (!_closed && _thumbnailWanted.contains(page)) {
        _thumbnailFailures.add(page);
        notifyListeners();
      }
    }
  }

  void retry(int page) {
    if (_closed || !failed(page)) return;
    _failures.remove(page);
    notifyListeners();
    if (!_closed && !_running) unawaited(_pump());
  }

  @override
  void dispose() {
    _closed = true;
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
    super.dispose();
  }
}
