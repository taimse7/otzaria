import 'package:flutter/material.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:otzaria/theme/app_tokens.dart';
import 'package:otzaria/theme/layout_tokens.dart';
import 'package:fluentui_system_icons/fluentui_system_icons.dart';
import 'package:otzaria/widgets/dialogs/app_dialog_frame.dart';
import 'package:otzaria_icons/otzaria_icons.dart';
import 'package:otzaria/widgets/misc/rtl_icon.dart';

import '../../models/books.dart';
import '../../utils/navigation/otzar_utils.dart';
import '../../core/ui_snack.dart';
import '../bloc/library_bloc.dart';
import '../bloc/library_event.dart';

import 'package:otzaria/bookmarks/models/bookmark.dart';
import 'package:otzaria/bookmarks/utils/bookmark_from_tab.dart';
import 'package:otzaria/core/error_log_file.dart';
import 'package:otzaria/core/windowing/app_window_keys.dart';
import 'package:otzaria/core/messages/library_messages.dart';
import 'package:otzaria/core/messages/common_messages.dart';
import 'package:otzaria/data/data_providers/external_catalog_mapper.dart';
import 'package:otzaria/external_reader/external_page_reader.dart';
import 'package:otzaria/history/bloc/history_bloc.dart';
import 'package:otzaria/navigation/bloc/navigation_bloc.dart';
import 'package:otzaria/tabs/bloc/tabs_bloc.dart';
import 'package:otzaria/tabs/models/external_reader_tab.dart';
import 'package:otzaria/utils/navigation/book_open_coordinator.dart';
import 'package:otzaria/library/services/hebrew_books_download_service.dart';
import 'package:otzaria/plugins/models/plugin_book_identity.dart';
import 'package:otzaria/plugins/models/plugin_context_menu_item.dart';
import 'package:otzaria/plugins/services/context_menu_registry.dart';
import 'package:otzaria/plugins/services/plugin_runtime_dispatcher.dart';
import 'package:otzaria/plugins/utils/plugin_context_menu_entries.dart';
import 'package:otzaria/plugins/utils/plugin_icon_resolver.dart';
import 'package:otzaria/settings/engine/settings_bloc.dart';
import 'package:otzaria/settings/services/safer_mode_guard.dart';
import 'package:otzaria/utils/file/save_file_with_extension.dart';
import 'package:otzaria/widgets/feedback/loading_indicator.dart';
import 'package:otzaria/widgets/widgets_exports.dart';

class OtzarBookDialog extends StatefulWidget {
  final ExternalLibraryBook book;

  /// Optional explicit reading location from a history entry.
  final Bookmark? historyEntry;
  final VoidCallback? onNativeOpened;

  const OtzarBookDialog({
    super.key,
    required this.book,
    this.historyEntry,
    this.onNativeOpened,
    this.localAvailabilityForTesting,
    this.readerRegistryForTesting,
    this.openNativeTabForTesting,
  });

  /// Allows deterministic dialog tests without probing the host's installation.
  @visibleForTesting
  final Future<(bool, bool)>? localAvailabilityForTesting;

  @visibleForTesting
  final ExternalPageReaderRegistry? readerRegistryForTesting;

  @visibleForTesting
  final void Function(ExternalReaderTab)? openNativeTabForTesting;

  @override
  State<OtzarBookDialog> createState() => _OtzarBookDialogState();
}

class _OtzarBookDialogState extends State<OtzarBookDialog> {
  /// (פתיחה מקומית אפשרית, הספר קיים מקומית) — נבדק פעם אחת, לא בכל בנייה.
  late final Future<(bool, bool)> _localAvailability;
  ExternalReaderRequest? _nativeRequest;
  List<String> _availableReaders = const [];
  int _availabilityGeneration = 0;
  bool _openingNative = false;

  ExternalPageReaderRegistry get _readerRegistry =>
      widget.readerRegistryForTesting ?? ExternalPageReaderRegistry.instance;

  ExternalLibraryBook get book => widget.book;

  bool get _isHebrewBook =>
      ExternalCatalogMapper.catalogFromLinkOrId(
        link: book.link,
        externalLibraryId: book.externalLibraryId,
      ) ==
      ExternalCatalogType.hebrew;

