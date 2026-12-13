import 'dart:convert';

import 'package:otzaria/external_reader/external_page_reader.dart';
import 'package:otzaria/external_reader/external_reader_layout.dart';
import 'package:otzaria/tabs/models/tab.dart';

/// Native reading tab, not a ToolTab and not a PdfBookTab. Persist only catalog
/// identity and reading position; each mounted view opens its own session.
class ExternalReaderTab extends OpenedTab {
  final String readerId;
  final ExternalReaderRequest request;
  int pageNumber;
  ExternalReaderLayoutMode layoutMode;
  bool fitWidth;

  /// Runtime-only evidence that the reader opened while visible.
  bool wasRead = false;

  String get readingBookKey => externalReaderBookKey(readerId, request);

  ExternalReaderTab({
    required this.readerId,
    required this.request,
    this.pageNumber = 1,
    this.layoutMode = ExternalReaderLayoutMode.continuous,
    this.fitWidth = false,
    super.isPinned,
  }) : super(request.title) {
    if (readerId.trim().isEmpty || pageNumber < 1) {
      throw const FormatException('Invalid external reading tab');
    }
  }

  factory ExternalReaderTab.fromJson(Map<String, dynamic> json) {
    final tab = ExternalReaderTab(
      readerId: json['readerId'] as String,
      request: ExternalReaderRequest.fromJson(
        Map<String, dynamic>.from(json['request'] as Map),
      ),
      pageNumber: json['pageNumber'] as int? ?? 1,
      layoutMode: ExternalReaderLayoutMode.values.firstWhere(
        (mode) => mode.name == json['layoutMode'],
        orElse: () => ExternalReaderLayoutMode.continuous,
      ),
      fitWidth: json['fitWidth'] == true,
      isPinned: json['isPinned'] == true,
    );
    tab.title = json['title'] as String? ?? tab.request.title;
    tab.historySlot = json['historySlot'] as String?;
    return tab;
  }

  @override
  ExternalReaderTab clone() => ExternalReaderTab.fromJson(toJson());

  @override
  Map<String, dynamic> toJson() => {
    'type': 'ExternalReaderTab',
    'readerId': readerId,
    'request': request.toJson(),
    'title': title,
    'pageNumber': pageNumber,
    'layoutMode': layoutMode.name,
    'fitWidth': fitWidth,
    'isPinned': isPinned,
    if (historySlot != null) 'historySlot': historySlot,
  };
}

String externalReaderBookKey(String readerId, ExternalReaderRequest request) =>
    'external-reader:${jsonEncode([readerId, request.provider, request.bookUid])}';

/// Immutable persisted reading target. Contains catalog identity only.
class ExternalReaderHistory {
  const ExternalReaderHistory({
    required this.readerId,
    required this.request,
    required this.layoutMode,
    required this.fitWidth,
  });

  factory ExternalReaderHistory.fromTab(ExternalReaderTab tab) =>
      ExternalReaderHistory(
        readerId: tab.readerId,
        request: tab.request,
        layoutMode: tab.layoutMode,
        fitWidth: tab.fitWidth,
      );

  factory ExternalReaderHistory.fromJson(Map<String, dynamic> json) {
    final tab = ExternalReaderTab.fromJson(json);
    return ExternalReaderHistory.fromTab(tab);
  }

  final String readerId;
  final ExternalReaderRequest request;
  final ExternalReaderLayoutMode layoutMode;
  final bool fitWidth;

  String get readingBookKey => externalReaderBookKey(readerId, request);

  Map<String, dynamic> toJson() => {
    'readerId': readerId,
    'request': request.toJson(),
    'layoutMode': layoutMode.name,
    'fitWidth': fitWidth,
  };

  ExternalReaderTab open(int page, {String? historySlot}) => ExternalReaderTab(
    readerId: readerId,
    request: request,
    pageNumber: page < 1 ? 1 : page,
    layoutMode: layoutMode,
    fitWidth: fitWidth,
  )..historySlot = historySlot;
}
