import 'dart:io';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:pdf/pdf.dart' hide PdfDocument;
import 'package:pdf/widgets.dart' as pw;
import 'package:pdfx/pdfx.dart';
import 'package:uuid/uuid.dart';

// ---------------------------------------------------------------------------
// MODULE 3 — PDF ↔ image converter (reusable core)
// ---------------------------------------------------------------------------
// Converts between image files and PDFs with per-run limits, session-scoped
// output directories, and automatic stale-session cleanup.
//
// What this module does:
//   • images → multi-page PDF  (jpg / png / webp, up to 20 per run)
//   • PDF(s) → PNG pages       (up to 5 PDFs × 24 pages per PDF)
//   • Per-run output written to an isolated session_<uuid> folder
//   • Session folders older than 14 days are pruned automatically
//
// What this module does NOT do:
//   • UI, share sheet, or gallery wiring — bring your own.
//   • Cross-session output management — consume results before next run.
//
// Dependencies (pubspec.yaml):
//   path, path_provider, pdf, pdfx, uuid
// ---------------------------------------------------------------------------

// --- Public types -----------------------------------------------------------

enum ConversionType { imagesToPdf, pdfToImages }

class ConversionProgress {
  const ConversionProgress({required this.ratio, required this.message});

  /// `null` when the total page count is not known in advance.
  final double? ratio;
  final String message;
}

class ConversionSessionResult {
  const ConversionSessionResult({
    required this.sessionId,
    required this.type,
    required this.outputFiles,
    required this.outputDirectory,
    required this.outputBaseName,
  });

  final String sessionId;
  final ConversionType type;
  final List<File> outputFiles;
  final String outputDirectory;
  final String outputBaseName;
}

typedef ProgressCallback = void Function(ConversionProgress progress);

// --- Interface --------------------------------------------------------------

/// Swap for a mock in tests or inject an alternative implementation via DI.
abstract class PdfImageConverter {
  Future<ConversionSessionResult> convertImagesToPdf({
    required List<File> images,
    String? outputBaseName,
    ProgressCallback? onProgress,
  });

  Future<ConversionSessionResult> convertPdfToImages({
    required List<File> pdfFiles,
    String? outputBaseName,
    ProgressCallback? onProgress,
  });
}

// --- Implementation ---------------------------------------------------------

class LocalPdfImageConverter implements PdfImageConverter {
  LocalPdfImageConverter() : _uuid = const Uuid();

  final Uuid _uuid;

  // Per-run limits (adjust to match your UX / memory budget).
  static const int maxImagesPerRun = 20;
  static const int maxPdfInputsPerRun = 5;
  static const int maxPdfPagesPerFile = 24;

  // File-size guards.
  static const int maxImageBytesPerFile = 25 * 1024 * 1024; // 25 MB
  static const int maxPdfBytesPerFile = 12 * 1024 * 1024;   // 12 MB

  static const int _rasterDpi = 220;
  static const Duration _staleSessionMaxAge = Duration(days: 14);

  // --- Public API -----------------------------------------------------------

  @override
  Future<ConversionSessionResult> convertImagesToPdf({
    required List<File> images,
    String? outputBaseName,
    ProgressCallback? onProgress,
  }) async {
    if (images.isEmpty) throw const FormatException('No images provided.');
    if (images.length > maxImagesPerRun) {
      throw FormatException('Too many images (max $maxImagesPerRun per run).');
    }

    final sessionId = _uuid.v4();
    final outputDir = await _buildSessionDirectory(sessionId);
    final base = _effectiveOutputBase(outputBaseName);
    final doc = pw.Document();

    for (var i = 0; i < images.length; i++) {
      final imageFile = images[i];
      _requireImageExtension(imageFile.path);
      await _requireFileSizeUnder(imageFile, maxImageBytesPerFile);

      final bytes = await imageFile.readAsBytes();
      if (bytes.isEmpty) {
        throw FormatException('Image file is empty: ${imageFile.path}');
      }

      final ui.Image decoded;
      try {
        decoded = await _decodeImage(bytes);
      } catch (_) {
        throw FormatException(
          'Could not decode image (corrupt or unsupported): '
          '${p.basename(imageFile.path)}',
        );
      }

      final isLandscape = decoded.width > decoded.height;
      decoded.dispose();

      doc.addPage(
        pw.Page(
          pageFormat:
              isLandscape ? PdfPageFormat.a4.landscape : PdfPageFormat.a4,
          margin: const pw.EdgeInsets.all(16),
          build: (_) => pw.Center(
            child: pw.Image(pw.MemoryImage(bytes), fit: pw.BoxFit.contain),
          ),
        ),
      );

      onProgress?.call(ConversionProgress(
        ratio: (i + 1) / images.length,
        message: 'Prepared ${i + 1}/${images.length} pages',
      ));

      // Yield to the event loop; prevents UI jank on large batches.
      await Future<void>.delayed(const Duration(milliseconds: 12));
    }

    final outputFile = File(p.join(outputDir.path, '${base}_1.pdf'));
    final Uint8List pdfBytes;
    try {
      pdfBytes = await doc.save();
    } catch (_) {
      throw const FormatException(
        'Could not build PDF — remove any problem images and try again.',
      );
    }
    await outputFile.writeAsBytes(pdfBytes, flush: true);

    return ConversionSessionResult(
      sessionId: sessionId,
      type: ConversionType.imagesToPdf,
      outputFiles: [outputFile],
      outputDirectory: outputDir.path,
      outputBaseName: base,
    );
  }

