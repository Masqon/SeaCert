// ---------------------------------------------------------------------------
// MODULE 4 — Picked file materializer + gallery multi-pick
// ---------------------------------------------------------------------------
// Two independent utilities for turning picker results into real [File]s:
//
//   materializePickedFiles  — PlatformFile list → File list
//     Handles the common iOS edge-case where PlatformFile.path is null and
//     bytes must be written to a temp file. Skips entries with no usable data.
//
//   pickMultipleImagesFromGallery  — system gallery → File list
//     Wraps ImagePicker.pickMultiImage with permission-aware error messaging
//     and stable temp-file naming.
//
// Dependencies (pubspec.yaml):
//   file_picker, image_picker, path_provider, path
// ---------------------------------------------------------------------------

// FILE: lib/platform/picked_file_materializer.dart

import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

/// Resolves a list of [PlatformFile] entries to readable [File] instances.
///
/// Each entry is handled in one of two ways:
/// - If [PlatformFile.path] is set and the file exists on disk, it is used
///   directly (zero-copy path — preferred).
/// - If [PlatformFile.path] is null (common on iOS with limited access), the
///   in-memory [PlatformFile.bytes] are written to a temporary file.
///
/// Entries with no accessible path and no bytes are silently skipped.
///
/// [tempPrefix] is prepended to every temp filename to aid identification
/// during debugging. Use a short, descriptive string (e.g. `'pdf_pick'`).
Future<List<File>> materializePickedFiles(
  List<PlatformFile> files, {
  required String tempPrefix,
}) async {
  final tempRoot = await getTemporaryDirectory();
  final out = <File>[];

  for (var i = 0; i < files.length; i++) {
    final f = files[i];

    // Fast path: picker provided a real on-disk path.
    final path = f.path;
    if (path != null && path.trim().isNotEmpty) {
      final file = File(path);
      if (await file.exists()) out.add(file);
      continue;
    }

    // Slow path: no path — write bytes to a temp file (iOS / restricted pickers).
    final bytes = f.bytes;
    if (bytes == null || bytes.isEmpty) continue;

    final baseName = f.name.trim().isEmpty ? 'file_$i' : _safeBasename(f.name);
    final stamp = DateTime.now().microsecondsSinceEpoch;
    final targetPath = p.join(
      tempRoot.path,
      '${tempPrefix}_${stamp}_${i}_$baseName',
    );
    final tempFile = File(targetPath);
    await tempFile.writeAsBytes(bytes, flush: true);
    out.add(tempFile);
  }

  return out;
}

/// Sanitizes [name] to a safe basename for use in file paths.
///
/// Strips directory components and replaces characters that are unsafe in
/// cross-platform filenames with underscores.
String _safeBasename(String name) {
  final base = p.basename(name);
  // Keep alphanumerics, dots, hyphens, parentheses, spaces.
  return base.replaceAll(RegExp(r'[^\w.\-\(\)\s]'), '_');
}

// ---------------------------------------------------------------------------
// FILE: lib/platform/gallery_multi_image_pick.dart
// ---------------------------------------------------------------------------

import 'package:flutter/services.dart';
import 'package:image_picker/image_picker.dart';

/// Presents the system photo library picker and returns the selected images as
/// temporary [File]s.
///
/// Returns an empty list if the user dismisses the picker without selecting.
///
/// Throws [FormatException] with a user-readable message if:
/// - photo library permission is denied, or
/// - the picker fails for any other reason.
///
/// Callers should display [FormatException.message] directly in their UI.
Future<List<File>> pickMultipleImagesFromGallery() async {
  final picker = ImagePicker();
  final List<XFile> picked;

  try {
    picked = await picker.pickMultiImage();
  } on PlatformException catch (e) {
    throw FormatException(_galleryPickUserMessage(e));
  } catch (e) {
    throw FormatException(_galleryPickUserMessage(e));
  }

  if (picked.isEmpty) return [];

  final tempRoot = await getTemporaryDirectory();
  final stamp = DateTime.now().microsecondsSinceEpoch;
  final out = <File>[];

  for (var i = 0; i < picked.length; i++) {
    final x = picked[i];
    final bytes = await x.readAsBytes();
    if (bytes.isEmpty) continue;

    // Derive a safe filename; fall back to a numbered jpg if the path is bare.
    var base = p.basename(x.path);
    if (base.isEmpty || !base.contains('.')) base = 'image_$i.jpg';
    final safe = base.replaceAll(RegExp(r'[^\w.\-]'), '_');

    final file = File(
      p.join(tempRoot.path, 'pick_gallery_${stamp}_${i}_$safe'),
    );
    await file.writeAsBytes(bytes, flush: true);
    out.add(file);
  }

  return out;
}

/// Maps a picker exception to a short, user-facing message.
///
/// Distinguishes permission denials from generic failures so the UI can
/// offer an appropriate action (e.g. "Open Settings" vs "Try again").
String _galleryPickUserMessage(Object error) {
  if (error is PlatformException) {
    final code = error.code.toLowerCase();
    final msg = (error.message ?? '').toLowerCase();
    final isPermission = code.contains('permission') ||
        code.contains('denied') ||
        code.contains('access') ||
        code.contains('photo') ||
        msg.contains('permission') ||
        msg.contains('denied') ||
        msg.contains('access');
    if (isPermission) {
      return 'Photo library access is required. '
          'Allow Photos access in Settings, then try again.';
    }
  }
  return 'Could not open the photo library. Please try again.';
}
