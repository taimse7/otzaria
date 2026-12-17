import 'pdf_export_cancellation.dart';
import 'print_preview_controller.dart';

/// Quality applies to the exported pages, not the lightweight preview.
/// A vector or losslessly compressible source need not degrade either profile.
enum DirectPrintQuality { regular, high }

/// Trusted host contract for the shared print screen. No JavaScript or plugin
/// path access is exposed. Implementations independently authorize each open
/// and export, preserve source geometry and never rasterize outside the range.
abstract interface class DirectPrintSource {
  Future<DirectPrintPreviewDocument> openPreview();

  /// Capture the current source/authorization identity. The returned synchronous
  /// check must reject a closed, replaced or revoked source before publication.
  Future<void Function()> captureOutputValidity();

  /// Write exactly the inclusive one-based range to a caller-owned staging
  /// file. The implementation owns decoder resources until this future settles.
  /// Cancellation must be observed before publishing success. Do not return
  /// entire-book bytes or create a PDF as part of ordinary reader opening.
  Future<void> writePdfRange({
    required int startPage,
    required int endPage,
    required DirectPrintQuality quality,
    required String outputPath,
    required PdfExportCancellationToken cancellation,
  });
}
