import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:otzaria/book_common/models/reading_history_stacks.dart';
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
  double zoom;
  ExternalScrollAnchor? scrollAnchor;

  /// Normalized physical-left position within the continuous scroll extent.
  double continuousHorizontalFraction;
  final _back = <int>[];
  final _forward = <int>[];
  final _pageNavigationRequests = ValueNotifier<int>(0);

  /// בקשת ניווט חיצונית — למשל מסימניה — גם כשהטאב כבר מוצג.
  ValueListenable<int> get pageNavigationRequests => _pageNavigationRequests;

  void requestPageNavigation(int page) {
    if (page < 1) throw ArgumentError.value(page);
    if (page == pageNumber) return;
    rememberNavigation();
    pageNumber = page;
    scrollAnchor = null;
    _pageNavigationRequests.value++;
  }

  @override
  void dispose() {
    _pageNavigationRequests.dispose();
    super.dispose();
  }

  bool get canGoBack => _back.isNotEmpty;
  bool get canGoForward => _forward.isNotEmpty;

  void rememberNavigation() {
    _push(_back, pageNumber);
    _forward.clear();
  }

  int? takePreviousPage(int count) => _travel(_back, _forward, count);
  int? takeNextPage(int count) => _travel(_forward, _back, count);

  int? _travel(List<int> from, List<int> to, int count) {
    while (from.isNotEmpty) {
      final target = from.removeLast();
      if (target == pageNumber || target > count) continue;
      _push(to, pageNumber);
      return target;
    }
    return null;
  }

  static void _push(List<int> stack, int page) {
    if (stack.lastOrNull == page) return;
    if (stack.length >= 50) stack.removeAt(0);
    stack.add(page);
  }

  Map<String, Object>? navigationHistoryToJson() => encodeReadingHistory(
    back: _back, forward: _forward, at: () => pageNumber,
    encode: (page) => page,
  );

  void restoreNavigationHistory(Object? json, {bool asNewJump = false}) {
    final stacks = decodeReadingHistory<int>(
      json,
      (value) => value is int && value > 0 && value <= ExternalPageSession.maxPageCount
          ? value
          : null,
      asNewJump: asNewJump,
    );
    if (stacks == null) return;
    _back..clear()..addAll(stacks.back);
    _forward..clear()..addAll(stacks.forward);
  }

  /// Runtime-only evidence that the reader opened while visible.
  bool wasRead = false;

  String get readingBookKey => externalReaderBookKey(readerId, request);

  ExternalReaderTab({
    required this.readerId,
    required this.request,
    this.pageNumber = 1,
    this.layoutMode = ExternalReaderLayoutMode.continuous,
    this.fitWidth = false,
    double zoom = 1,
    this.scrollAnchor,
    double continuousHorizontalFraction = 0.5,
    super.isPinned,
  }) : zoom = _validZoom(zoom),
       continuousHorizontalFraction =
           _validHorizontalFraction(continuousHorizontalFraction),
       super(request.title) {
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
      zoom: _validZoom(json['zoom']),
      scrollAnchor: _readAnchor(json['scrollAnchor']),
      continuousHorizontalFraction: _validHorizontalFraction(
        json['continuousHorizontalFraction'],
      ),
      isPinned: json['isPinned'] == true,
    );
    tab.title = json['title'] as String? ?? tab.request.title;
    tab.historySlot = json['historySlot'] as String?;
    tab.restoreNavigationHistory(json['navigationHistory']);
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
    'zoom': zoom,
    if (scrollAnchor != null) 'scrollAnchor': _anchorJson(scrollAnchor!),
    if (continuousHorizontalFraction != 0.5)
      'continuousHorizontalFraction': continuousHorizontalFraction,
    'navigationHistory': ?navigationHistoryToJson(),
    'isPinned': isPinned,
    'historySlot': ?historySlot,
  };
}

typedef ExternalScrollAnchor = ({int page, double fraction});

double _validZoom(Object? value) =>
    value is num && value.isFinite && value >= 1 && value <= 4
        ? value.toDouble()
        : 1.0;

double _validHorizontalFraction(Object? value) =>
    value is num && value.isFinite && value >= 0 && value <= 1
        ? value.toDouble()
        : 0.5;

ExternalScrollAnchor? _readAnchor(Object? value) {
  if (value is! Map) return null;
  final page = value['page'];
  final fraction = value['fraction'];
  if (page is! int || page < 1 || fraction is! num ||
      !fraction.isFinite || fraction < -1 || fraction > 2) {
    return null;
  }
  return (page: page, fraction: fraction.toDouble());
}

Map<String, dynamic> _anchorJson(ExternalScrollAnchor anchor) => {
  'page': anchor.page,
  'fraction': anchor.fraction,
};

String externalReaderBookKey(String readerId, ExternalReaderRequest request) =>
    'external-reader:${jsonEncode([readerId, request.provider, request.bookUid])}';

/// Immutable persisted reading target. Contains catalog identity only.
class ExternalReaderHistory {
  const ExternalReaderHistory({
    required this.readerId,
    required this.request,
    required this.layoutMode,
    required this.fitWidth,
    this.zoom = 1,
    this.scrollAnchor,
    this.continuousHorizontalFraction = 0.5,
  });

  factory ExternalReaderHistory.fromTab(ExternalReaderTab tab) =>
      ExternalReaderHistory(
        readerId: tab.readerId,
        request: tab.request,
        layoutMode: tab.layoutMode,
        fitWidth: tab.fitWidth,
        zoom: tab.zoom,
        scrollAnchor: tab.scrollAnchor,
        continuousHorizontalFraction: tab.continuousHorizontalFraction,
      );

  factory ExternalReaderHistory.fromJson(Map<String, dynamic> json) {
    final tab = ExternalReaderTab.fromJson(json);
    return ExternalReaderHistory.fromTab(tab);
  }

  final String readerId;
  final ExternalReaderRequest request;
  final ExternalReaderLayoutMode layoutMode;
  final bool fitWidth;
  final double zoom;
  final ExternalScrollAnchor? scrollAnchor;
  final double continuousHorizontalFraction;

  String get readingBookKey => externalReaderBookKey(readerId, request);

  Map<String, dynamic> toJson() => {
    'readerId': readerId,
    'request': request.toJson(),
    'layoutMode': layoutMode.name,
    'fitWidth': fitWidth,
    'zoom': zoom,
    if (scrollAnchor != null) 'scrollAnchor': _anchorJson(scrollAnchor!),
    if (continuousHorizontalFraction != 0.5)
      'continuousHorizontalFraction': continuousHorizontalFraction,
  };

  ExternalReaderTab open(int page, {String? historySlot}) => ExternalReaderTab(
    readerId: readerId,
    request: request,
    pageNumber: page < 1 ? 1 : page,
    layoutMode: layoutMode,
    fitWidth: fitWidth,
    zoom: zoom,
    scrollAnchor: scrollAnchor,
    continuousHorizontalFraction: continuousHorizontalFraction,
  )..historySlot = historySlot;
}
