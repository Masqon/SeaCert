# SeaCert — Reusable Parts

> Flutter modules extracted from a real app. Reference implementations, not a package.

SeaCert is a Flutter mobile app for managing maritime certifications, developed entirely by me.

This repository shares selected parts of its development — the pieces that required more careful handling and iteration.

Each module comes from a problem encountered during development.

---

## Modules

| # | Module | Platform |
|---|--------|----------|
| 1 | [Atomic JSON writer](#1-atomic-json-writer) | Android · iOS |
| 2 | [Android SAF + FileProvider pipeline](#2-android-saf--fileprovider-pipeline) | Android only |
| 3 | [PDF ↔ image converter](#3-pdf--image-converter) | Android · iOS |
| 4 | [Picked file materializer + gallery multi-pick](#4-picked-file-materializer--gallery-multi-pick) | Android · iOS |
| 5 | [Weak file fingerprinting](#5-weak-file-fingerprinting) | Android · iOS |

---

### 1. Atomic JSON writer

**The problem:** Direct file writes are unsafe. If the process dies mid-write, the file is corrupted — silent data loss with no error thrown.

**The solution:** A staging-and-swap pipeline:

```
validate → write .staging → read back + verify → rotate current to .bak → promote .staging → delete .bak
```

The two-pass validation — before write and after read-back — catches the case where data encodes correctly but the file system returns corrupt bytes. This happens on Android under storage pressure.

On startup, recovery logic checks for interrupted writes and restores the best available state (`.staging` preferred over `.bak`).

**Dependencies:** `path`

---

### 2. Android SAF + FileProvider pipeline

**The problem:** Android file handling gets more restricted with every API level. You cannot hand another app a raw path. Persistent folder access requires SAF and URI permissions. FileProvider does not cover all internal paths by default — Flutter's app-documents directory is outside the default mapping, which causes a silent failure with no obvious error.

**The solution:** A single `MethodChannel` covering the full surface:

- Folder pick (SAF) with persistent read/write permission
- `ACTION_CREATE_DOCUMENT` save dialog
- Write bytes to a content URI
- Open files in external apps via FileProvider, with automatic **cache-staging fallback** for unmapped paths

The Dart side returns `false` or `null` on non-Android platforms — no platform guards needed in calling code.

**Dependencies:** Flutter SDK · `androidx.core:core-ktx` (Kotlin side)

> **Android only.** iOS has a different model; SeaCert did not require solving it there.

---

### 3. PDF ↔ image converter

**The problem:** File conversion on mobile without limits crashes devices. You also need session isolation — otherwise output from previous runs accumulates indefinitely.

**The solution:** `LocalPdfImageConverter` behind a `PdfImageConverter` interface:

- **Images → PDF** — JPG / PNG / WebP, up to 20 per run, 25 MB per file, orientation-aware layout
- **PDF → images** — up to 5 PDFs × 24 pages, 12 MB per file, rasterized at 220 DPI
- Output written to isolated `session_<uuid>` directories, pruned after 14 days
- Input validated before any processing starts
- Progress callbacks keep the UI responsive
- Interface abstraction makes it testable without a real device

**Dependencies:** `path`, `path_provider`, `pdf`, `pdfx`, `uuid`

---

### 4. Picked file materializer + gallery multi-pick

**The problem:** On iOS (and some Android configurations), `PlatformFile.path` is `null` — the picker provides bytes in memory instead of a file path. Code that assumes a path exists silently drops files or crashes.

**The solution:** Two utilities:

**`materializePickedFiles`** — resolves a `PlatformFile` list to real `File` instances. When `path` is null, bytes are written to a temp file transparently. Nothing downstream needs to handle the null-path case.

**`pickMultipleImagesFromGallery`** — wraps `ImagePicker.pickMultiImage` with permission-aware error messages and stable temp-file naming.

**Dependencies:** `file_picker`, `image_picker`, `path_provider`, `path`

---

### 5. Weak file fingerprinting

**The problem:** Full-file hashing is too slow for interactive duplicate checks on a mid-range mobile device.

**The solution:** Sample the first and last 8 KB of a file, apply a rolling hash to each, combine with the file size:

```
fingerprint = "<size>:<head_hash>:<tail_hash>"
```

Fast enough to run before every import. Also handles the case where the same file appears under different paths — common when pickers copy files to temp locations.

> **Not cryptographic.** Designed for speed, not collision resistance. Use SHA-256 where that matters.

**Dependencies:** `path`

---

## Stack

```
Flutter / Dart    — all modules
Kotlin            — Android MethodChannel (Module 2)
```

---

## How to Use

These are not plug-and-play. The intent is to read the code, understand the approach, and adapt what is useful.

- **Drop-in with minimal changes:** Atomic JSON writer, Weak fingerprinting
- **Requires integration work:** Android SAF pipeline, PDF converter, Picked file materializer

---

## Context

SeaCert works with documents — PDFs, scanned images, certificates — often offline. That combination forces you to think carefully about things that are easy to ignore in simpler apps. These modules are what came out of that.
