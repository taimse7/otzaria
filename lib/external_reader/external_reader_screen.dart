import 'dart:async';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:fluentui_system_icons/fluentui_system_icons.dart';
import 'package:otzaria/theme/app_density.dart';
import 'package:otzaria/theme/app_surfaces.dart';
import 'package:otzaria/theme/app_tokens.dart';
import 'package:otzaria/widgets/feedback/loading_indicator.dart';
import 'package:otzaria/widgets/misc/app_selection_area.dart';
import 'package:otzaria/widgets/navigation/app_top_bar.dart';
import 'package:otzaria/widgets/navigation/book_view_actions.dart';
import 'package:otzaria/widgets/navigation/reader_nav_center.dart';
import 'package:otzaria/widgets/navigation/reader_page_number_field.dart';
import 'package:otzaria/widgets/navigation/responsive_action_bar.dart';
import 'package:otzaria/pdf_book/view/pdf_zoom_bar.dart';
import 'package:otzaria/external_reader/external_page_reader.dart';
import 'package:otzaria/tabs/models/external_reader_tab.dart';

/// First native direct-reader surface. Single-page navigation with pan/zoom.
/// The host adapter resolves and renders the original source, not a PDF file.
class ExternalReaderScreen extends StatefulWidget {
  const ExternalReaderScreen({
    super.key,
    required this.tab,
    this.registry,
    this.isInCombinedView = false,
  });

  final ExternalReaderTab tab;
  final ExternalPageReaderRegistry? registry;
  final bool isInCombinedView;

  @override
  State<ExternalReaderScreen> createState() => _ExternalReaderScreenState();
}

class _ExternalReaderScreenState extends State<ExternalReaderScreen> {
  ExternalPageSession? _session;
  ui.Image? _image;
  int? _pageCount;
  bool _busy = true;
  String? _error;
  final _navPlacement = ReaderNavPlacement();
  final _transform = TransformationController();
  Timer? _zoomTimer;
  bool _showZoom = false;
  Size _viewportSize = Size.zero;
  double _lastReportedZoom = 1.0;

  @override
  void initState() {
    super.initState();
    unawaited(_start());
  }

  Future<void> _start() async {
    final registry = widget.registry ?? ExternalPageReaderRegistry.instance;
    final session = registry.createSession(
      widget.tab.readerId,
      widget.tab.request,
    );
    if (session == null) {
      setState(() {
        _busy = false;
        _error = 'קורא הספר אינו זמין';
      });
      return;
    }
    _session = session;
    try {
      final count = await session.pageCount();
      if (!mounted) return;
      _pageCount = count;
      await _showPage(widget.tab.pageNumber.clamp(1, count).toInt());
    } catch (_) {
      if (!mounted) return;
      setState(() {
        _busy = false;
        _error = 'לא ניתן לפתוח את הספר';
      });
    }
  }

