import 'dart:ui' as ui;
import 'dart:math' as math;

import 'package:flutter/gestures.dart' show PointerDeviceKind;

import 'package:flutter/material.dart';
import 'package:flutter/foundation.dart' show listEquals;
import 'package:otzaria/external_reader/external_reader_layout.dart';
import 'package:otzaria/external_reader/external_raster_window.dart';
import 'package:otzaria/widgets/feedback/loading_indicator.dart';
import 'package:otzaria/widgets/controls/action_buttons.dart';

/// A raster is owned by the window; RawImage holds its own rendering handle.
class ExternalRasterPage extends StatelessWidget {
  const ExternalRasterPage({
    super.key,
    required this.window,
    required this.page,
  });

  final ExternalRasterWindow window;
  final int page;

  @override
  Widget build(BuildContext context) => AnimatedBuilder(
    animation: window,
    builder: (context, _) {
      final image = window.imageFor(page);
      if (image != null) return RawImage(image: image, fit: BoxFit.contain);
      if (window.failed(page)) {
        return Center(
          child: ActionButton.ghost(
            text: 'נסה שוב',
            tooltip: 'לא ניתן להציג את העמוד',
            onPressed: () => window.retry(page),
          ),
        );
      }
      return window.wanted(page)
          ? const LoadingIndicator()
          : const SizedBox.expand();
    },
  );
}

class ExternalContinuousView extends StatefulWidget {
  const ExternalContinuousView({
    super.key,
    required this.sizes,
    required this.window,
    required this.page,
    required this.zoom,
    required this.fitWidth,
    required this.onPageChanged,
    required this.active,
    this.handMode = false,
    this.initialAnchor,
    this.onAnchorChanged,
  });

  final List<ui.Size> sizes;
  final ExternalRasterWindow window;
  final int page;
  final double zoom;
  final bool fitWidth;
  final ValueChanged<int> onPageChanged;
  final bool active;
  final bool handMode;
  final ({int page, double fraction})? initialAnchor;
  final ValueChanged<({int page, double fraction})>? onAnchorChanged;

  @override
  State<ExternalContinuousView> createState() => _ExternalContinuousViewState();
}

class _ExternalContinuousViewState extends State<ExternalContinuousView> {
  final _vertical = ScrollController(keepScrollOffset: false);
  final _horizontal = ScrollController(keepScrollOffset: false);
  ExternalContinuousLayout? _layout;
  List<int> _visiblePages = const [];
  bool _scheduled = false;
  int? _jumpTo;
  ({int page, double fraction})? _anchor;
  double? _horizontalFraction;
  double _pixelRatio = 1.0;
  int? _lastReadingPage;
  bool _forward = true;

  @override
  void initState() {
    super.initState();
    _anchor = widget.initialAnchor;
    if (_anchor == null) _jumpTo = widget.page;
    _vertical.addListener(_scheduleSync);
  }

  @override
  void didUpdateWidget(covariant ExternalContinuousView oldWidget) {
    super.didUpdateWidget(oldWidget);
    final layout = _layout;
    if (widget.page != oldWidget.page &&
        (layout == null ||
            !_vertical.hasClients ||
            layout.readingPageAt(_vertical.offset) != widget.page)) {
      _jumpTo = widget.page;
      _anchor = null;
    }
    if (widget.sizes != oldWidget.sizes) {
      // Geometry refinements for the same document preserve the viewport
      // anchor. An explicit navigation request still takes precedence.
      if (widget.sizes.length == oldWidget.sizes.length) {
        if (_jumpTo == null && _anchor == null && layout != null &&
            _vertical.hasClients && _vertical.position.hasContentDimensions) {
          _anchor = layout.anchorAt(_vertical.offset);
        }
      } else {
        _anchor = null;
        _jumpTo = widget.page;
      }
      _layout = null;
    }
    _scheduleSync();
  }

