import 'dart:async';
import 'dart:developer' show Timeline;
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:otzaria/shortcuts/shortcut_helper.dart';
import 'package:otzaria/shortcuts/shortcut_validator.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:otzaria/bookmarks/bloc/bookmark_bloc.dart';
import 'package:otzaria/bookmarks/utils/bookmark_from_tab.dart';
import 'package:otzaria/bookmarks/view/book_bookmarks_action.dart';
import 'package:otzaria/book_common/view/book_source_dialog.dart';
import 'package:otzaria/core/messages/notes_messages.dart';
import 'package:otzaria/core/ui_snack.dart';
import 'package:otzaria/services/book_details_service.dart';
import 'package:otzaria/widgets/dialogs/app_dialog_frame.dart';
import 'package:otzaria/widgets/dialogs/dialog_teardown.dart';
import 'package:fluentui_system_icons/fluentui_system_icons.dart';
import 'package:otzaria/theme/app_density.dart';
import 'package:otzaria/theme/app_surfaces.dart';
import 'package:otzaria/theme/app_tokens.dart';
import 'package:otzaria/widgets/feedback/loading_indicator.dart';
import 'package:otzaria/widgets/misc/app_selection_area.dart';
import 'package:otzaria/widgets/navigation/app_top_bar.dart';
import 'package:otzaria/widgets/navigation/book_view_actions.dart';
import 'package:otzaria/widgets/navigation/book_view_fit_action.dart';
import 'package:otzaria/widgets/navigation/reader_nav_center.dart';
import 'package:otzaria/widgets/navigation/nav_side_panel.dart';
import 'package:otzaria/widgets/layout/side_pane_specs.dart';
import 'package:otzaria/widgets/lists/nav_tree_tile.dart';
import 'package:otzaria/widgets/navigation/reader_page_number_field.dart';
import 'package:otzaria/widgets/navigation/responsive_action_bar.dart';
import 'package:otzaria/pdf_book/view/pdf_zoom_bar.dart';
import 'package:otzaria/external_reader/external_page_reader.dart';
import 'package:otzaria/external_reader/external_reader_storage_settings.dart';
import 'package:otzaria/external_reader/external_direct_print_source.dart';
import 'package:otzaria/printing/reader_print_delegate.dart';
import 'package:otzaria/printing/view/printing_screen.dart';
import 'package:otzaria/external_reader/external_reader_layout.dart';
import 'package:otzaria/external_reader/external_raster_window.dart';
import 'package:otzaria/external_reader/external_continuous_view.dart';
import 'package:otzaria/widgets/misc/app_menu_exports.dart';
import 'package:otzaria_icons/otzaria_icons.dart';
import 'package:otzaria/tabs/models/external_reader_tab.dart';

/// Native direct-reader surface with continuous and spread layouts.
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

