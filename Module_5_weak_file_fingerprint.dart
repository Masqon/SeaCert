import 'dart:io';
import 'dart:typed_data';

import 'package:path/path.dart' as p;

// ---------------------------------------------------------------------------
// MODULE 5 — Weak file fingerprinting
// ---------------------------------------------------------------------------
// Lightweight duplicate detection without reading entire files.
//
// The fingerprint is: "<fileSize>:<headHash>:<tailHash>"
//   - head: first 8 KB of the file
//   - tail: last 8 KB of the file (overlaps head for files ≤ 8 KB)
//   - hash: simple polynomial rolling hash (fast, not cryptographic)
//
// This is intentionally "weak" — it detects common duplicates cheaply.
// It is NOT a substitute for a cryptographic hash (SHA-256 etc.) when
// collision resistance or tamper detection is required.
//
// Typical use case: skip re-importing a file the user has already added.
//
// Dependencies: path
// ---------------------------------------------------------------------------

abstract final class WeakFileFingerprint {
  /// Number of bytes sampled from the head and tail of each file.
  static const int _chunkSize = 8192; // 8 KB

  // --- Path utilities -------------------------------------------------------

  /// Normalises [path] to a lowercase, forward-slash, clean form.
  ///
  /// Use this key when storing or comparing paths across platforms.
  static String normalizePathKey(String path) =>
      p.normalize(path).toLowerCase().replaceAll('\\', '/');

  /// Returns `true` if [a] and [b] resolve to the same normalised path.
  ///
  /// Does not stat the filesystem — purely string-based.
  static bool pathsAreSameFile(String a, String b) =>
      normalizePathKey(a) == normalizePathKey(b);

  // --- Fingerprint ----------------------------------------------------------

  /// Computes a fingerprint of the form `"<size>:<headHash>:<tailHash>"` for
  /// the file at [absolutePath].
  ///
  /// Reads at most 2 × [_chunkSize] bytes regardless of file size, making it
  /// efficient for large files.
  ///
  /// Throws [StateError] if the file does not exist.
  static Future<String> weakFingerprint(String absolutePath) async {
    final file = File(absolutePath);
    if (!await file.exists()) {
      throw StateError('File not found: $absolutePath');
    }

    final length = await file.length();
    final raf = await file.open();
    try {
      // Head sample.
      final headLen = length < _chunkSize ? length : _chunkSize;
      await raf.setPosition(0);
      final head = await raf.read(headLen);

      // Tail sample (may overlap with head for small files — that's fine).
      final tailLen = length < _chunkSize ? length : _chunkSize;
      final tailStart = length > tailLen ? length - tailLen : 0;
      await raf.setPosition(tailStart);
      final tail = await raf.read(tailLen);

      return '$length:${_rollingHash(head)}:${_rollingHash(tail)}';
    } finally {
      await raf.close();
    }
  }

  // --- Comparison helpers ---------------------------------------------------

  /// Returns `true` if the files at [pathA] and [pathB] have the same
  /// fingerprint, or if [pathsAreSameFile] determines they are the same path.
  ///
  /// Returns `false` on any I/O error (e.g. file deleted mid-check).
  static Future<bool> matchesPathFingerprint({
    required String pathA,
    required String pathB,
  }) async {
    if (pathsAreSameFile(pathA, pathB)) return true;
    try {
      return await weakFingerprint(pathA) == await weakFingerprint(pathB);
    } catch (_) {
      return false;
    }
  }

  /// Returns `true` if [sourcePath] fingerprint-matches any path in
  /// [otherAbsolutePaths].
  ///
  /// Short-circuits on the first match.
  static Future<bool> matchesAnyPathFingerprint({
    required String sourcePath,
    required Iterable<String> otherAbsolutePaths,
  }) async {
    for (final other in otherAbsolutePaths) {
      if (await matchesPathFingerprint(pathA: sourcePath, pathB: other)) {
        return true;
      }
    }
    return false;
  }

  // --- Internal ------------------------------------------------------------

  /// Polynomial rolling hash over [bytes].
  ///
  /// Constrained to 31 bits (non-negative `int` on all platforms).
  static int _rollingHash(Uint8List bytes) {
    var h = 0;
    for (final byte in bytes) {
      h = (h * 31 + byte) & 0x7fffffff;
    }
    return h;
  }
}
