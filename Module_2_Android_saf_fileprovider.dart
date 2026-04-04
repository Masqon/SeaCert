// =============================================================================
// MODULE 2 — Android SAF + FileProvider pipeline
// =============================================================================
// One MethodChannel covering:
//   • Document-tree folder pick (SAF) + persistent URI permission
//   • Write bytes into a picked tree (create-or-replace by display name)
//   • ACTION_CREATE_DOCUMENT save-dialog + write bytes to the resulting URI
//   • Open a file in an external app via FileProvider, with automatic
//     cache-staging fallback for paths outside the provider's mapped roots
//
// Setup checklist:
//   1. Replace `com.example.app` with your actual package name everywhere.
//   2. Keep channelName identical in Dart + Kotlin ("app_file_access/v1").
//   3. Merge android_manifest_merge_snippet.xml into your AndroidManifest.xml.
//   4. Place file_provider_paths.xml in android/app/src/main/res/xml/.
//
// Dependencies (pubspec.yaml): (none beyond flutter SDK)
// Dependencies (build.gradle):  androidx.core:core-ktx (FileProvider)
// =============================================================================

// ---------------------------------------------------------------------------
// FILE: lib/platform/android_file_platform_channel.dart
// ---------------------------------------------------------------------------

import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/services.dart';

/// Flutter-side proxy for the Android SAF + FileProvider MethodChannel.
///
/// All methods are no-ops on non-Android platforms (return `false` or `null`),
/// so callers do not need platform guards of their own.
abstract final class AndroidFilePlatformChannel {
  /// Must match [channelName] in [MainActivity].
  static const String channelName = 'app_file_access/v1';
  static const MethodChannel _channel = MethodChannel(channelName);

  /// Opens the system file viewer / editor for [absolutePath].
  ///
  /// Returns `true` if the intent was dispatched successfully.
  /// Uses FileProvider with automatic cache-staging fallback.
  static Future<bool> openExternalView({
    required String absolutePath,
    required String mimeType,
  }) async {
    if (!Platform.isAndroid) return false;
    final ok = await _channel.invokeMethod<bool>(
      'openExternalView',
      <String, dynamic>{'path': absolutePath, 'mimeType': mimeType},
    );
    return ok ?? false;
  }

  /// Shows ACTION_CREATE_DOCUMENT so the user picks a save location.
  ///
  /// Returns the chosen content URI string, or `null` if the user cancelled.
  /// Follow up with [writeToContentUri] to write bytes into that URI.
  static Future<String?> pickSaveDocument({
    required String mimeType,
    required String title,
  }) async {
    if (!Platform.isAndroid) return null;
    final uri = await _channel.invokeMethod<String>(
      'pickSaveDocument',
      <String, dynamic>{'mimeType': mimeType, 'title': title},
    );
    final trimmed = uri?.trim();
    return (trimmed == null || trimmed.isEmpty) ? null : trimmed;
  }

  /// Writes [bytes] to an existing content URI (e.g. from [pickSaveDocument]).
  ///
  /// Returns `true` on success.
  static Future<bool> writeToContentUri({
    required String contentUri,
    required Uint8List bytes,
  }) async {
    if (!Platform.isAndroid) return false;
    final ok = await _channel.invokeMethod<bool>(
      'writeToContentUri',
      <String, dynamic>{'uri': contentUri, 'bytes': bytes},
    );
    return ok ?? false;
  }

  /// Opens the SAF folder-picker and requests persistent read/write permission.
  ///
  /// Returns the tree URI string, or `null` if the user cancelled.
  /// Persist this string yourself (e.g. SharedPreferences) for a default
  /// export folder across sessions.
  static Future<String?> pickFolder() async {
    if (!Platform.isAndroid) return null;
    return _channel.invokeMethod<String>('pickFolder');
  }