  @override
  void initState() {
    super.initState();
    _readerRegistry.addListener(_refreshNativeAvailability);
    _refreshNativeAvailability();
    _localAvailability = widget.localAvailabilityForTesting ??
        (_isHebrewBook
            ? Future.value((false, false))
            : Future.wait([
                OtzarUtils.canLaunchLocally(),
                OtzarUtils.checkBookExistence(book.id!),
              ]).then((results) => (results[0], results[1])));
  }

  @override
  void dispose() {
    _availabilityGeneration++;
    _readerRegistry.removeListener(_refreshNativeAvailability);
    super.dispose();
  }

  void _refreshNativeAvailability() {
    final generation = ++_availabilityGeneration;
    ExternalReaderRequest? request;
    try {
      request = ExternalReaderRequest.fromBook(book);
    } on FormatException {
      // Catalog entries without a supported identity cannot use a native reader.
    }
    setState(() {
      _nativeRequest = request;
      _availableReaders = const [];
      _openingNative = false;
    });
    if (request == null) return;
    final target = request;
    for (final readerId in _readerRegistry.localReaderIds(target.provider)) {
      _readerRegistry.isLocallyAvailable(readerId, target).then((available) {
        if (!mounted || generation != _availabilityGeneration || !available) {
          return;
        }
        setState(() => _availableReaders = [..._availableReaders, readerId]);
      });
    }
  }

  Future<void> _openNative(String readerId) async {
    final request = _nativeRequest;
    if (request == null || _openingNative ||
        !_availableReaders.contains(readerId)) {
      return;
    }
    final generation = _availabilityGeneration;
    final openForTesting = widget.openNativeTabForTesting;
    final coordinator = openForTesting == null
        ? BookOpenCoordinator(
            tabsBloc: context.read<TabsBloc>(),
            historyBloc: context.read<HistoryBloc>(),
            navigationBloc: context.read<NavigationBloc>(),
            fromLibrary: widget.historyEntry == null,
          )
        : null;
    setState(() => _openingNative = true);
    final available = await _readerRegistry.isLocallyAvailable(readerId, request);
    if (!mounted || generation != _availabilityGeneration) return;
    setState(() {
      _openingNative = false;
      if (!available) {
        _availableReaders = _availableReaders.where((id) => id != readerId).toList();
      }
    });
    if (!available || ModalRoute.of(context)?.isCurrent != true) return;
    final saved = widget.historyEntry;
    final external = saved?.externalReader;
    final resume = external != null &&
        external.readingBookKey == externalReaderBookKey(readerId, request) &&
        external.request.catalogId == request.catalogId;
    final tab = saved != null && resume
        ? tabFromBookmark(saved) as ExternalReaderTab
        : ExternalReaderTab(readerId: readerId, request: request);
    tab.title = request.title;
    final onNativeOpened = widget.onNativeOpened;
    Navigator.of(context).pop();
    if (openForTesting != null) {
      openForTesting(tab);
    } else {
      coordinator!.openTab(
        tab,
        matchBookOnly: true,
        navigateToPositionIfReused: resume,
      );
    }
    onNativeOpened?.call();
  }

  @override
  Widget build(BuildContext context) {
    final isOfflineMode = context.select<SettingsBloc, bool>(
      (bloc) => bloc.state.isOfflineMode,
    );
    return ListenableBuilder(
      listenable: ContextMenuRegistry.instance,
      builder: (context, _) => _buildDialog(context, isOfflineMode),
    );
  }