class _ExternalReaderScreenState extends State<ExternalReaderScreen>
    with SingleTickerProviderStateMixin, WidgetsBindingObserver {
  ExternalPageReaderRegistry get _registry =>
      widget.registry ?? ExternalPageReaderRegistry.instance;
  ExternalPageSession? _session;
  ExternalPageSession? _closingFailedOpen;
  bool _registryUpdateScheduled = false;
  static const _releasedMessage =
      'הקריאה הופסקה. אפשר לפתוח שוב לאחר חיבור הכונן.';
  bool _printOpen = false;
  bool _storageSettingsOpen = false;
  late final Future<void> Function() _printAction = _print;
  final _readerFocus = FocusNode(debugLabel: 'external reader');
  ExternalRasterWindow? _window;
  List<ui.Size>? _sizes;
  Map<int, ui.Size>? _pendingSizes;
  int? get _pageCount => _sizes?.length;
  bool _busy = true;
  bool _active = false;
  bool _started = false;
  String? _error;
  final _navPlacement = ReaderNavPlacement();
  bool _showNavigation = false;
  bool _handMode = false;
  bool _thumbnailMode = false;
  late final TabController _navigationTabs;
  double _navigationWidth = 300;
  void _setNavigation(bool visible) {
    if (!mounted || !_ready) return;
    if (!visible) _window?.showThumbnails(const []);
    setState(() => _showNavigation = visible);
  }

  void _navigationTabChanged() {
    final thumbnails = _navigationTabs.index == 1;
    if (_thumbnailMode == thumbnails) return;
    if (!thumbnails) _window?.showThumbnails(const []);
    setState(() => _thumbnailMode = thumbnails);
  }
  final _transform = TransformationController();
  Timer? _zoomTimer;
  bool _showZoom = false;
  Size _viewportSize = Size.zero;
  Size _spreadCanvas = Size.zero;
  bool _spreadScheduled = false;
  int? _lastSpreadPage;
  bool _spreadForward = true;
  double _pixelRatio = 1.0;
  double _lastReportedZoom = 1.0;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _registry.addListener(_registryChanged);
    widget.tab.pageNavigationRequests.addListener(_externalNavigationRequested);
    _navigationTabs = TabController(length: 2, vsync: this)
      ..addListener(_navigationTabChanged);
    final zoom = widget.tab.zoom;
    _transform.value = _transform.value.clone()
      ..setEntry(0, 0, zoom)
      ..setEntry(1, 1, zoom)
      ..setEntry(2, 2, zoom);
    _lastReportedZoom = zoom;
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final active = TickerMode.valuesOf(context).enabled;
    if (_active == active && _started) return;
    _active = active;
    if (active) {
      if (!_started) {
        _started = true;
        unawaited(_start());
      } else {
        if (_ready) widget.tab.wasRead = true;
        _requestSpread();
      }
    } else {
      // Hidden tabs retain document identity and position, but not rasters.
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && !_active) {
          _window?.hide();
        }
      });
    }
  }

  @override
  void didUpdateWidget(covariant ExternalReaderScreen oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!identical(oldWidget.tab, widget.tab)) {
      oldWidget.tab.pageNavigationRequests.removeListener(_externalNavigationRequested);
      widget.tab.pageNavigationRequests.addListener(_externalNavigationRequested);
    }
    final oldRegistry = oldWidget.registry ?? ExternalPageReaderRegistry.instance;
    if (!identical(oldRegistry, _registry)) {
      oldRegistry.removeListener(_registryChanged);
      _registry.addListener(_registryChanged);
    }
  }

  ExternalReaderAdmission get _admission => _registry.admission(
    widget.tab.readerId, widget.tab.request.provider,
  );

  bool get _canRetry => _active && !_busy && _session == null &&
      _admission == ExternalReaderAdmission.available;

  String get _displayError => switch (_admission) {
    ExternalReaderAdmission.draining => 'ממתין לסיום שחרור משאבי הספר',
    ExternalReaderAdmission.closeFailed => 'לא ניתן לשחרר את משאבי הספר בבטחה',
    ExternalReaderAdmission.unavailable => 'קורא הספר אינו זמין',
    ExternalReaderAdmission.available => _error!,
  };

  void _registryChanged() {
    if (!mounted || _registryUpdateScheduled ||
        (_session != null && identical(_session, _closingFailedOpen)) ||
        (_session?.isClosed != true && _error == null)) {
      return;
    }
    final released = _session;
    _registryUpdateScheduled = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _registryUpdateScheduled = false;
      if (!mounted || !identical(_session, released)) return;
      if (released?.isClosed != true) {
        // An errored tab remains idle; update admission without auto-opening.
        if (_error != null) setState(() {});
        return;
      }
      final window = _window;
      ReaderPrintDelegate.unregister(widget.tab, _printAction);
      setState(() {
        _session = null;
        _pendingSizes = null;
        _window = null;
        _sizes = null;
        _busy = false;
        _error = _releasedMessage;
      });
      // Dispose old rasters after descendants detach from the window.
      WidgetsBinding.instance.addPostFrameCallback((_) => window?.dispose());
    });
    WidgetsBinding.instance.ensureVisualUpdate();
  }

  void _retry() {
    if (!_canRetry) return;
    setState(() {
      _busy = true;
      _error = null;
    });
    unawaited(_start());
  }

  bool get _hasStorageSettings => _registry.storageReader(
    widget.tab.readerId, widget.tab.request.provider,
  ) != null;

  Future<void> _showStorageSettings() async {
    if (!_active || _busy || _storageSettingsOpen || !_hasStorageSettings ||
        _admission == ExternalReaderAdmission.draining) {
      return;
    }
    final registry = _registry;
    final tab = widget.tab;
    _storageSettingsOpen = true;
    try {
      await showDialogUntilTornDown<void>(
        context: context,
        builder: (_) => AppDialogFrame(
          title: 'הגדרות כונן',
          icon: FluentIcons.storage_24_regular,
          scrollable: true,
          child: ExternalReaderStorageSettings(
            pluginId: tab.readerId,
            provider: tab.request.provider,
            registry: registry,
          ),
        ),
      );
    } finally {
      _storageSettingsOpen = false;
    }
  }

  String _openErrorMessage(Object error) {
    if (error is ExternalReaderOpenFailure) {
      return switch (error.reason) {
        ExternalReaderOpenFailureReason.storageUnavailable =>
          'הכונן אינו זמין. יש לחבר או לבחור אותו בהגדרות.',
        ExternalReaderOpenFailureReason.storageReleased =>
          'הכונן שוחרר. יש לחבר אותו מחדש בהגדרות.',
        ExternalReaderOpenFailureReason.accessDenied =>
          'אין הרשאה לקרוא את הספר במיקום שנבחר.',
        ExternalReaderOpenFailureReason.bookUnavailable =>
          'הספר לא נמצא או אינו נגיש בכונן שנבחר.',
        ExternalReaderOpenFailureReason.invalidIdentity =>
          'זהות הספר אינה תקינה.',
        ExternalReaderOpenFailureReason.busy =>
          'הקורא עסוק. אפשר לנסות שוב לאחר סיום הפעולה.',
        ExternalReaderOpenFailureReason.selectionChanged =>
          'החיבור לכונן השתנה במהלך הפתיחה. אפשר לנסות שוב.',
      };
    }
    return error is FormatException
        ? 'מבנה הספר אינו תקין או אינו נתמך'
        : 'לא ניתן לפתוח את הספר';
  }

  Future<void> _start() async {
    final opening = Stopwatch()..start();
    final session = _registry.createSession(
      widget.tab.readerId,
      widget.tab.request,
    );
    if (session == null) {
      setState(() {
        _busy = false;
        _error = 'אפשר לנסות לפתוח את הספר מחדש.';
      });
      return;
    }
    _session = session;
    _lastSpreadPage = null;
    _spreadForward = true;
    _pendingSizes = null;
    try {
      final sizes = await session.initialPageSizes();
      if (!mounted || !identical(_session, session) || session.isClosed) {
        return;
      }
      setState(() {
        _sizes = sizes;
        _window = ExternalRasterWindow(
          session,
          onPageMeasured: (page, size) => _pageMeasured(session, page, size),
          onFirstFrame: () {
            if (!mounted || !_active || !identical(_session, session) ||
                session.isClosed) return;
            Timeline.instantSync(
              'Local reader: focused frame',
              arguments: {'sessionToFrameUs': opening.elapsedMicroseconds},
            );
          },
        );
        final tab = widget.tab;
        final page = tab.pageNumber.clamp(1, sizes.length);
        final anchor = tab.scrollAnchor;
        if (page != tab.pageNumber ||
            (anchor != null && (anchor.page > sizes.length ||
                (anchor.page - page).abs() > 1))) {
          tab.scrollAnchor = null;
        }
        tab.pageNumber = page;
        _busy = false;
        if (_active) widget.tab.wasRead = true;
      });
      if (session.supportsPrinting) ReaderPrintDelegate.register(widget.tab, _printAction);
      _requestSpread();
    } catch (error) {
      var message = session.isClosed ? _releasedMessage : _openErrorMessage(error);
      // This screen owns its failed-open close. An unrelated registry update
      // must not clear the session or enable retry before that close finishes.
      _closingFailedOpen = session;
      try {
        await session.close();
      } catch (closeError) {
        debugPrint('External reader close failed: ${closeError.runtimeType}');
        message = 'לא ניתן לשחרר את משאבי הספר בבטחה';
      } finally {
        if (identical(_closingFailedOpen, session)) _closingFailedOpen = null;
      }
      if (!mounted || !identical(_session, session)) return;
      setState(() {
        _session = null;
        _busy = false;
        _error = message;
      });
    }
  }

  void _pageMeasured(ExternalPageSession session, int page, ui.Size size) {
    final sizes = _sizes;
    if (!mounted || !identical(_session, session) || session.isClosed ||
        sizes == null || page < 1 || page > sizes.length ||
        sizes[page - 1] == size) {
      return;
    }
    final pending = _pendingSizes;
    if (pending != null) {
      pending[page] = size;
      return;
    }
    final batch = <int, ui.Size>{page: size};
    _pendingSizes = batch;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      // A callback belonging to an old session must not clear a new batch.
      if (!identical(_pendingSizes, batch)) {
        return;
      }
      _pendingSizes = null;
      if (!mounted || !identical(_session, session) || session.isClosed) {
        return;
      }
      final current = _sizes;
      if (current is! ExternalEstimatedPageSizes) return;
      final updated = current.refined(batch);
      setState(() => _sizes = updated);
      _requestSpread();
    });
    WidgetsBinding.instance.ensureVisualUpdate();
  }

  Map<int, Rect> _spreadRects() => externalSpreadRects(
    pages: widget.tab.layoutMode.pagesFor(widget.tab.pageNumber, _pageCount!),
    sizes: _sizes!,
    viewport: _viewportSize,
    hasCover: widget.tab.layoutMode.hasCover,
    fitWidth: widget.tab.fitWidth,
  );

  void _requestSpread() {
    if (_spreadScheduled || !_active || !widget.tab.layoutMode.isBookView ||
        !_ready) {
      return;
    }
    _spreadScheduled = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _spreadScheduled = false;
      if (!mounted || !_active || !widget.tab.layoutMode.isBookView || !_ready ||
          _viewportSize.isEmpty || !_viewportSize.isFinite) {
        return;
      }
      final rects = _spreadRects();
      _clampSpreadPan();
      final ratio = _pixelRatio * _zoom;
      final pages = rects.keys.toList(growable: false);
      final page = widget.tab.pageNumber;
      final previous = _lastSpreadPage;
      if (previous != null && previous != page) {
        _spreadForward = page > previous;
      }
      _lastSpreadPage = page;
      final edges = {
        for (final entry in rects.entries)
          entry.key: externalRasterEdge(entry.value.size, ratio),
      };
      final prefetchEdge = math.min(
        ExternalRasterWindow.prefetchEdge, edges.values.reduce(math.max));
      _window?.show(
        pages,
        focusPage: page,
        maxEdges: edges,
        prefetch: {
          for (final candidate in externalPrefetchPages(
              pages, _pageCount!, forward: _spreadForward))
            candidate: prefetchEdge,
        },
      );
    });
  }

  void _clampSpreadPan() {
    final matrix = _transform.value;
    final x = matrix.entry(0, 3).clamp(
      math.min(0.0, _viewportSize.width - _spreadCanvas.width * _zoom),
      0.0,
    ).toDouble();
    final y = matrix.entry(1, 3).clamp(
      math.min(0.0, _viewportSize.height - _spreadCanvas.height * _zoom),
      0.0,
    ).toDouble();
    if (x != matrix.entry(0, 3) || y != matrix.entry(1, 3)) {
      _transform.value = matrix.clone()
        ..setEntry(0, 3, x)
        ..setEntry(1, 3, y);
    }
  }

  void _setMode(ExternalReaderLayoutMode mode) {
    if (!mounted || mode == widget.tab.layoutMode || !_ready) return;
    // Preserve the book page and magnification, reset only pan translation.
    final matrix = _transform.value.clone();
    matrix.setEntry(0, 3, 0);
    matrix.setEntry(1, 3, 0);
    _transform.value = matrix;
    // Keep the continuous anchor when temporarily switching to a spread.
    // Explicit page navigation already clears it in both modes.
    setState(() => widget.tab.layoutMode = mode);
    _requestSpread();
  }

  @override
  void didHaveMemoryPressure() {
    if (_active) {
      _window?.trimPrefetch();
    } else {
      _window?.hide();
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _registry.removeListener(_registryChanged);
    widget.tab.pageNavigationRequests.removeListener(_externalNavigationRequested);
    _readerFocus.dispose();
    ReaderPrintDelegate.unregister(widget.tab, _printAction);
    _zoomTimer?.cancel();
    _navigationTabs.removeListener(_navigationTabChanged);
    _navigationTabs.dispose();
    _transform.dispose();
    _window?.dispose();
    final session = _session;
    if (session != null) {
      unawaited(session.close().catchError((Object error) {
        debugPrint('External reader close failed: ${error.runtimeType}');
      }));
    }
    super.dispose();
  }

  bool get _ready => !_busy && _pageCount != null && _session?.isClosed == false;

  void _externalNavigationRequested() {
    if (!mounted) return;
    final count = _pageCount;
    setState(() {
      if (_ready && count != null) {
        widget.tab.pageNumber = widget.tab.pageNumber.clamp(1, count);
      }
    });
    _requestSpread();
  }

  void _navigate(int page, {bool recordHistory = true}) {
    final count = _pageCount;
    if (!_ready || count == null) return;
    final target = page.clamp(1, count);
    if (target == widget.tab.pageNumber) return;
    setState(() {
      if (recordHistory) {
        widget.tab.rememberNavigation();
      }
      widget.tab.pageNumber = target;
      widget.tab.scrollAnchor = null;
    });
    _requestSpread();
  }

  void _historyMove({required bool backward}) {
    if (!_ready) return;
    final tab = widget.tab;
    final target = backward
        ? tab.takePreviousPage(_pageCount!)
        : tab.takeNextPage(_pageCount!);
    if (target == null) {
      setState(() {});
    } else {
      _navigate(target, recordHistory: false);
    }
  }

  KeyEventResult _onReaderKey(FocusNode node, KeyEvent event) {
    if (event is! KeyDownEvent || !_active || !_ready || _printOpen ||
        ShortcutHelper.isEditingText) {
      return KeyEventResult.ignored;
    }
    final actions = <String, VoidCallback>{
      ShortcutValidator.zoomInKey: _zoomIn,
      ShortcutValidator.zoomOutKey: _zoomOut,
      ShortcutValidator.zoomResetKey: _resetZoom,
      ShortcutValidator.fitPdfViewKey: _toggleFit,
      ShortcutValidator.previousPdfLocationKey: () => _historyMove(backward: true),
      ShortcutValidator.nextPdfLocationKey: () => _historyMove(backward: false),
      ShortcutValidator.addBookmarkKey: () => unawaited(_addBookmark()),
      if (_session?.supportsPrinting == true)
        ShortcutValidator.printKey: () => unawaited(_print()),
    };
    for (final entry in actions.entries) {
      if (ShortcutHelper.matchesShortcut(
        event, ShortcutValidator.getShortcutValue(entry.key) ?? '',
      )) {
        entry.value();
        return KeyEventResult.handled;
      }
    }
    return KeyEventResult.ignored;
  }

  Future<void> _print() async {
    final session = _session;
    if (!mounted || !_active || !_ready || _printOpen ||
        session == null || !session.supportsPrinting) {
      return;
    }
    _printOpen = true;
    try {
      final source = ExternalDirectPrintSource(
        registry: _registry, readerId: widget.tab.readerId,
        request: widget.tab.request, anchor: session,
      );
      final pages = widget.tab.layoutMode.pagesFor(widget.tab.pageNumber, _pageCount!);
      await showDialogUntilTornDown<void>(
        context: context,
        barrierDismissible: false,
        builder: (_) => PrintingScreen(
          data: Future.value(''),
          bookId: widget.tab.title,
          documentTitle: widget.tab.title,
          directPrintSource: source,
          initialPage: pages.isEmpty ? widget.tab.pageNumber : pages.first,
          isBookView: pages.length > 1,
        ),
      );
    } finally {
      _printOpen = false;
    }
  }

  Future<void> _addBookmark() async {
    if (!_ready || !_active) return;
    final bloc = context.read<BookmarkBloc>();
    final bookmark = externalBookmarkFromTab(widget.tab, createdAt: DateTime.now());
    if (bloc.state.bookmarks.any(
      (item) => item.bookmarkIdentity == bookmark.bookmarkIdentity,
    )) {
      UiSnack.show(NotesMessages.bookmarkAlreadyExists);
      return;
    }
    if (await bloc.addExternalBookmarkAndSave(bookmark) && mounted) {
      UiSnack.show(NotesMessages.bookmarkAdded);
    }
  }

  Future<void> _showBookmarks() => showBookBookmarksDialog(
    context, externalBookFromTab(widget.tab),
    readingBookKey: widget.tab.readingBookKey,
  );

  Future<void> _showBookDetails() {
    final book = externalBookFromTab(widget.tab);
    final provider = widget.tab.request.provider == 'otzar'
        ? 'אוצר החכמה' : 'HebrewBooks';
    return showBookDetailsDialog(
      context, book,
      information: BookInformation.pluginProvided(book, providerName: provider),
    );
  }

  void _first() => _navigate(1);
  void _previous() =>
      _navigate(widget.tab.layoutMode.previous(widget.tab.pageNumber));
  void _next() => _navigate(
    widget.tab.layoutMode.next(widget.tab.pageNumber, _pageCount ?? 1),
  );
  void _last() => _navigate(_pageCount ?? 1);

  double get _zoom => _transform.value.getMaxScaleOnAxis().clamp(1.0, 4.0);

  void _setZoom(double value) {
    if (!mounted || !_active || !_ready || !value.isFinite) return;
    final next = value.clamp(1.0, 4.0);
    if (next == _zoom) {
      return;
    }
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
        math.min(0.0, _viewportSize.width - _spreadCanvas.width * next),
        0.0,
      ),
    );
    matrix.setEntry(
      1,
      3,
      (center.dy + (matrix.entry(1, 3) - center.dy) * ratio).clamp(
        math.min(0.0, _viewportSize.height - _spreadCanvas.height * next),
        0.0,
      ),
    );
    if (next == 1.0 && !widget.tab.fitWidth) {
      matrix.setIdentity();
    }
    _transform.value = matrix;
    _revealZoom();
  }

  void _zoomIn() => _setZoom(_zoom * 1.25);
  void _zoomOut() => _setZoom(_zoom / 1.25);
  void _resetZoom() {
    if (!mounted || !_active || !_ready) return;
    _transform.value = _transform.value.clone()..setIdentity();
    _revealZoom();
  }

  bool get _nextFitIsPage => widget.tab.fitWidth && (_zoom - 1).abs() < 0.01;

  void _toggleFit() {
    if (!mounted || !_active || !_ready) return;
    final nextWidth = !_nextFitIsPage;
    _transform.value = _transform.value.clone()..setIdentity();
    setState(() => widget.tab.fitWidth = nextWidth);
    _revealZoom();
  }

  void _revealZoom() {
    if (!mounted || !_active || !_ready) return;
    _lastReportedZoom = _zoom;
    widget.tab.zoom = _zoom;
    _zoomTimer?.cancel();
    setState(() => _showZoom = true);
    _requestSpread();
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

  List<AppMenuEntry<ExternalReaderLayoutMode>> _layoutEntries() {
    final mode = widget.tab.layoutMode;
    return [
      const AppMenuEntry(
        value: ExternalReaderLayoutMode.continuous,
        label: 'תצוגה רגילה',
        icon: OtzariaIcons.book_24_regular,
      ),
      AppMenuEntry(
        value: mode.isBookView ? mode : ExternalReaderLayoutMode.book,
        label: 'תצוגת ספר',
        icon: OtzariaIcons.book_open_medium_lines_24_regular,
      ),
      if (mode.isBookView)
        AppMenuEntry(
          value: mode.hasCover
              ? ExternalReaderLayoutMode.bookNoCover
              : ExternalReaderLayoutMode.book,
          label: mode.hasCover
              ? 'היפוך כיוון: התחלת הספר מימין (ללא עמוד ריק)'
              : 'היפוך כיוון: התחלת הספר משמאל (עם עמוד ריק)',
          icon: FluentIcons.arrow_swap_24_regular,
        ),
    ];
  }

  ActionButtonData _layoutAction() {
    final mode = widget.tab.layoutMode;
    final icon = mode.isBookView
        ? OtzariaIcons.book_open_medium_lines_24_regular
        : OtzariaIcons.book_24_regular;
    final entries = _layoutEntries();
    return ActionButtonData(
      widget: AppPopupMenuButton<ExternalReaderLayoutMode>(
        tooltip: 'בחר מצב תצוגה',
        iconData: icon,
        icon: Icon(icon),
        enabled: _ready,
        initialValue: mode,
        entries: entries,
        onSelected: _setMode,
      ),
      icon: icon,
      tooltip: 'מצב תצוגה',
      actionId: ToolbarActionId.viewMode,
      submenuItems: [
        for (final entry in entries)
          ActionButtonData(
            widget: const SizedBox.shrink(),
            icon: entry.icon,
            tooltip: entry.label,
            onPressed: _ready ? () => _setMode(entry.value) : null,
          ),
      ],
    );
  }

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
      leadingItems: [
        if (_ready)
          AppTopBarItem(
            widget: NavPanelToggleButton(
              isOpen: _showNavigation,
              onToggle: () => _setNavigation(!_showNavigation),
            ),
          ),
      ],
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
              _layoutAction(),
              ActionButtonData.simple(
                icon: _handMode ? FluentIcons.hand_left_24_filled
                    : FluentIcons.hand_left_24_regular,
                tooltip: _handMode ? 'בטל מצב יד' : 'מצב יד — גלילה בגרירת העכבר',
                selected: _handMode,
                onPressed: _ready ? () => setState(() => _handMode = !_handMode) : null,
                compact: compact,
                actionId: ToolbarActionId.handMode,
              ),
              buildBookViewFitAction(
                nextIsPage: _nextFitIsPage,
                onPressed: _ready ? _toggleFit : null,
                compact: compact,
              ),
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
                icon: FluentIcons.bookmark_24_regular,
                tooltip: 'הוסף סימניה לעמוד זה',
                onPressed: _ready ? () => unawaited(_addBookmark()) : null,
                compact: compact,
              ),
              ActionButtonData.simple(
                icon: FluentIcons.bookmark_multiple_24_regular,
                tooltip: 'סימניות בספר זה',
                onPressed: () => unawaited(_showBookmarks()),
                compact: compact,
              ),
              ActionButtonData.simple(
                icon: OtzariaIcons.book_information_24_regular,
                tooltip: 'אודות הספר',
                onPressed: () => unawaited(_showBookDetails()),
                compact: compact,
              ),
              if (_session?.supportsPrinting == true)
                ActionButtonData.simple(
                  icon: FluentIcons.print_24_regular,
                  tooltip: 'הדפס',
                  onPressed: _ready ? () => unawaited(_print()) : null,
                  compact: compact,
                ),
              ActionButtonData.simple(
                icon: Icons.arrow_back,
                tooltip: 'חזור למיקום קודם',
                onPressed: _ready && widget.tab.canGoBack
                    ? () => _historyMove(backward: true) : null,
                compact: compact,
              ),
              ActionButtonData.simple(
                icon: Icons.arrow_forward,
                tooltip: 'התקדם למיקום הבא',
                onPressed: _ready && widget.tab.canGoForward
                    ? () => _historyMove(backward: false) : null,
                compact: compact,
              ),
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
    return Focus(
      focusNode: _readerFocus,
      autofocus: _active,
      canRequestFocus: _active,
      onKeyEvent: _onReaderKey,
      child: _buildReader(context),
    );
  }

  Widget _buildReader(BuildContext context) {
    return Scaffold(
      backgroundColor: AppSurfaces.readerBackground(context),
      body: AppTopBarLayout(
        children: [
          _toolbar(context),
          Expanded(
            child: _busy
                ? const LoadingIndicator()
                : _error != null
                ? Center(
                    child: SingleChildScrollView(
                      padding: const EdgeInsets.all(AppTokens.spaceMD),
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Text(_displayError, textAlign: TextAlign.center),
                          TextButton(
                            onPressed: _canRetry ? _retry : null,
                            child: const Text('נסה לפתוח שוב'),
                          ),
                          if (_hasStorageSettings)
                            TextButton(
                              onPressed: _active &&
                                  _admission != ExternalReaderAdmission.draining
                                  ? _showStorageSettings : null,
                              child: const Text('הגדרות כונן'),
                            ),
                        ],
                      ),
                    ),
                  )
                : NavSidePanel(
                    isOpen: _showNavigation,
                    alignment: AlignmentDirectional.centerEnd,
                    paneWidth: _navigationWidth,
                    minMainContentWidth: SidePaneSpecs.pdfReaderNav.minMainContentWidth,
                    minPaneWidth: SidePaneSpecs.pdfReaderNav.minPaneWidth,
                    maxPaneWidth: SidePaneSpecs.pdfReaderNav.maxPaneWidth,
                    isResizable: true,
                    autoHandleResponsiveVisibility: false,
                    onPaneWidthChanged: (width) => setState(() => _navigationWidth = width),
                    onClose: () => _setNavigation(false),
                    paneContent: Column(
                      children: [
                        NavPanelTabHeader(
                          controller: _navigationTabs,
                          tabs: const [
                            (icon: OtzariaIcons.list_24_regular,
                              iconFilled: OtzariaIcons.list_24_filled, label: 'ניווט'),
                            (icon: FluentIcons.document_multiple_24_regular,
                              iconFilled: FluentIcons.document_multiple_24_filled, label: 'דפים'),
                          ],
                        ),
                        Expanded(
                          child: _thumbnailMode
                              ? _ExternalThumbnailList(
                                  window: _window!,
                                  pageCount: _pageCount!,
                                  page: widget.tab.pageNumber,
                                  active: _active && _showNavigation,
                                  onNavigate: _navigate,
                                )
                              : _ExternalPageNavigation(
                                  pageCount: _pageCount!,
                                  page: widget.tab.pageNumber,
                                  onNavigate: _navigate,
                                ),
                        ),
                      ],
                    ),
                    mainContent: Listener(
                      onPointerDown: (_) {
                        if (_active && !_readerFocus.hasPrimaryFocus) {
                          _readerFocus.requestFocus();
                        }
                      },
                      child: Stack(
                    children: [
                      Positioned.fill(
                        child: LayoutBuilder(
                          builder: (context, constraints) {
                            _viewportSize = constraints.biggest;
                            _pixelRatio = MediaQuery.devicePixelRatioOf(context);
                            if (!widget.tab.layoutMode.isBookView) {
                              return ExternalContinuousView(
                                key: ObjectKey(_window!),
                                onZoomChanged: _setZoom,
                                sizes: _sizes!,
                                window: _window!,
                                page: widget.tab.pageNumber,
                                zoom: _zoom,
                                fitWidth: widget.tab.fitWidth,
                                handMode: _handMode,
                                active: _active,
                                initialAnchor: widget.tab.scrollAnchor,
                                initialHorizontalFraction:
                                    widget.tab.continuousHorizontalFraction,
                                onHorizontalFractionChanged: (fraction) {
                                  if (mounted && _active && _ready &&
                                      !widget.tab.layoutMode.isBookView) {
                                    widget.tab.continuousHorizontalFraction = fraction;
                                  }
                                },
                                onAnchorChanged: (anchor) {
                                  if (mounted && _active && _ready && !widget.tab.layoutMode.isBookView) {
                                    widget.tab.scrollAnchor = anchor;
                                  }
                                },
                                onPageChanged: (page) {
                                  if (mounted && _active && _ready && !widget.tab.layoutMode.isBookView) {
                                    setState(() => widget.tab.pageNumber = page);
                                  }
                                },
                              );
                            }
                            final pages = widget.tab.layoutMode.pagesFor(
                              widget.tab.pageNumber,
                              _pageCount!,
                            );
                            if (_viewportSize.isEmpty || !_viewportSize.isFinite) {
                              return const SizedBox.shrink();
                            }
                            final rects = _spreadRects();
                            _spreadCanvas = Size(
                              _viewportSize.width,
                              rects.values.fold<double>(
                                _viewportSize.height,
                                (height, rect) => math.max(height, rect.bottom + 8),
                              ),
                            );
                            _requestSpread();
                            return InteractiveViewer(
                              transformationController: _transform,
                              constrained: false,
                              minScale: 1,
                              maxScale: 4,
                              trackpadScrollCausesScale: false,
                              panEnabled: _active,
                              scaleEnabled: _active,
                              onInteractionUpdate: (_) {
                                if ((_zoom - _lastReportedZoom).abs() > 0.001) {
                                  _revealZoom();
                                }
                              },
                              onInteractionEnd: (_) {
                                if (_active && _ready) {
                                  // Persist the exact final scale even when the
                                  // last difference was below the zoom-bar slop.
                                  _lastReportedZoom = _zoom;
                                  widget.tab.zoom = _zoom;
                                }
                              },
                              child: SizedBox.fromSize(
                                size: _spreadCanvas,
                                child: Stack(
                                  children: [
                                    for (final page in pages)
                                      Positioned.fromRect(
                                        key: ValueKey(page),
                                        rect: rects[page]!,
                                        child: ExternalRasterPage(
                                          window: _window!,
                                          page: page,
                                        ),
                                      ),
                                  ],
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
                  ),
          ),
        ],
      ),
    );
  }
}

/// Indexed page navigation; opening the pane never renders or scans a book.
class _ExternalPageNavigation extends StatefulWidget {
  const _ExternalPageNavigation({required this.pageCount, required this.page,
    required this.onNavigate});
  final int pageCount;
  final int page;
  final ValueChanged<int> onNavigate;

  @override
  State<_ExternalPageNavigation> createState() => _ExternalPageNavigationState();
}

class _ExternalPageNavigationState extends State<_ExternalPageNavigation> {
  static const _rowExtent = 48.0;
  late final ScrollController _scroll = ScrollController(
    initialScrollOffset: (widget.page - 1) * _rowExtent,
    keepScrollOffset: false,
  );

  @override
  void didUpdateWidget(covariant _ExternalPageNavigation oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.page == widget.page) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || !_scroll.hasClients || !_scroll.position.hasContentDimensions) return;
      final pos = _scroll.position;
      final top = (widget.page - 1) * _rowExtent;
      if (top < pos.pixels || top + _rowExtent > pos.pixels + pos.viewportDimension) {
        _scroll.jumpTo((top - pos.viewportDimension / 2).clamp(0.0, pos.maxScrollExtent).toDouble());
      }
    });
  }

  @override
  void dispose() {
    _scroll.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => Column(
    children: [
      Expanded(
        child: ListView.builder(
          controller: _scroll,
          itemCount: widget.pageCount,
          itemExtent: _rowExtent,
          itemBuilder: (context, index) => NavTreeTile.heading(
            title: 'עמוד ${index + 1}',
            level: 0,
            isSelected: widget.page == index + 1,
            focusOnTap: true,
            onTap: () => widget.onNavigate(index + 1),
          ),
        ),
      ),
    ],
  );
}


/// A virtualized thumbnail list. Only visible rows are submitted to the
/// session's shared raster pump; no additional native session is opened.
class _ExternalThumbnailList extends StatefulWidget {
  const _ExternalThumbnailList({
    required this.window, required this.pageCount, required this.page,
    required this.active, required this.onNavigate,
  });
  final ExternalRasterWindow window;
  final int pageCount;
  final int page;
  final bool active;
  final ValueChanged<int> onNavigate;

  @override
  State<_ExternalThumbnailList> createState() => _ExternalThumbnailListState();
}

class _ExternalThumbnailListState extends State<_ExternalThumbnailList> {
  static const _extent = 224.0;
  late final ScrollController _scroll = ScrollController(
    initialScrollOffset: (widget.page - 1) * _extent,
    keepScrollOffset: false,
  );
  bool _scheduled = false;
  bool _followPage = false;

  @override
  void initState() {
    super.initState();
    _scroll.addListener(_schedule);
  }

  @override
  void didUpdateWidget(covariant _ExternalThumbnailList oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.page != oldWidget.page) _followPage = true;
    _schedule();
  }

  void _schedule() {
    if (_scheduled) return;
    _scheduled = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _scheduled = false;
      if (!mounted || !widget.active || !_scroll.hasClients ||
          !_scroll.position.hasContentDimensions) {
        return;
      }
      final pos = _scroll.position;
      if (_followPage) {
        _followPage = false;
        final top = (widget.page - 1) * _extent;
        if (top < pos.pixels || top + _extent > pos.pixels + pos.viewportDimension) {
          _scroll.jumpTo(top.clamp(0.0, pos.maxScrollExtent).toDouble());
        }
      }
      final first = (pos.pixels / _extent).floor().clamp(0, widget.pageCount - 1);
      final last = ((pos.pixels + pos.viewportDimension) / _extent).ceil()
          .clamp(first + 1, widget.pageCount);
      final pages = [
        for (var index = first; index < last &&
            index < first + ExternalRasterWindow.maxThumbnails; index++)
          index + 1,
      ];
      widget.window.showThumbnails(pages);
    });
    WidgetsBinding.instance.ensureVisualUpdate();
  }

  @override
  void dispose() {
    _scroll.removeListener(_schedule);
    _scroll.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    _schedule();
    return ListView.builder(
      controller: _scroll,
      itemExtent: _extent,
      itemCount: widget.pageCount,
      itemBuilder: (context, index) {
        final page = index + 1;
        final selected = widget.page == page;
        return Padding(
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 4),
          child: Material(
            color: selected ? Theme.of(context).colorScheme.secondaryContainer
                : Colors.transparent,
            borderRadius: BorderRadius.circular(8),
            child: InkWell(
              borderRadius: BorderRadius.circular(8),
              onTap: () => widget.onNavigate(page),
              child: Column(
                children: [
                  Expanded(
                    child: AnimatedBuilder(
                      animation: widget.window,
                      builder: (context, _) {
                        final image = widget.window.thumbnailFor(page);
                        if (image != null) {
                          return RawImage(image: image, fit: BoxFit.contain);
                        }
                        return Center(child: Icon(widget.window.thumbnailFailed(page)
                            ? Icons.broken_image_outlined : Icons.description_outlined));
                      },
                    ),
                  ),
                  Padding(
                    padding: const EdgeInsets.all(6),
                    child: Text('עמוד $page'),
                  ),
                ],
              ),
            ),
          ),
        );
      },
    );
  }
}