  /// Creates (or replaces) [displayName] inside the SAF [treeUri] and writes
  /// [bytes] into it.
  ///
  /// Returns `true` on success.
  static Future<bool> writeFileToTree({
    required String treeUri,
    required String displayName,
    required String mimeType,
    required Uint8List bytes,
  }) async {
    if (!Platform.isAndroid) return false;
    final ok = await _channel.invokeMethod<bool>(
      'writeFile',
      <String, dynamic>{
        'treeUri': treeUri,
        'displayName': displayName,
        'mimeType': mimeType,
        'bytes': bytes,
      },
    );
    return ok ?? false;
  }
}

// ---------------------------------------------------------------------------
// FILE: android/app/src/main/kotlin/<your/package>/MainActivity.kt
//
// Replace `com.example.app` with your package.
// Keep channelName and the FileProvider authority in sync with the Dart side
// and with android_manifest_merge_snippet.xml.
// ---------------------------------------------------------------------------

/*
package com.example.app

import android.app.Activity
import android.content.Intent
import android.net.Uri
import android.os.Build
import android.provider.DocumentsContract
import androidx.core.content.FileProvider
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel
import java.io.File

class MainActivity : FlutterActivity() {

    private val channelName = "app_file_access/v1"
    private val requestCodePickFolder = 5011
    private val requestCodePickSaveDocument = 5012

    private var pendingFolderResult: MethodChannel.Result? = null
    private var pendingSaveDocumentResult: MethodChannel.Result? = null

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, channelName)
            .setMethodCallHandler { call, result ->
                when (call.method) {

                    "pickFolder" -> {
                        if (pendingFolderResult != null || pendingSaveDocumentResult != null) {
                            result.error("BUSY", "Another Android file request is in progress", null)
                            return@setMethodCallHandler
                        }
                        pendingFolderResult = result
                        openFolderPicker()
                    }

                    "writeFile" -> {
                        try {
                            val args = call.arguments as Map<*, *>
                            val treeUriStr = args["treeUri"] as String
                            val displayName = args["displayName"] as String
                            val mimeType = args["mimeType"] as String
                            val bytes = args["bytes"] as ByteArray
                            result.success(writeFileToTree(treeUriStr, displayName, mimeType, bytes))
                        } catch (e: Exception) {
                            result.error("WRITE_FAILED", e.message, null)
                        }
                    }

                    "pickSaveDocument" -> {
                        if (pendingFolderResult != null || pendingSaveDocumentResult != null) {
                            result.error("BUSY", "Another Android file request is in progress", null)
                            return@setMethodCallHandler
                        }
                        val mime = call.argument<String>("mimeType") ?: "application/octet-stream"
                        val title = call.argument<String>("title") ?: "document"
                        pendingSaveDocumentResult = result
                        val intent = Intent(Intent.ACTION_CREATE_DOCUMENT).apply {
                            addCategory(Intent.CATEGORY_OPENABLE)
                            type = mime
                            putExtra(Intent.EXTRA_TITLE, title)
                        }
                        startActivityForResult(intent, requestCodePickSaveDocument)
                    }

                    "writeToContentUri" -> {
                        try {
                            val args = call.arguments as Map<*, *>
                            val uri = Uri.parse(args["uri"] as String)
                            val bytes = args["bytes"] as ByteArray
                            contentResolver.openOutputStream(uri, "w")?.use { out ->
                                out.write(bytes)
                                out.flush()
                                result.success(true)
                            } ?: result.success(false)
                        } catch (e: Exception) {
                            result.error("WRITE_URI_FAILED", e.message, null)
                        }
                    }

                    "openExternalView" -> {
                        try {
                            val path = call.argument<String>("path")?.trim().orEmpty()
                            val mime = call.argument<String>("mimeType")?.trim().orEmpty()
                            if (path.isEmpty()) { result.success(false); return@setMethodCallHandler }
                            val file = File(path)
                            if (!file.exists() || !file.isFile) { result.success(false); return@setMethodCallHandler }
                            val authority = "${applicationContext.packageName}.app.fileprovider"
                            val openable = openableUriAndMime(authority, file, mime)
                                ?: run { result.success(false); return@setMethodCallHandler }
                            val (uri, resolvedMime) = openable
                            val intent = Intent(Intent.ACTION_VIEW).apply {
                                setDataAndType(uri, resolvedMime)
                                addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
                            }
                            startActivity(intent)
                            result.success(true)
                        } catch (e: Exception) {
                            result.success(false)
                        }
                    }

                    else -> result.notImplemented()
                }
            }
    }

    private fun openFolderPicker() {
        val intent = Intent(Intent.ACTION_OPEN_DOCUMENT_TREE)
        startActivityForResult(intent, requestCodePickFolder)
    }

    @Deprecated("Deprecated in Java")
    override fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?) {
        super.onActivityResult(requestCode, resultCode, data)
        when (requestCode) {
            requestCodePickFolder -> {
                val res = pendingFolderResult.also { pendingFolderResult = null }
                if (resultCode != Activity.RESULT_OK || data == null) { res?.success(null); return }
                val treeUri = data.data ?: run { res?.success(null); return }
                try {
                    val flags = data.flags and
                        (Intent.FLAG_GRANT_READ_URI_PERMISSION or Intent.FLAG_GRANT_WRITE_URI_PERMISSION)
                    contentResolver.takePersistableUriPermission(treeUri, flags)
                } catch (_: Exception) {}
                res?.success(treeUri.toString())
            }
            requestCodePickSaveDocument -> {
                val res = pendingSaveDocumentResult.also { pendingSaveDocumentResult = null }
                if (resultCode != Activity.RESULT_OK || data?.data == null) { res?.success(null); return }
                res?.success(data.data.toString())
            }
        }
    }

    private fun writeFileToTree(
        treeUriStr: String,
        displayName: String,
        mimeType: String,
        bytes: ByteArray,
    ): Boolean {
        val treeUri = Uri.parse(treeUriStr)
        val parentId = DocumentsContract.getTreeDocumentId(treeUri)
        val parentUri = DocumentsContract.buildDocumentUriUsingTree(treeUri, parentId)
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.N) {
            deleteChildByDisplayName(treeUri, parentId, displayName)
        }
        val newUri = DocumentsContract.createDocument(
            contentResolver, parentUri, mimeType, displayName,
        ) ?: return false
        contentResolver.openOutputStream(newUri, "w")?.use { out ->
            out.write(bytes); out.flush(); return true
        }
        return false
    }

    /**
     * Returns a FileProvider URI + resolved MIME type for [sourceFile].
     *
     * Paths under Flutter's app-documents dir (`app_flutter/...`) are not
     * covered by the `files-path` entry in [file_provider_paths.xml], so those
     * files are copied into the app cache (which IS covered by `cache-path`)
     * before a URI is created — the fallback is transparent to callers.
     */
    private fun openableUriAndMime(authority: String, sourceFile: File, mimeArg: String): Pair<Uri, String>? {
        val directUri = try {
            FileProvider.getUriForFile(this, authority, sourceFile)
        } catch (_: IllegalArgumentException) { null }

        if (directUri != null) {
            val resolved = mimeArg.ifEmpty {
                contentResolver.getType(directUri) ?: guessMime(sourceFile.name)
            }
            return Pair(directUri, resolved)
        }
        return copyToStagingAndGetUri(authority, sourceFile, mimeArg)
    }

    private fun copyToStagingAndGetUri(authority: String, sourceFile: File, mimeArg: String): Pair<Uri, String>? {
        return try {
            val stagingDir = File(cacheDir, "open_external_staging").also { it.mkdirs() }
            stagingDir.listFiles()?.forEach { runCatching { it.delete() } }
            val safe = sourceFile.name.trim().ifEmpty { "document" }
                .replace(Regex("[^a-zA-Z0-9._-]"), "_").take(180).ifEmpty { "document" }
            val staged = File(stagingDir, "${System.nanoTime()}_$safe")
            sourceFile.inputStream().use { i -> staged.outputStream().use { o -> i.copyTo(o) } }
            val uri = FileProvider.getUriForFile(this, authority, staged)
            val resolved = mimeArg.ifEmpty { contentResolver.getType(uri) ?: guessMime(sourceFile.name) }
            Pair(uri, resolved)
        } catch (_: Exception) { null }
    }

    private fun guessMime(name: String): String = when {
        name.endsWith(".pdf", ignoreCase = true)                          -> "application/pdf"
        name.endsWith(".png", ignoreCase = true)                          -> "image/png"
        name.endsWith(".jpg", ignoreCase = true) ||
            name.endsWith(".jpeg", ignoreCase = true)                     -> "image/jpeg"
        name.endsWith(".webp", ignoreCase = true)                         -> "image/webp"
        name.endsWith(".heic", ignoreCase = true)                         -> "image/heic"
        else                                                               -> "application/octet-stream"
    }

    private fun deleteChildByDisplayName(treeUri: Uri, parentDocumentId: String, displayName: String) {
        val childrenUri = DocumentsContract.buildChildDocumentsUriUsingTree(treeUri, parentDocumentId)
        val projection = arrayOf(
            DocumentsContract.Document.COLUMN_DOCUMENT_ID,
            DocumentsContract.Document.COLUMN_DISPLAY_NAME,
        )
        contentResolver.query(childrenUri, projection, null, null, null)?.use { cursor ->
            val idCol = cursor.getColumnIndexOrThrow(DocumentsContract.Document.COLUMN_DOCUMENT_ID)
            val nameCol = cursor.getColumnIndexOrThrow(DocumentsContract.Document.COLUMN_DISPLAY_NAME)
            while (cursor.moveToNext()) {
                val name = cursor.getString(nameCol) ?: continue
                if (name != displayName) continue
                val id = cursor.getString(idCol) ?: continue
                val docUri = DocumentsContract.buildDocumentUriUsingTree(treeUri, id)
                runCatching { DocumentsContract.deleteDocument(contentResolver, docUri) }
                break
            }
        }
    }
}
*/

