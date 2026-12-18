import 'dart:ui' as ui;
import 'dart:math' as math;

import 'package:flutter/gestures.dart' show PointerDeviceKind;

import 'package:flutter/material.dart';
import 'package:flutter/foundation.dart' show listEquals;
import 'package:otzaria/external_reader/external_reader_layout.dart';
import 'package:otzaria/external_reader/external_raster_window.dart';
import 'package:otzaria/widgets/feedback/loading_indicator.dart';
import 'package:otzaria/widgets/controls/action_buttons.dart';
import 'package:otzaria/widgets/misc/touch_pinch_scale_recognizer.dart';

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
      if (image != null) {
        if (window.awaitingFirstFrame) {
          WidgetsBinding.instance.addPostFrameCallback((_) {
            if (context.mounted) window.confirmFrame(page, image);
          });
        }
        return RawImage(image: image, fit: BoxFit.contain);
      }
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
    required this.onZoomChanged,
    required this.active,
    this.handMode = false,
    this.initialAnchor,
    this.onAnchorChanged,
    this.initialHorizontalFraction = 0.5,
    this.onHorizontalFractionChanged,
  }) : assert(initialHorizontalFraction >= 0 && initialHorizontalFraction <= 1);

  final List<ui.Size> sizes;
  final ExternalRasterWindow window;
  final int page;
  final double zoom;
  final bool fitWidth;
  final ValueChanged<int> onPageChanged;
  final ValueChanged<double> onZoomChanged;
  final bool active;
  final bool handMode;
  final ({int page, double fraction})? initialAnchor;
  final ValueChanged<({int page, double fraction})>? onAnchorChanged;
  /// Physical-left position in the scrollable extent, independent of RTL.
  final double initialHorizontalFraction;
  final ValueChanged<double>? onHorizontalFractionChanged;

  @override
  State<ExternalContinuousView> createState() => _ExternalContinuousViewState();
}

typedef _TrackpadZoom = ({
  double baseZoom,
  Offset focalPoint,
  ExternalContinuousFocalAnchor anchor,
});

class _ExternalContinuousViewState extends State<ExternalContinuousView> {
  final _vertical = ScrollController(keepScrollOffset: false);
  final _horizontal = ScrollController(keepScrollOffset: false);
  ExternalContinuousLayout? _layout;
  List<int> _visiblePages = const [];
  bool _scheduled = false;
  int? _jumpTo;
  ({int page, double fraction})? _anchor;
  double? _horizontalFraction;
  Offset? _trackpadFocalPoint;
  _TrackpadZoom? _pinch;
  ({_TrackpadZoom gesture, double zoom})? _pendingPinch;
  double _pixelRatio = 1.0;
  int? _lastReadingPage;
  bool _forward = true;

  @override
  void initState() {
    super.initState();
    _anchor = widget.initialAnchor;
    if (_anchor == null) _jumpTo = widget.page;
    _horizontalFraction = widget.initialHorizontalFraction;
    _vertical.addListener(_scheduleSync);
    _horizontal.addListener(_scheduleSync);
  }

  @override
  void didUpdateWidget(covariant ExternalContinuousView oldWidget) {
    super.didUpdateWidget(oldWidget);
    final layout = _layout;
    final pending = _pendingPinch;
    if (!widget.active ||
        widget.window != oldWidget.window ||
        widget.fitWidth != oldWidget.fitWidth ||
        (widget.zoom != oldWidget.zoom &&
            (pending == null || (pending.zoom - widget.zoom).abs() > 0.000001))) {
      _cancelPinch();
    }
    if (widget.page != oldWidget.page &&
        (layout == null ||
            !_vertical.hasClients ||
            layout.readingPageAt(_vertical.offset) != widget.page)) {
      _jumpTo = widget.page;
      _anchor = null;
      _cancelPinch();
    }
    if (widget.sizes != oldWidget.sizes) {
      // Geometry refinements for the same document preserve the viewport
      // anchor. An explicit navigation request still takes precedence.
      if (widget.sizes.length == oldWidget.sizes.length) {
        final pinch = _pinch;
        if (pinch != null && _jumpTo == null) {
          _pendingPinch ??= (gesture: pinch, zoom: widget.zoom);
        }
        if (_jumpTo == null && _anchor == null && layout != null &&
            _vertical.hasClients && _vertical.position.hasContentDimensions) {
          _anchor = layout.anchorAt(_vertical.offset);
        }
      } else {
        _anchor = null;
        _jumpTo = widget.page;
        _cancelPinch();
      }
      _layout = null;
    }
    _scheduleSync();
  }

  void _startPinch() {
    final focal = _trackpadFocalPoint;
    final layout = _layout;
    if (!widget.active ||
        _jumpTo != null ||
        focal == null ||
        !focal.dx.isFinite ||
        !focal.dy.isFinite ||
        layout == null ||
        !_vertical.hasClients ||
        !_horizontal.hasClients ||
        !_vertical.position.hasContentDimensions ||
        !_horizontal.position.hasContentDimensions) {
      return;
    }
    final position = _horizontal.position;
    // A reversed (RTL) scroll position is measured from the right edge.
    final left = position.axisDirection == AxisDirection.left
        ? position.maxScrollExtent - position.pixels
        : position.pixels;
    _pinch = (
      baseZoom: layout.zoom,
      focalPoint: focal,
      anchor: layout.focalAnchorAt(Offset(left, _vertical.offset) + focal),
    );
  }

