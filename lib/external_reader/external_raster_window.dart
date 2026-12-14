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
  static const int rasterEdge = ExternalPageSession.maxRasterEdge;
  final ExternalPageSession _session;
  final _images = <int, ({ui.Image image, int edge})>{};
  final _failures = <int, int>{};
  Map<int, int> _wanted = const {};
  bool _running = false;
  bool _closed = false;

  ui.Image? imageFor(int page) => _images[page]?.image;
  bool failed(int page) => _failures[page] == _wanted[page] && wanted(page);
  bool wanted(int page) => _wanted.containsKey(page);

  @visibleForTesting
  int get retainedCount => _images.length;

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
        if (pending == null) return;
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
    super.dispose();
  }
}