// ---------------------------------------------------------------------------
// FILE: android/app/src/main/res/xml/file_provider_paths.xml
// ---------------------------------------------------------------------------

/*
<?xml version="1.0" encoding="utf-8"?>
<paths xmlns:android="http://schemas.android.com/apk/res/android">
    <!-- Flutter internal files (getApplicationFilesDirectory) -->
    <files-path name="app_internal_files" path="." />
    <!-- App cache — required for the open_external_staging fallback -->
    <cache-path name="app_internal_cache" path="." />
</paths>
*/

// ---------------------------------------------------------------------------
// FILE: android_manifest_merge_snippet.xml
// Merge into your <application> block in AndroidManifest.xml.
// The authority MUST equal: packageName + ".app.fileprovider"
// (matches the string built at runtime in openableUriAndMime).
// ---------------------------------------------------------------------------

/*
<!-- Inside <application>: -->
<provider
    android:name="androidx.core.content.FileProvider"
    android:authorities="${applicationId}.app.fileprovider"
    android:exported="false"
    android:grantUriPermissions="true">
    <meta-data
        android:name="android.support.FILE_PROVIDER_PATHS"
        android:resource="@xml/file_provider_paths" />
</provider>

<!-- Queries for ACTION_VIEW intents (trim types you don't need): -->
<queries>
    <intent>
        <action android:name="android.intent.action.VIEW" />
        <data android:mimeType="application/pdf" />
    </intent>
    <intent>
        <action android:name="android.intent.action.VIEW" />
        <data android:mimeType="image/*" />
    </intent>
    <intent>
        <action android:name="android.intent.action.VIEW" />
        <data android:scheme="content" />
    </intent>
</queries>
*/