  Widget _buildDialog(BuildContext context, bool isOfflineMode) {
    return FutureBuilder<(bool, bool)>(
      future: _localAvailability,
      builder: (context, snapshot) {
        final loading = snapshot.connectionState == ConnectionState.waiting;
        final (canLaunchLocally, bookExists) = snapshot.data ?? (false, false);
        final actions = <Widget>[
          ActionButton.neutral(
            onPressed: () => Navigator.of(context).pop(),
            text: 'סגור',
          ),
          ..._buildActions(
            context,
            canLaunchLocally,
            bookExists,
            isOfflineMode,
          ),
          for (final readerId in _availableReaders)
            ActionButton.recommended(
              key: ValueKey(('native-local-reader', readerId)),
              icon: OtzariaIcons.book_24_regular,
              text: _availableReaders.length == 1
                  ? 'פתח באוצריא מקומית'
                  : 'פתח באוצריא מקומית ($readerId)',
              onPressed: _openingNative ? null : () => _openNative(readerId),
            ),
        ];
        // Four actions need more room. Keep the existing responsive wrapping
        // and avoid the large dialog's fullscreen behavior in short windows.
        final wideActions = actions.length >= 4 &&
            MediaQuery.sizeOf(context).width >= 760 &&
            !WindowClass.isShortOf(context);
        return AppDialogFrame(
          title: book.title,
          icon: OtzariaIcons.book_24_regular,
          size: wideActions ? AppDialogSize.large : AppDialogSize.medium,
          maxWidth: wideActions ? 1000.0 : null,
          scrollable: !loading,
          actions: actions,
          child: loading
              ? const Padding(
                  padding: EdgeInsets.all(AppTokens.spaceXL),
                  child: Center(heightFactor: 1, child: LoadingIndicator()),
                )
              : Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: <Widget>[
                    _buildInfoRow(
                      context,
                      FluentIcons.document_text_24_regular,
                      'תיאור',
                      book.heShortDesc ?? 'לא קיים',
                    ),
                    _buildInfoRow(
                      context,
                      OtzariaIcons.person_24_regular,
                      'מחבר',
                      book.author ?? 'לא ידוע',
                    ),
                    _buildInfoRow(
                      context,
                      FluentIcons.location_24_regular,
                      'מקום הדפסה',
                      book.pubPlace ?? 'לא ידוע',
                    ),
                    _buildInfoRow(
                      context,
                      OtzariaIcons.calendar_24_regular,
                      'שנת הדפסה',
                      book.pubDate ?? 'לא ידוע',
                    ),
                    _buildInfoRow(
                      context,
                      FluentIcons.apps_24_regular,
                      'נושאים',
                      book.topics,
                    ),
                  ],
                ),
        );
      },
    );
  }

  Widget _buildInfoRow(
    BuildContext context,
    IconData icon,
    String label,
    String value,
  ) {
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 8.0),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          RtlIcon(
            icon,
            size: AppTokens.iconMD,
            color: Theme.of(context).colorScheme.secondary,
          ),
          const SizedBox(width: 10),
          Expanded(
            child: RichText(
              textScaler: MediaQuery.textScalerOf(context),
              text: TextSpan(
                style: Theme.of(context).textTheme.bodyMedium,
                children: [
                  TextSpan(
                    text: '$label: ',
                    style: const TextStyle(fontWeight: FontWeight.bold),
                  ),
                  TextSpan(text: value),
                ],
              ),
            ),
          ),
        ],
      ),
    );
  }

  List<Widget> _buildExternalPluginActions(BuildContext context) => [
    for (final (pluginId, item) in
        ContextMenuRegistry.instance.externalBookActions(book))
      ActionButton.neutral(
        key: ValueKey((pluginId, item.id)),
        text: item.label,
        icon: pluginIconFromName(item.icon),
        onPressed: () => _openExternalPluginAction(context, pluginId, item),
      ),
  ];

  Future<void> _openExternalPluginAction(
    BuildContext context,
    String pluginId,
    PluginContextMenuItem item,
  ) async {
    // The plugin may have been removed or its registration updated while the
    // dialog was open. Never dispatch an outdated or hidden action.
    if (!ContextMenuRegistry.instance.externalBookActions(book).any(
      (record) => record.$1 == pluginId && identical(record.$2, item),
    )) {
      return;
    }
    final selection = PluginBookIdentity.externalSelectionOf(book);
    if (selection == null) return;
    final viewId = View.of(context).viewId;
    final windowKeys = AppWindowKeys.of(context);
    Navigator.of(context).pop();
    await dispatchPluginContextMenuItemClick(
      dispatcher: PluginRuntimeDispatcher.instance,
      viewId: viewId,
      windowKeys: windowKeys,
      pluginId: pluginId,
      item: item,
      selection: selection,
    );
  }

  /// הפעולות אחרי "סגור": הורדה, פתיחה באתר, פעולות תוספים, ופתיחה מקומית.
  List<Widget> _buildActions(
    BuildContext context,
    bool canLaunchLocally,
    bool bookExists,
    bool isOfflineMode,
  ) {
    return <Widget>[
      if (_isHebrewBook && book.id != null)
        Visibility(
          visible: !isOfflineMode,
          // ההורדה ממשיכה גם כשהכפתור מוסתר; אסור לאבד את מצבה.
          maintainState: true,
          child: _HebrewBookDownloadButton(bookId: book.id!),
        ),
      ActionButton.neutral(
        icon: FluentIcons.open_24_regular,
        text: 'פתח באתר',
        onPressed: () async {
          Navigator.of(context).pop();
          if (await OtzarUtils.launchOtzarWeb(book.link)) {
            // Success
          } else {
            UiSnack.showError(LibraryMessages.cannotOpenLinkInBrowser);
          }
        },
      ),
      ..._buildExternalPluginActions(context),
      if (canLaunchLocally && bookExists)
        ActionButton.recommended(
          icon: FluentIcons.desktop_24_regular,
          text: 'פתח מקומית',
          onPressed: () {
            Navigator.of(context).pop();
            OtzarUtils.launchOtzarLocal(book.id!);
          },
        ),
    ];
  }
}

