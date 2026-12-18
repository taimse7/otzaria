import 'package:otzaria/bookmarks/models/bookmark.dart';
import 'package:otzaria/bookmarks/utils/bookmark_from_tab.dart';
import 'package:otzaria/tabs/bloc/tabs_event.dart';

/// Both history surfaces use the same policy. External documents reuse a live
/// reader by stable identity and navigate to the saved page; ordinary books
/// retain their existing history-slot semantics.
OpenOrFocusTab historyOpenEvent(
  Bookmark bookmark, {
  double? screenWidth,
  String? targetTitle,
}) {
  final isExternal = bookmark.externalReader != null;
  return OpenOrFocusTab(
    tabFromBookmark(bookmark, screenWidth: screenWidth),
    targetTitle: targetTitle,
    navigateToPositionIfReused: isExternal,
    matchHistorySlot:
        !isExternal &&
        !bookmark.isSearch &&
        bookmark.targetKind == BookmarkTargetKind.book,
  );
}
