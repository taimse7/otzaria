import 'dart:math' as math;
import 'dart:ui';

import 'package:otzaria/external_reader/external_page_reader.dart' show validExternalPageSize;

import 'package:otzaria/pdf_book/utils/pdf_spread_layout.dart';
import 'package:otzaria/pdf_book/utils/pdf_book_layout.dart' show kBookViewSpineGap;

/// Presentation state only. No dependency on a PDF document or PDF controller.
enum ExternalReaderLayoutMode { continuous, book, bookNoCover }

extension ExternalReaderLayoutModeX on ExternalReaderLayoutMode {
  bool get isBookView => this != ExternalReaderLayoutMode.continuous;
  bool get hasCover => this == ExternalReaderLayoutMode.book;

  List<int> pagesFor(int page, int count) {
    final range = pdfSpreadPageRange(
      page,
      bookView: isBookView,
      coverPage: hasCover,
      totalPages: count,
    );
    return [
      for (var i = range.startPage; i < range.endPageExclusive; i++) i,
    ];
  }

  int next(int page, int count) => isBookView
      ? pdfNextSpreadFocusPage(page, count, coverPage: hasCover) ?? page
      : math.min(page + 1, count);

  int previous(int page) => isBookView
      ? pdfPreviousSpreadFocusPage(page, coverPage: hasCover) ?? page
      : math.max(page - 1, 1);
}

/// A point in original page coordinates, independent of viewport scale.
/// Horizontal fractions outside the page describe the adjacent canvas margin.
typedef ExternalContinuousFocalAnchor = ({
  ({int page, double fraction}) vertical,
  double horizontalFraction,
});

/// A continuous view is indexed using page metrics, not rendered images.
/// Prefix offsets are computed once per viewport/zoom change. The viewport
/// locates visible pages by binary search instead of scanning all pages.
/// A minimum slot height bounds the number of visible images even for wide pages.
class ExternalContinuousLayout {
  ExternalContinuousLayout({
    required List<Size> pageSizes,
    required this.viewport,
    required this.zoom,
    this.fitWidth = false,
  }) : _pageRects = [],
       _offsets = [0.0] {
    if (pageSizes.isEmpty ||
        !viewport.width.isFinite ||
        !viewport.height.isFinite ||
        viewport.width <= 0 ||
        viewport.height <= 0 ||
        !zoom.isFinite ||
        zoom < 1 ||
        zoom > 4) {
      throw ArgumentError('Invalid external reader layout');
    }
    for (final size in pageSizes) {
      if (!validExternalPageSize(size)) {
        throw ArgumentError('Invalid external page size');
      }
      final widthScale = math.max(1.0, viewport.width - margin * 2) / size.width;
      final fit = fitWidth ? widthScale : math.min(
        widthScale,
        math.max(1.0, viewport.height - margin * 2) / size.height,
      );
      final pageWidth = size.width * fit * zoom;
      final pageHeight = size.height * fit * zoom;
      final extent = math.max(
        viewport.height / 2,
        pageHeight + margin * 2,
      );
      _pageRects.add(Rect.fromLTWH(
        (contentWidth - pageWidth) / 2,
        _offsets.last + (extent - pageHeight) / 2,
        pageWidth,
        pageHeight,
      ));
      _offsets.add(_offsets.last + extent);
    }
  }

  static const double margin = 8;
  final Size viewport;
  final double zoom;
  final bool fitWidth;
  final List<Rect> _pageRects;
  final List<double> _offsets;

  double get contentWidth => viewport.width * zoom;
  int get count => _pageRects.length;
  double extent(int index) => _offsets[index + 1] - _offsets[index];
  double offsetFor(int page) => _offsets[page.clamp(1, count) - 1];
  Rect pageRect(int index) => _pageRects[index];

