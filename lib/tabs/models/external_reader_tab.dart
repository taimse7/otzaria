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