  @override
  Future<ConversionSessionResult> convertPdfToImages({
    required List<File> pdfFiles,
    String? outputBaseName,
    ProgressCallback? onProgress,
  }) async {
    if (pdfFiles.isEmpty) throw const FormatException('No PDFs provided.');
    if (pdfFiles.length > maxPdfInputsPerRun) {
      throw FormatException('Too many PDFs (max $maxPdfInputsPerRun per run).');
    }

    final sessionId = _uuid.v4();
    final outputDir = await _buildSessionDirectory(sessionId);
    final base = _effectiveOutputBase(outputBaseName);
    final outputs = <File>[];
    var sequentialPage = 0;

    for (final pdfFile in pdfFiles) {
      if (p.extension(pdfFile.path).toLowerCase() != '.pdf') {
        throw FormatException('Not a PDF: ${p.basename(pdfFile.path)}');
      }
      await _requireFileSizeUnder(pdfFile, maxPdfBytesPerFile);

      var pageInFile = 0;
      PdfDocument? doc;
      try {
        doc = await PdfDocument.openFile(pdfFile.path);
        final total = doc.pagesCount;

        if (total > maxPdfPagesPerFile) {
          throw FormatException(
            '${p.basename(pdfFile.path)} has too many pages '
            '(max $maxPdfPagesPerFile).',
          );
        }

        final scale = _rasterDpi / 72.0;

        for (var pageNum = 1; pageNum <= total; pageNum++) {
          pageInFile++;
          sequentialPage++;

          final page = await doc.getPage(pageNum);
          final wPx = (page.width * scale).round().clamp(1, 1 << 15);
          final hPx = (page.height * scale).round().clamp(1, 1 << 15);

          final rendered = await page.render(
            width: wPx.toDouble(),
            height: hPx.toDouble(),
            format: PdfPageImageFormat.png,
            backgroundColor: '#FFFFFFFF',
            forPrint: true,
            quality: 100,
          );
          await page.close();

          if (rendered == null || rendered.bytes.isEmpty) {
            throw FormatException(
              'Could not rasterize page $pageNum of '
              '${p.basename(pdfFile.path)}.',
            );
          }

          final outFile = File(
            p.join(outputDir.path, '${base}_$sequentialPage.png'),
          );
          await outFile.writeAsBytes(rendered.bytes, flush: true);
          outputs.add(outFile);

          onProgress?.call(ConversionProgress(
            ratio: null,
            message:
                'Rasterizing page $pageInFile · ${p.basename(pdfFile.path)}',
          ));

          await Future<void>.delayed(const Duration(milliseconds: 16));
        }
      } catch (e) {
        if (e is FormatException) rethrow;
        throw FormatException(
          'Unable to rasterize ${p.basename(pdfFile.path)} — '
          'the file may be corrupt or password-protected.',
        );
      } finally {
        if (doc != null) {
          try {
            if (!doc.isClosed) await doc.close();
          } catch (_) {}
        }
      }

      if (pageInFile == 0) {
        throw FormatException(
          'No pages extracted from ${p.basename(pdfFile.path)}.',
        );
      }
    }

    if (outputs.isEmpty) {
      throw const FormatException('No pages were extracted from the PDFs.');
    }

    return ConversionSessionResult(
      sessionId: sessionId,
      type: ConversionType.pdfToImages,
      outputFiles: outputs,
      outputDirectory: outputDir.path,
      outputBaseName: base,
    );
  }

  // --- Session directory helpers -------------------------------------------

  Future<Directory> _converterSessionsRoot() async {
    // Android keeps conversion sessions in Support (survives cache clears).
    final base = Platform.isAndroid
        ? await getApplicationSupportDirectory()
        : await getApplicationDocumentsDirectory();
    final dir = Directory(p.join(base.path, 'converter_sessions'));
    if (!await dir.exists()) await dir.create(recursive: true);
    return dir;
  }

  Future<Directory> _buildSessionDirectory(String sessionId) async {
    await _pruneStaleConversionSessions();
    final root = await _converterSessionsRoot();
    final target = Directory(p.join(root.path, 'session_$sessionId'));
    // Defensive: remove any collision (should never happen with UUID v4).
    if (await target.exists()) await target.delete(recursive: true);
    await target.create(recursive: true);
    return target;
  }

  Future<void> _pruneStaleConversionSessions() async {
    final now = DateTime.now();
    final root = await _converterSessionsRoot();
    if (!await root.exists()) return;
    await for (final entry in root.list(followLinks: false)) {
      if (entry is! Directory) continue;
      if (!p.basename(entry.path).startsWith('session_')) continue;
      try {
        final stat = await entry.stat();
        if (now.difference(stat.modified) > _staleSessionMaxAge) {
          await entry.delete(recursive: true);
        }
      } catch (_) {
        // Best-effort; skip entries that can't be stat'd or deleted.
      }
    }
  }

  // --- Utilities -----------------------------------------------------------

  void _requireImageExtension(String path) {
    const allowed = {'.jpg', '.jpeg', '.png', '.webp'};
    if (!allowed.contains(p.extension(path).toLowerCase())) {
      throw FormatException(
        'Unsupported image format: ${p.basename(path)} '
        '(use JPG, PNG, or WebP).',
      );
    }
  }

  Future<void> _requireFileSizeUnder(File file, int maxBytes) async {
    final size = await file.length();
    if (size > maxBytes) {
      final mb = maxBytes / (1024 * 1024);
      throw FormatException(
        '${p.basename(file.path)} is too large '
        '(max ${mb.toStringAsFixed(0)} MB).',
      );
    }
  }

  Future<ui.Image> _decodeImage(Uint8List bytes) async {
    final codec = await ui.instantiateImageCodec(bytes);
    final frame = await codec.getNextFrame();
    return frame.image;
  }
}