  void _updatePinch(double scale) {
    final pinch = _pinch;
    if (pinch == null || !widget.active || !scale.isFinite || scale <= 0) {
      return;
    }
    // Flutter reports a factor relative to gesture start, not the last update.
    final zoom = (pinch.baseZoom * scale).clamp(1.0, 4.0);
    _pendingPinch = (gesture: pinch, zoom: zoom);
    widget.onZoomChanged(zoom);
    _scheduleSync();
  }

  void _endPinch() {
    _pinch = null;
    _trackpadFocalPoint = null;
    // Keep the last pending anchor: End can arrive before the next frame.
  }

  void _cancelPinch() {
    _endPinch();
    _pendingPinch = null;
  }

  double? _targetOffset(ExternalContinuousLayout layout) {
    final target = _jumpTo;
    if (target != null) {
      return layout.offsetFor(target);
    }
    final pinch = _pendingPinch?.gesture;
    if (pinch != null) {
      return layout.pointForFocalAnchor(pinch.anchor).dy - pinch.focalPoint.dy;
    }
    final anchor = _anchor;
    return anchor == null ? null : layout.offsetForAnchor(anchor);
  }

  /// Physical coordinate rather than logical leading-edge offset (RTL-safe).
  double _currentHorizontalFraction() {
    if (!_horizontal.hasClients || !_horizontal.position.hasContentDimensions) {
      return 0.5;
    }
    final position = _horizontal.position;
    if (position.maxScrollExtent <= 0) return 0.5;
    final fraction =
        (position.pixels / position.maxScrollExtent).clamp(0.0, 1.0);
    return position.axisDirection == AxisDirection.left
        ? 1.0 - fraction
        : fraction;
  }

  void _scheduleSync() {
    if (_scheduled) return;
    _scheduled = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _scheduled = false;
      if (!mounted || !_vertical.hasClients || !widget.active) return;
      final layout = _layout;
      if (layout == null) return;
      final offsetTarget = _targetOffset(layout);
      final pinch = _jumpTo == null ? _pendingPinch?.gesture : null;
      final horizontalFraction = _horizontalFraction;
      _jumpTo = null;
      _anchor = null;
      _pendingPinch = null;
      _horizontalFraction = null;
      if (offsetTarget != null) {
        final position = _vertical.position;
        final offset = offsetTarget.clamp(
          position.minScrollExtent, position.maxScrollExtent,
        );
        if (offset != position.pixels) {
          _vertical.jumpTo(offset);
        }
      }
      if (_horizontal.hasClients) {
        final position = _horizontal.position;
        final double? horizontalTarget;
        if (pinch != null) {
          final left = layout.pointForFocalAnchor(pinch.anchor).dx -
              pinch.focalPoint.dx;
          horizontalTarget = position.axisDirection == AxisDirection.left
              ? position.maxScrollExtent - left
              : left;
        } else {
          horizontalTarget = horizontalFraction == null
              ? null
              : position.maxScrollExtent *
                  (position.axisDirection == AxisDirection.left
                      ? 1.0 - horizontalFraction
                      : horizontalFraction);
        }
        if (horizontalTarget != null) {
          final offset = horizontalTarget.clamp(
            position.minScrollExtent, position.maxScrollExtent,
          );
          if (offset != position.pixels) {
            _horizontal.jumpTo(offset);
          }
        }
      }
      widget.onHorizontalFractionChanged?.call(_currentHorizontalFraction());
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
        focusPage: page,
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
    _horizontal.removeListener(_scheduleSync);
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
        if (previous != null && previous.viewport != size) {
          _cancelPinch();
        }
        _horizontalFraction ??= _currentHorizontalFraction();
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
        if (_anchor == null && _pendingPinch == null) {
          _jumpTo ??= widget.page;
        }
        final layout = _layout!;
        final targetOffset = _targetOffset(layout)!;
        _visiblePages = layout.visiblePages(targetOffset.clamp(
          0.0,
          math.max(0.0, layout.totalExtent + layout.tailPadding - size.height),
        ));
        _scheduleSync();
      }
      final layout = _layout!;
      // A single scroll extent with only the current visible page widgets.
      // No widget, render object or raster is created for the rest of the book.
      final scrollable = ScrollConfiguration(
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
              key: const ValueKey('external-reader-horizontal-scroll'),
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
      return Listener(
        onPointerPanZoomStart: (event) {
          _pinch = null;
          _trackpadFocalPoint = event.localPosition;
        },
        child: TrackpadPinchListener(
          onStart: _startPinch,
          onUpdate: _updatePinch,
          onEnd: _endPinch,
          child: scrollable,
        ),
      );
    },
  );
}
