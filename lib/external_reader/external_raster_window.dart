import 'dart:async';
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';
import 'package:otzaria/external_reader/external_page_reader.dart';

/// A single session's bounded viewport cache. One render at a time, and only
/// the latest requested window is eligible for publication. Old results are
/// disposed immediately; queued work is not accumulated during rapid scrolling.
class ExternalRasterWindow extends ChangeNotifier {
  ExternalRasterWindow(this._session);

  static const int maxPages = 3;
  static const int rasterEdge = ExternalPageSession.maxRasterEdge;
  // Three 2048x2048 RGBA rasters, plus at most one in-flight raster.
  // This is a per-view logical bound, not a process-wide GPU memory guarantee.
  final ExternalPageSession _session;
  final _images = <int, ui.Image>{};
  final _failures = <int>{};
  List<int> _wanted = const [];
  bool _running = false;
  bool _closed = false;

  ui.Image? imageFor(int page) => _images[page];
  bool failed(int page) => _failures.contains(page);
  bool wanted(int page) => _wanted.contains(page);

  @visibleForTesting
  int get retainedCount => _images.length;

  void show(List<int> pages) {
    if (_closed) return;
    final next = pages.toSet().toList(growable: false);
    if (next.length > maxPages || next.any((page) => page < 1)) {
      throw ArgumentError('Invalid external reader viewport window');
    }
    if (listEquals(next, _wanted)) return;
    _wanted = next;
    for (final page in _images.keys.toList(growable: false)) {
      if (!next.contains(page)) _images.remove(page)?.dispose();
    }
    _failures.removeWhere((page) => !next.contains(page));
    notifyListeners();
    if (!_closed && !_running) unawaited(_pump());
  }

  Future<void> _pump() async {
    _running = true;
    try {
      while (!_closed) {
        int? pending;
        for (final page in _wanted) {
          if (!_images.containsKey(page) && !_failures.contains(page)) {
            pending = page;
            break;
          }
        }
        if (pending == null) return;
        final page = pending;
        try {
          final image = await _session.renderPage(page, maxEdge: rasterEdge);
          if (_closed || !_wanted.contains(page)) {
            image.dispose();
          } else {
            _images[page] = image;
            notifyListeners();
          }
        } catch (_) {
          if (!_closed && _wanted.contains(page)) {
            _failures.add(page);
            notifyListeners();
          }
        }
      }
    } finally {
      _running = false;
    }
  }

  void retry(int page) {
    if (_closed || !_wanted.contains(page) || !_failures.remove(page)) return;
    notifyListeners();
    if (!_closed && !_running) unawaited(_pump());
  }

  @override
  void dispose() {
    _closed = true;
    _wanted = const [];
    for (final image in _images.values) {
      image.dispose();
    }
    _images.clear();
    _failures.clear();
    super.dispose();
  }
}