  Future<void> _showPage(int page) async {
    final session = _session;
    if (session == null || !mounted) return;
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      final image = await session.renderPage(page);
      if (!mounted) {
        image.dispose();
        return;
      }
      final previous = _image;
      setState(() {
        _image = image;
        widget.tab.pageNumber = page;
        _busy = false;
      });
      previous?.dispose();
    } catch (_) {
      if (!mounted) return;
      setState(() {
        _busy = false;
        _error = 'לא ניתן להציג את העמוד';
      });
    }
  }

  @override
  void dispose() {
    _zoomTimer?.cancel();
    _transform.dispose();
    _image?.dispose();
    final session = _session;
    if (session != null) {
      unawaited(session.close().catchError((Object error) {
        debugPrint('External reader close failed: ${error.runtimeType}');
      }));
    }
    super.dispose();
  }

  bool get _ready => !_busy && _pageCount != null;

  void _navigate(int page) {
    final count = _pageCount;
    if (!_ready || count == null) return;
    final target = page.clamp(1, count);
    if (target != widget.tab.pageNumber || _image == null) {
      unawaited(_showPage(target));
    }
  }

  void _first() => _navigate(1);
  void _previous() => _navigate(widget.tab.pageNumber - 1);
  void _next() => _navigate(widget.tab.pageNumber + 1);
  void _last() => _navigate(_pageCount ?? 1);

  double get _zoom => _transform.value.getMaxScaleOnAxis();

  void _setZoom(double value) {
    if (!_ready) return;
    final next = value.clamp(1.0, 4.0);
    final matrix = _transform.value.clone();
    final ratio = next / _zoom;
    matrix.setEntry(0, 0, next);
    matrix.setEntry(1, 1, next);
    matrix.setEntry(2, 2, next);
    final center = _viewportSize.center(Offset.zero);
    matrix.setEntry(
      0,
      3,
      (center.dx + (matrix.entry(0, 3) - center.dx) * ratio).clamp(
        _viewportSize.width * (1 - next),
        0.0,
      ),
    );
    matrix.setEntry(
      1,
      3,
      (center.dy + (matrix.entry(1, 3) - center.dy) * ratio).clamp(
        _viewportSize.height * (1 - next),
        0.0,
      ),
    );
    if (next == 1.0) {
      matrix.setIdentity();
    }
    _transform.value = matrix;
    _revealZoom();
  }

  void _zoomIn() => _setZoom(_zoom * 1.25);
  void _zoomOut() => _setZoom(_zoom / 1.25);
  void _resetZoom() => _setZoom(1.0);

  void _revealZoom() {
    if (!mounted) return;
    _lastReportedZoom = _zoom;
    _zoomTimer?.cancel();
    setState(() => _showZoom = true);
    _zoomTimer = Timer(const Duration(seconds: 2), () {
      if (mounted) setState(() => _showZoom = false);
    });
  }

  List<ActionButtonData> _navigationActions() => buildBookViewNavigationActions(
    firstAction: buildBookViewFirstNavigationAction(
      widget: const SizedBox.shrink(),
      tooltip: 'תחילת הספר',
      onPressed: _first,
    ),
    previousAction: buildBookViewPreviousNavigationAction(
      widget: const SizedBox.shrink(),
      tooltip: 'הקודם',
      onPressed: _previous,
    ),
    nextAction: buildBookViewNextNavigationAction(
      widget: const SizedBox.shrink(),
      tooltip: 'הבא',
      onPressed: _next,
    ),
    lastAction: buildBookViewLastNavigationAction(
      widget: const SizedBox.shrink(),
      tooltip: 'סוף הספר',
      onPressed: _last,
    ),
  );

  Widget _toolbar(BuildContext context) {
    final compact = AppDensity.of(context).isCompact;
    final title = AppSelectionArea(
      child: AppTopBarTitle(
        child: Text(
          widget.tab.title,
          style: AppTopBar.titleStyle(context),
          textAlign: TextAlign.center,
          overflow: TextOverflow.ellipsis,
        ),
      ),
    );
    final count = _pageCount;
    return AppTopBar(
      minCenterWidth: ReaderNavCenter.minTitleWidth,
      center: widget.isInCombinedView
          ? title
          : ReaderNavCenter(
              placement: _navPlacement,
              title: title,
              prevMajorTooltip: 'תחילת הספר',
              prevMinorTooltip: 'הקודם',
              nextMinorTooltip: 'הבא',
              nextMajorTooltip: 'סוף הספר',
              prevMajorIcon: FluentIcons.arrow_previous_24_filled,
              nextMajorIcon: FluentIcons.arrow_next_24_filled,
              onPrevMajor: _first,
              onPrevMinor: _previous,
              onNextMinor: _next,
              onNextMajor: _last,
              afterTitle: count == null
                  ? null
                  : ReaderPageNumberField(
                      pageNumber: widget.tab.pageNumber,
                      pageCount: count,
                      enabled: _ready,
                      onNavigate: _navigate,
                    ),
            ),
      trailingItems: [
        AppTopBarItem(
          flexible: true,
          widget: ResponsiveActionBar(
            overflowMenuOffset: const Offset(0, 8),
            actions: [
              ActionButtonData.simple(
                icon: FluentIcons.zoom_in_24_regular,
                tooltip: 'הגדל את התצוגה',
                onPressed: _ready ? _zoomIn : null,
                compact: compact,
                actionId: ToolbarActionId.zoomIn,
              ),
              ActionButtonData.simple(
                icon: FluentIcons.zoom_out_24_regular,
                tooltip: 'הקטן את התצוגה',
                onPressed: _ready ? _zoomOut : null,
                compact: compact,
                actionId: ToolbarActionId.zoomOut,
              ),
            ],
            alwaysInMenu: [
              ActionButtonData.simple(
                icon: FluentIcons.arrow_autofit_width_24_regular,
                tooltip: 'אפס תצוגה',
                onPressed: _ready ? _resetZoom : null,
                compact: compact,
              ),
            ],
            menuHeaderActions: _navigationActions(),
            menuHeaderActionsVisible: widget.isInCombinedView
                ? null
                : () => !_navPlacement.arrowsInBar,
          ),
        ),
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: AppSurfaces.readerBackground(context),
      body: AppTopBarLayout(
        children: [
          _toolbar(context),
          Expanded(
            child: _busy
                ? const LoadingIndicator()
                : _error != null
                ? Center(child: Text(_error!))
                : Stack(
                    children: [
                      Positioned.fill(
                        child: LayoutBuilder(
                          builder: (context, constraints) {
                            _viewportSize = constraints.biggest;
                            return InteractiveViewer(
                              transformationController: _transform,
                              minScale: 1,
                              maxScale: 4,
                              onInteractionUpdate: (_) {
                                if ((_zoom - _lastReportedZoom).abs() > 0.001) {
                                  _revealZoom();
                                }
                              },
                              child: Padding(
                                padding: const EdgeInsets.all(AppTokens.spaceSM),
                                child: SizedBox.expand(
                                  child: RawImage(
                                    image: _image,
                                    fit: BoxFit.contain,
                                  ),
                                ),
                              ),
                            );
                          },
                        ),
                      ),
                      if (_showZoom)
                        Positioned(
                          top: 16,
                          left: 0,
                          right: 0,
                          child: Center(
                            child: PdfZoomBar(
                              currentZoom: _zoom,
                              onZoomIn: _zoomIn,
                              onZoomOut: _zoomOut,
                              onResetZoom: _resetZoom,
                            ),
                          ),
                        ),
                    ],
                  ),
          ),
        ],
      ),
    );
  }
}