  void _scheduleSync() {
    if (_scheduled) return;
    _scheduled = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _scheduled = false;
      if (!mounted || !_vertical.hasClients || !widget.active) return;
      final layout = _layout;
      if (layout == null) return;
      final target = _jumpTo;
      final anchor = _anchor;
      _jumpTo = null;
      _anchor = null;
      if (target != null || anchor != null) {
        final position = _vertical.position;
        final offset = target != null
            ? layout.offsetFor(target)
            : layout.offsetForAnchor(anchor!);
        _vertical.jumpTo(
          offset.clamp(position.minScrollExtent, position.maxScrollExtent),
        );
      }
      final horizontalFraction = _horizontalFraction;
      _horizontalFraction = null;
      if (horizontalFraction != null && _horizontal.hasClients) {
        _horizontal.jumpTo(
          _horizontal.position.maxScrollExtent * horizontalFraction,
        );
      }
      final offset = _vertical.offset.clamp(0.0, layout.totalExtent);
      final page = layout.readingPageAt(offset);
      widget.onAnchorChanged?.call(layout.anchorAt(offset));
      final visible = layout.visiblePages(offset);
      if (!listEquals(visible, _visiblePages)) {
        setState(() => _visiblePages = visible);
      }
      final previousPage = _lastReadingPage;
      if (previousPage != null && previousPage != page) {
        _forward = page > previousPage;
      }
      _lastReadingPage = page;
      widget.window.show(
        visible,
        maxEdges: {
          for (final page in visible)
            page: externalRasterEdge(layout.pageRect(page - 1).size, _pixelRatio),
        },
        prefetch: {
          for (final candidate in externalPrefetchPages(
              visible, layout.count, forward: _forward))
            candidate: math.min(ExternalRasterWindow.prefetchEdge,
                externalRasterEdge(layout.pageRect(candidate - 1).size, _pixelRatio)),
        },
      );
      if (widget.page != page) widget.onPageChanged(page);
    });
    WidgetsBinding.instance.ensureVisualUpdate();
  }

  @override
  void dispose() {
    _vertical.removeListener(_scheduleSync);
    _vertical.dispose();
    _horizontal.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => LayoutBuilder(
    builder: (context, constraints) {
      final size = constraints.biggest;
      if (!size.isFinite || size.isEmpty) return const SizedBox.shrink();
      final pixelRatio = MediaQuery.devicePixelRatioOf(context);
      if (_pixelRatio != pixelRatio) {
        _pixelRatio = pixelRatio;
        _scheduleSync();
      }
      final previous = _layout;
      if (previous == null ||
          previous.viewport != size ||
          previous.zoom != widget.zoom ||
          previous.fitWidth != widget.fitWidth ||
          previous.count != widget.sizes.length) {
        final max = _horizontal.hasClients &&
                _horizontal.position.hasContentDimensions
            ? _horizontal.position.maxScrollExtent
            : 0.0;
        _horizontalFraction = max > 0
            ? (_horizontal.offset / max).clamp(0.0, 1.0)
            : 0.5;
        if (_jumpTo == null &&
            _anchor == null &&
            previous != null &&
            _vertical.hasClients &&
            _vertical.position.hasContentDimensions) {
          _anchor = previous.anchorAt(_vertical.offset);
        }
        _layout = ExternalContinuousLayout(
          pageSizes: widget.sizes,
          viewport: size,
          zoom: widget.zoom,
          fitWidth: widget.fitWidth,
        );
        if (_anchor == null) _jumpTo ??= widget.page;
        final targetOffset = _jumpTo != null
            ? _layout!.offsetFor(_jumpTo!)
            : _layout!.offsetForAnchor(_anchor!);
        _visiblePages = _layout!.visiblePages(targetOffset);
        _scheduleSync();
      }
      final layout = _layout!;
      // A single scroll extent with only the current visible page widgets.
      // No widget, render object or raster is created for the rest of the book.
      return ScrollConfiguration(
        behavior: ScrollConfiguration.of(context).copyWith(
          scrollbars: false,
          dragDevices: {
            ...ScrollConfiguration.of(context).dragDevices,
            if (widget.handMode) PointerDeviceKind.mouse,
          },
        ),
        child: Scrollbar(
          controller: _vertical,
          notificationPredicate: (n) => n.metrics.axis == Axis.vertical,
          child: Scrollbar(
            controller: _horizontal,
            notificationPredicate: (n) => n.metrics.axis == Axis.horizontal,
            child: SingleChildScrollView(
              controller: _horizontal,
              primary: false,
              scrollDirection: Axis.horizontal,
              child: SizedBox(
                width: layout.contentWidth,
                height: size.height,
                child: SingleChildScrollView(
                  key: const ValueKey('external-reader-vertical-scroll'),
                  controller: _vertical,
                  primary: false,
                  child: SizedBox(
                    height: layout.totalExtent + layout.tailPadding,
                    width: layout.contentWidth,
                    child: Stack(
                      children: [
                        for (final page in _visiblePages)
                          Positioned.fromRect(
                            key: ValueKey(page),
                            rect: layout.pageRect(page - 1),
                            child: ExternalRasterPage(
                              window: widget.window,
                              page: page,
                            ),
                          ),
                      ],
                    ),
                  ),
                ),
              ),
            ),
          ),
        ),
      );
    },
  );
}
