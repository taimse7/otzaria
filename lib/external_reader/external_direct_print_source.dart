import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:otzaria/printing/direct_print_source.dart';
import 'package:otzaria/printing/pdf_export_cancellation.dart';
import 'package:otzaria/printing/print_preview_controller.dart';

import 'external_page_reader.dart';

/// Each preview window and export owns an independently authorized session.
final class ExternalDirectPrintSource implements DirectPrintSource {
  ExternalDirectPrintSource({
    required this.registry,
    required this.readerId,
    required this.request,
    required this.anchor,
  }) : _revision = registry.storageRevision(readerId, request.provider) {
    _validate();
  }

  final ExternalPageReaderRegistry registry;
  final String readerId;
  final ExternalReaderRequest request;
  final ExternalPageSession anchor;
  final Object? _revision;

  void _validate() {
    if (!anchor.supportsPrinting || _revision == null ||
        !identical(_revision, registry.storageRevision(readerId, request.provider))) {
      throw StateError('External print source is no longer available');
    }
  }

  ExternalPageSession _session() {
    _validate();
    final session = registry.createSession(readerId, request);
    if (session == null) throw StateError('External print reader unavailable');
    return session;
  }

  @override
  Future<void Function()> captureOutputValidity() async {
    _validate();
    return _validate;
  }

  @override
  Future<DirectPrintPreviewDocument> openPreview() async {
    final session = _session();
    try {
      final metadata = await session.withPrintDocument((document) async {
        final count = document.pageCount;
        if (count < 1 || count > ExternalPageSession.maxPageCount) {
          throw const FormatException('Invalid print page count');
        }
        final size = document is ExternalLazyPageDocument
            ? (document as ExternalLazyPageDocument).estimatedPageSize
            : document.pageSize(1);
        if (!validExternalPageSize(size)) {
          throw const FormatException('Invalid print geometry');
        }
        return (count, size);
      });
      _validate();
      return _Preview(session, metadata.$1, metadata.$2, _validate);
    } catch (_) {
      await session.close();
      rethrow;
    }
  }

  @override
  Future<void> writePdfRange({
    required int startPage,
    required int endPage,
    required DirectPrintQuality quality,
    required String outputPath,
    required PdfExportCancellationToken cancellation,
  }) async {
    // An already cancelled export must not acquire a native document.
    if (cancellation.isCancelled) throw const PdfExportCancelledException();
    final session = _session();
    try {
      await session.withPrintDocument((document) async {
        if (startPage < 1 || endPage < startPage || endPage > document.pageCount) {
          throw RangeError('Invalid external print range');
        }
        if (cancellation.isCancelled) throw const PdfExportCancelledException();
        await document.writePdfRange(
          startPage: startPage, endPage: endPage, quality: quality,
          outputPath: outputPath, cancellation: cancellation,
        );
        if (cancellation.isCancelled) throw const PdfExportCancelledException();
        _validate();
      });
    } finally {
      // A cancellation never bypasses the real native drain. A failed close
      // must still reach the registry and leave the reader fail-closed.
      await session.close();
    }
    _validate();
    // Close itself can be asynchronous; cancellation is still meaningful
    // until ownership has been released and output may be published.
    if (cancellation.isCancelled) throw const PdfExportCancelledException();
  }
}

final class _Preview implements DirectPrintPreviewDocument {
  _Preview(this._session, this.pageCount, this.estimatedPageSize, this._validate);
  final ExternalPageSession _session;
  final void Function() _validate;
  final _sizes = <int, ui.Size>{};
  @override
  final int pageCount;
  @override
  final ui.Size estimatedPageSize;

  @override
  Future<ui.Size> measurePage(int page) async {
    _validate();
    final cached = _sizes[page];
    if (cached != null) return cached;
    final size = await _session.withPrintDocument((document) async {
      if (page < 1 || page > document.pageCount) throw RangeError.value(page);
      return document is ExternalLazyPageDocument
          ? await (document as ExternalLazyPageDocument).measurePage(page)
          : document.pageSize(page);
    });
    if (!validExternalPageSize(size)) throw const FormatException('Invalid print geometry');
    _validate();
    return _sizes[page] = size;
  }

  @override
  Future<ui.Image?> renderPage(int page, {
    required int width, required int height,
    required bool Function() isCancelled,
  }) async {
    if (isCancelled()) return null;
    final size = await measurePage(page);
    if (isCancelled()) return null;
    final longest = math.max(size.width, size.height);
    final edge = math.max(1, math.min(ExternalPageSession.maxRasterEdge,
        math.min(width * longest / size.width, height * longest / size.height).floor()));
    final image = await _session.renderPage(page, maxEdge: edge);
    try {
      _validate();
      if (isCancelled()) {
        image.dispose();
        return null;
      }
      return image;
    } catch (_) {
      image.dispose();
      rethrow;
    }
  }

  @override
  Future<void> close() => _session.close();
}
