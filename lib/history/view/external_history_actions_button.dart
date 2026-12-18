import 'package:fluentui_system_icons/fluentui_system_icons.dart';
import 'package:flutter/material.dart';
import 'package:otzaria/bookmarks/models/bookmark.dart';
import 'package:otzaria/external_catalog/repository/external_catalog_repository.dart';
import 'package:otzaria/external_reader/external_page_reader.dart';
import 'package:otzaria/library/view/otzar_book_dialog.dart';
import 'package:otzaria/models/books.dart';
import 'package:otzaria/plugins/models/plugin_book_identity.dart';
import 'package:otzaria/widgets/controls/action_buttons.dart';
import 'package:otzaria/widgets/controls/app_icon_button.dart';
import 'package:otzaria/widgets/dialogs/app_dialog_frame.dart';
import 'package:otzaria/widgets/dialogs/dialog_teardown.dart';
import 'package:otzaria/widgets/feedback/loading_indicator.dart';
import 'package:otzaria/widgets/feedback/otzaria_error_state.dart';
import 'package:otzaria_icons/otzaria_icons.dart';

typedef ExternalHistoryBookLookup =
    Future<ExternalLibraryBook?> Function(ExternalReaderRequest request);

/// Opens the usual catalog action dialog; the row itself still opens the
/// saved reading position without requiring the catalog.
class ExternalHistoryActionsButton extends StatelessWidget {
  const ExternalHistoryActionsButton({
    super.key,
    required this.bookmark,
    this.lookupForTesting,
  });

  final Bookmark bookmark;
  @visibleForTesting
  final ExternalHistoryBookLookup? lookupForTesting;

  @override
  Widget build(BuildContext context) {
    return AppIconButton(
      icon: const Icon(FluentIcons.more_horizontal_24_regular),
      tooltip: 'פעולות ספר',
      size: AppIconButtonSize.small,
      onPressed: () => _showActions(context),
    );
  }

  Future<void> _showActions(BuildContext context) async {
    final sourceRoute = ModalRoute.of(context);
    if (sourceRoute?.isCurrent != true) return;
    final sourceNavigator = Navigator.of(context);
    var openedNative = false;
    await showDialogUntilTornDown<void>(
      context: context,
      builder: (_) => ExternalHistoryBookDialog(
        bookmark: bookmark,
        lookup: lookupForTesting,
        onNativeOpened: () {
          openedNative = true;
        },
      ),
    );
    // A virtualized row may disappear while the dialog is open. Use its
    // original route, and never pop a newer or unrelated route.
    if (openedNative &&
        sourceNavigator.mounted &&
        sourceRoute is DialogRoute &&
        sourceRoute.isCurrent &&
        identical(sourceRoute.navigator, sourceNavigator)) {
      sourceNavigator.pop();
    }
  }
}

/// Single route: loading/error and the resolved dialog share its lifecycle.
class ExternalHistoryBookDialog extends StatefulWidget {
  const ExternalHistoryBookDialog({
    super.key,
    required this.bookmark,
    this.onNativeOpened,
    this.lookup,
  });

  final Bookmark bookmark;
  final VoidCallback? onNativeOpened;
  final ExternalHistoryBookLookup? lookup;

  @override
  State<ExternalHistoryBookDialog> createState() =>
      _ExternalHistoryBookDialogState();
}

class _ExternalHistoryBookDialogState extends State<ExternalHistoryBookDialog> {
  late final Future<ExternalLibraryBook?> _book;

  @override
  void initState() {
    super.initState();
    _book = _resolve();
  }

  Future<ExternalLibraryBook?> _resolve() async {
    final request = widget.bookmark.externalReader?.request;
    if (request == null) return null;
    final id = int.tryParse(request.catalogId);
    if (id == null || id <= 0) return null;
    final lookup = widget.lookup;
    final book = await (lookup != null
        ? lookup(request)
        : ExternalCatalogRepository.instance.getExternalBookById(
            provider: request.provider,
            id: id,
          ));
    if (book == null || book.link.isEmpty || book.title.trim().isEmpty) {
      return null;
    }
    // Never present actions for an entry returned under the wrong provider,
    // numeric ID or canonical identity, even if the title looks identical.
    final identity = PluginBookIdentity.externalOf(book);
    if (identity == null ||
        identity.provider != request.provider ||
        identity.id != id ||
        book.id != id ||
        PluginBookIdentity.uidOf(book) != request.bookUid) {
      return null;
    }
    return book;
  }

  @override
  Widget build(BuildContext context) {
    return FutureBuilder<ExternalLibraryBook?>(
      future: _book,
      builder: (context, snapshot) {
        final book = snapshot.data;
        if (snapshot.connectionState == ConnectionState.done && book != null) {
          return OtzarBookDialog(
            book: book,
            historyEntry: widget.bookmark,
            onNativeOpened: widget.onNativeOpened,
          );
        }
        return AppDialogFrame(
          title: widget.bookmark.book.title,
          icon: OtzariaIcons.book_24_regular,
          actions: [
            ActionButton.neutral(
              text: 'סגור',
              onPressed: () => Navigator.of(context).pop(),
            ),
          ],
          child: snapshot.connectionState == ConnectionState.waiting
              ? const Center(
                  heightFactor: 1,
                  child: LoadingIndicator(message: 'טוען פרטי ספר'),
                )
              : const OtzariaErrorState(
                  title: 'לא ניתן לטעון את פרטי הספר מהקטלוג',
                  details: 'אפשר לפתוח את מקום הקריאה ישירות מההיסטוריה.',
                  isCompact: true,
                  scrollable: false,
                ),
        );
      },
    );
  }
}