  /// Anchor the viewport's upper edge to the original page coordinates.
  /// Fractions outside 0..1 represent the leading/trailing slot margins.
  ({int page, double fraction}) anchorAt(double offset) {
    final page = pageAt(offset);
    final rect = pageRect(page - 1);
    final start = offsetFor(page);
    final end = start + extent(page - 1);
    final y = offset.clamp(start, end).toDouble();
    final double fraction;
    if (y < rect.top) {
      fraction = (y - rect.top) / (rect.top - start);
    } else if (y > rect.bottom) {
      fraction = 1 + (y - rect.bottom) / (end - rect.bottom);
    } else {
      fraction = (y - rect.top) / rect.height;
    }
    return (page: page, fraction: fraction);
  }

  double offsetForAnchor(({int page, double fraction}) anchor) {
    final page = anchor.page.clamp(1, count);
    final rect = pageRect(page - 1);
    final start = offsetFor(page);
    final end = start + extent(page - 1);
    final fraction = anchor.fraction;
    if (fraction < 0) {
      return rect.top + fraction * (rect.top - start);
    }
    if (fraction > 1) {
      return rect.bottom + (fraction - 1) * (end - rect.bottom);
    }
    return rect.top + fraction * rect.height;
  }

  ExternalContinuousFocalAnchor focalAnchorAt(Offset contentPoint) {
    final vertical = anchorAt(contentPoint.dy);
    final rect = pageRect(vertical.page - 1);
    return (
      vertical: vertical,
      horizontalFraction: (contentPoint.dx - rect.left) / rect.width,
    );
  }

  Offset pointForFocalAnchor(ExternalContinuousFocalAnchor anchor) {
    final rect = pageRect(anchor.vertical.page.clamp(1, count) - 1);
    return Offset(
      rect.left + rect.width * anchor.horizontalFraction,
      offsetForAnchor(anchor.vertical),
    );
  }

  double get totalExtent => _offsets.last;
  double get tailPadding => math.max(0.0, viewport.height - extent(count - 1));

  int pageAt(double offset) {
    final target = offset.clamp(0.0, _offsets.last);
    var low = 0;
    var high = count;
    while (low + 1 < high) {
      final mid = (low + high) ~/ 2;
      if (_offsets[mid] <= target) {
        low = mid;
      } else {
        high = mid;
      }
    }
    return low + 1;
  }

  int readingPageAt(double offset) => pdfContinuousReadingPage(
    Rect.fromLTWH(0, offset, contentWidth, viewport.height),
    _pageRects,
  ) ?? pageAt(offset);

  /// The page intersecting the upper edge is first. At most three slots can
  /// intersect a viewport because each slot is at least half its height.
  List<int> visiblePages(double offset) {
    final first = pageAt(offset);
    final end = offset + viewport.height;
    return [
      for (var p = first;
          p <= count && p < first + 3 &&
              (p == first || _offsets[p - 1] < end - 0.01);
          p++)
        p,
    ];
  }
}

/// Common scale and top alignment for a two-page row. The first page is on
/// the right; a lone cover occupies the left slot, a final odd page the right.
Map<int, Rect> externalSpreadRects({
  required List<int> pages,
  required List<Size> sizes,
  required Size viewport,
  required bool hasCover,
  bool fitWidth = false,
}) {
  if (pages.isEmpty || pages.length > 2 || viewport.isEmpty || !viewport.isFinite) {
    throw ArgumentError('Invalid spread viewport');
  }
  final first = sizes[pages.first - 1];
  final second = pages.length == 2 ? sizes[pages.last - 1] : first;
  final gap = kBookViewSpineGap;
  final width = first.width + gap + second.width;
  final height = math.max(first.height, second.height);
  final widthScale = math.max(1.0, viewport.width - 16) / width;
  final scale = fitWidth ? widthScale : math.min(
    widthScale,
    math.max(1.0, viewport.height - 16) / height,
  );
  final left = (viewport.width - width * scale) / 2;
  final top = math.max(8.0, (viewport.height - height * scale) / 2);
  final cover = hasCover && pages.first == 1 && pages.length == 1;
  return {
    pages.first: Rect.fromLTWH(
      cover ? left : left + (second.width + gap) * scale,
      top,
      first.width * scale,
      first.height * scale,
    ),
    if (pages.length == 2)
      pages.last: Rect.fromLTWH(
        left,
        top,
        second.width * scale,
        second.height * scale,
      ),
  };
}