class _HebrewBookDownloadButton extends StatefulWidget {
  final int bookId;

  const _HebrewBookDownloadButton({required this.bookId});

  @override
  State<_HebrewBookDownloadButton> createState() =>
      _HebrewBookDownloadButtonState();
}

class _HebrewBookDownloadButtonState extends State<_HebrewBookDownloadButton> {
  bool _isDownloading = false;
  bool _waitingForWifi = false;
  int? _percent;

  @override
  Widget build(BuildContext context) {
    final label = _waitingForWifi
        ? CommonMessages.waitingForWifi
        : _isDownloading
        ? (_percent == null ? 'מוריד...' : 'מוריד... $_percent%')
        : 'הורדת הקובץ';
    return ActionButton.neutral(
      text: label,
      icon: FluentIcons.arrow_download_24_regular,
      isLoading: _isDownloading && !_waitingForWifi,
      onPressed: _isDownloading ? null : _download,
    );
  }

  Future<void> _download() async {
    final folder = HebrewBooksDownloadService.configuredFolder();
    if (folder == null && !await verifySaferModePassword(context)) return;
    if (!mounted || context.read<SettingsBloc>().state.isOfflineMode) return;
    // נלכד מראש: ההורדה ממשיכה גם אם הדיאלוג נסגר באמצע.
    final libraryBloc = context.read<LibraryBloc>();

    setState(() {
      _isDownloading = true;
      _percent = null;
    });
    final service = HebrewBooksDownloadService();
    try {
      void onWaitingForWifi() {
        if (mounted) setState(() => _waitingForWifi = true);
      }

      void onProgress(int received, int? total) {
        if (!mounted) return;
        if (_waitingForWifi) setState(() => _waitingForWifi = false);
        if (total == null || total <= 0) return;
        final percent = (received * 100 ~/ total).clamp(0, 100);
        if (percent == _percent) return;
        setState(() => _percent = percent);
      }

      String? savedPath;
      HebrewBookDownload? result;
      if (folder != null) {
        savedPath = await service.downloadToFolder(
          widget.bookId,
          folder,
          onWaitingForWifi: onWaitingForWifi,
          onProgress: onProgress,
        );
      } else {
        result = await service.download(
          widget.bookId,
          onWaitingForWifi: onWaitingForWifi,
          onProgress: onProgress,
        );
        savedPath = await HebrewBooksDownloadService.saveToConfiguredFolder(
          widget.bookId,
          result.bytes,
        );
      }

      if (savedPath != null && !libraryBloc.isClosed) {
        libraryBloc.add(const ExternalBooksChanged());
      }
      if (savedPath == null && result != null) {
        savedPath = await saveFileWithExtension(
          fileName: result.fileName,
          extension: 'pdf',
          bytes: result.bytes,
          context: mounted ? context : null,
          directoryPurpose: 'hebrewbooks.download',
        );
      }

      if (savedPath == null) {
        UiSnack.show(LibraryMessages.hebrewBookDownloadCanceled);
        return;
      }
      UiSnack.show(LibraryMessages.hebrewBookDownloaded(savedPath));
    } on HebrewBookDownloadStatusException catch (e) {
      UiSnack.showError(
        LibraryMessages.hebrewBookDownloadServerError(e.statusCode),
      );
    } catch (e, stackTrace) {
      try {
        ErrorLogFile.appendInBackground(
          title: 'כשל הורדת ספר היברובוקס',
          error: e,
          stackTrace: stackTrace,
          details: {'bookId': '${widget.bookId}'},
        );
      } catch (_) {}
      UiSnack.showError(LibraryMessages.hebrewBookDownloadError);
    } finally {
      service.dispose();
      if (mounted) {
        setState(() {
          _isDownloading = false;
          _waitingForWifi = false;
          _percent = null;
        });
      }
    }
  }
}
