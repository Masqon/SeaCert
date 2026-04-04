import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;

// ---------------------------------------------------------------------------
// MODULE 1 — Atomic JSON writer
// ---------------------------------------------------------------------------
// Safe local JSON persistence using a staging-and-swap pipeline.
//
// Write flow:
//   validate → write .staging → verify round-trip → mv current → .bak
//   → mv .staging → target → delete .bak
//
// Recovery flow (on next open, if the process was killed mid-write):
//   target missing + .staging present → promote .staging
//   target missing + .bak present    → restore .bak
//
// Intended for single-writer, single-process local app data.
// Not a substitute for a database in concurrent / multi-process scenarios.
//
// Dependencies: path
// ---------------------------------------------------------------------------

/// Promotes an interrupted staging or backup file to [target] if [target]
/// does not already exist.
///
/// Priority: `.staging` > `.bak`.
/// Silent on [FileSystemException] — leaves state unchanged if promotion fails.
Future<void> recoverJsonFileIfNeeded(File target) async {
  if (await target.exists()) return;

  final dir = target.parent;
  final base = p.basename(target.path);
  final staging = File(p.join(dir.path, '$base.staging'));
  final backup = File(p.join(dir.path, '$base.bak'));

  if (await staging.exists()) {
    try {
      await staging.rename(target.path);
      return;
    } on FileSystemException {
      // Fall through to backup.
    }
  }

  if (await backup.exists()) {
    try {
      await backup.rename(target.path);
    } on FileSystemException {
      // Unrecoverable — caller decides what to do.
    }
  }
}

/// Writes [encodedJson] to [target] atomically.
///
/// [validateDecoded] receives the parsed payload and must throw if it does not
/// conform to the caller's schema. It is called twice: once before any disk
/// write and once after the staging read-back, so a corrupt write is caught
/// before the live file is replaced.
///
/// Throws [FormatException] if:
/// - [encodedJson] is not valid JSON.
/// - [validateDecoded] rejects the payload at either validation point.
/// - The staging read-back fails verification.
///
/// Any [FileSystemException] from rename / delete operations is surfaced to
/// the caller; partial states are recoverable via [recoverJsonFileIfNeeded].
Future<void> writeAtomicJsonFile(
  File target,
  String encodedJson,
  void Function(dynamic decoded) validateDecoded,
) async {
  await recoverJsonFileIfNeeded(target);

  final dir = target.parent;
  final base = p.basename(target.path);
  final staging = File(p.join(dir.path, '$base.staging'));
  final backup = File(p.join(dir.path, '$base.bak'));

  // --- 1. Pre-flight validation (no disk I/O yet) --------------------------
  final dynamic decoded;
  try {
    decoded = jsonDecode(encodedJson);
  } catch (_) {
    throw const FormatException('Provided string is not valid JSON.');
  }
  validateDecoded(decoded);

  // --- 2. Write to staging --------------------------------------------------
  await staging.writeAsString(encodedJson, flush: true);

  // --- 3. Read-back verification -------------------------------------------
  final roundTrip = await staging.readAsString();
  try {
    validateDecoded(jsonDecode(roundTrip));
  } catch (_) {
    try {
      await staging.delete();
    } catch (_) {
      // Best-effort cleanup; stale .staging will be recovered on next open.
    }
    throw const FormatException('Staging file failed round-trip verification.');
  }

  // --- 4. Rotate: current → .bak, staging → target -------------------------
  if (await target.exists()) {
    if (await backup.exists()) {
      try {
        await backup.delete();
      } catch (_) {
        // Ignore stale backup; overwrite will succeed regardless.
      }
    }
    await target.rename(backup.path);
  }

  await staging.rename(target.path);

  // --- 5. Clean up backup on success ---------------------------------------
  if (await backup.exists()) {
    try {
      await backup.delete();
    } catch (_) {
      // Non-fatal; stale .bak poses no correctness risk.
    }
  }
}
