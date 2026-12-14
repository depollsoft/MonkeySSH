package xyz.depollsoft.monkeyssh

import android.content.ContentResolver
import android.content.Context
import android.net.Uri
import android.provider.DocumentsContract
import android.util.Log
import android.webkit.MimeTypeMap
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import io.flutter.plugin.common.StandardMethodCodec
import java.io.File
import java.io.IOException
import java.util.Locale

private val UNSAFE_LOCAL_NAME_CHARS = Regex("[\\\\/:*?\"<>|\\x00-\\x1F]")
private val TRAILING_DOTS_AND_SPACES = Regex("[. ]+$")
private const val GENERIC_SAF_MIME_TYPE = "*/*"
private const val FALLBACK_SAF_MIME_TYPE = "application/octet-stream"
private const val COPY_BUFFER_SIZE_BYTES = 64 * 1024

/**
 * Sanitizes a display name for a single file entry inside a SAF folder.
 */
internal fun sanitizeSafFileName(requestedName: String): String {
    var name = requestedName.replace(UNSAFE_LOCAL_NAME_CHARS, "_")
    name = name.replace(TRAILING_DOTS_AND_SPACES, "")
    if (name.isEmpty() || name == "." || name == "..") {
        return "file"
    }
    return name
}

/**
 * Picks a display name for [requestedName] that does not collide with
 * [takenLowercase] (case-insensitive, matching Android shared storage).
 *
 * Uses `name`, then `stem (2).ext`, `stem (3).ext`, keeping the extension last.
 * Dotfiles without another dot (such as `.env`) keep their whole name as stem.
 */
internal fun chooseUniqueSafFileName(
    requestedName: String,
    takenLowercase: Set<String>,
): String {
    val sanitized = sanitizeSafFileName(requestedName)
    val lastDot = sanitized.lastIndexOf('.')
    val hasExtension = lastDot > 0 && lastDot < sanitized.length - 1
    val stem = if (hasExtension) sanitized.substring(0, lastDot) else sanitized
    val extension = if (hasExtension) sanitized.substring(lastDot) else ""

    var attempt = 1
    while (true) {
        val candidate = if (attempt == 1) sanitized else "$stem ($attempt)$extension"
        if (candidate.lowercase(Locale.ROOT) !in takenLowercase) {
            return candidate
        }
        attempt++
    }
}

/**
 * Resolves the MIME type to pass to [DocumentsContract.createDocument].
 *
 * Uses the concrete MIME type for extensions Android recognizes, and falls back
 * to the wildcard MIME type for unknown or missing extensions so providers do
 * not append `.bin`.
 */
internal fun resolveSafMimeType(
    fileName: String,
    lookupMimeTypeForExtension: (String) -> String?,
): String {
    val lastDot = fileName.lastIndexOf('.')
    if (lastDot <= 0 || lastDot >= fileName.length - 1) {
        return GENERIC_SAF_MIME_TYPE
    }
    val extension = fileName.substring(lastDot + 1).lowercase(Locale.ROOT)
    if (extension == "csv") {
        return "text/csv"
    }
    val resolved = lookupMimeTypeForExtension(extension)
    return if (resolved.isNullOrBlank()) GENERIC_SAF_MIME_TYPE else resolved
}

/**
 * Checks that [file] resolves inside [root] after canonicalizing symlinks.
 */
internal fun isFileWithinRoot(file: File, root: File): Boolean {
    val rootPath = root.canonicalFile.path
    val filePath = file.canonicalFile.path
    val prefix = if (rootPath.endsWith(File.separator)) rootPath else rootPath + File.separator
    return filePath.startsWith(prefix)
}

/**
 * Exports staged local files into an Android Storage Access Framework folder
 * chosen with `ACTION_OPEN_DOCUMENT_TREE`.
 */
object SafFileExportChannelHandler {
    private const val CHANNEL = "xyz.depollsoft.monkeyssh/saf_export"
    private const val TAG = "SafFileExport"

    fun attachToEngine(engine: FlutterEngine, applicationContext: Context) {
        val messenger = engine.dartExecutor.binaryMessenger
        MethodChannel(
            messenger,
            CHANNEL,
            StandardMethodCodec.INSTANCE,
            // Document providers can block on disk, another process, or cloud storage.
            messenger.makeBackgroundTaskQueue(),
        ).setMethodCallHandler { call, result ->
            handle(applicationContext, call, result)
        }
    }

    private fun handle(
        applicationContext: Context,
        call: MethodCall,
        result: MethodChannel.Result,
    ) {
        when (call.method) {
            "copyFilesToTree" -> copyFilesToTree(applicationContext, call, result)
            else -> result.notImplemented()
        }
    }

    private data class ExportFileSpec(
        val sourceFile: File,
        val fileName: String,
    )

    private fun copyFilesToTree(
        applicationContext: Context,
        call: MethodCall,
        result: MethodChannel.Result,
    ) {
        val treeUriString = call.argument<String>("treeUri")
        val rawFiles = call.argument<List<*>>("files")
        if (treeUriString.isNullOrBlank() || rawFiles == null) {
            result.error("invalid_arguments", "Tree URI and files are required", null)
            return
        }

        val treeUri = Uri.parse(treeUriString)
        if (treeUri.scheme != "content" || !DocumentsContract.isTreeUri(treeUri)) {
            result.error("invalid_tree_uri", "Destination must be a document tree URI", null)
            return
        }

        if (rawFiles.isEmpty()) {
            result.success(null)
            return
        }

        val cacheRoot = applicationContext.cacheDir
        val specs = ArrayList<ExportFileSpec>(rawFiles.size)
        for (entry in rawFiles) {
            val map = entry as? Map<*, *>
            val sourcePath = map?.get("sourcePath") as? String
            val fileName = map?.get("fileName") as? String
            if (sourcePath.isNullOrBlank() || fileName.isNullOrBlank()) {
                result.error("invalid_arguments", "Each file needs a sourcePath and fileName", null)
                return
            }
            val sourceFile = File(sourcePath)
            val withinCache = runCatching { isFileWithinRoot(sourceFile, cacheRoot) }.getOrDefault(false)
            if (!withinCache || !sourceFile.isFile) {
                result.error("invalid_source", "Source file is missing or outside cache", null)
                return
            }
            specs.add(ExportFileSpec(sourceFile = sourceFile, fileName = fileName))
        }

        try {
            val resolver = applicationContext.contentResolver
            val treeDocumentId = DocumentsContract.getTreeDocumentId(treeUri)
            val parentDocumentUri =
                DocumentsContract.buildDocumentUriUsingTree(treeUri, treeDocumentId)
            val takenNames = queryExistingChildNames(resolver, treeUri, treeDocumentId)

            for (spec in specs) {
                val targetName = chooseUniqueSafFileName(spec.fileName, takenNames)
                takenNames.add(targetName.lowercase(Locale.ROOT))
                val mimeType =
                    resolveSafMimeType(targetName) { extension ->
                        MimeTypeMap.getSingleton().getMimeTypeFromExtension(extension)
                    }
                val createdUri = createDocument(resolver, parentDocumentUri, targetName, mimeType)
                try {
                    copyFileToUri(resolver, spec.sourceFile, createdUri)
                } catch (error: Exception) {
                    try {
                        DocumentsContract.deleteDocument(resolver, createdUri)
                    } catch (_: Exception) {
                        // Best-effort cleanup for a failed export.
                    }
                    throw error
                }
            }
            result.success(null)
        } catch (error: SecurityException) {
            Log.w(TAG, "SAF export permission failure: ${error.javaClass.simpleName}")
            result.error("permission_denied", "Cannot write to the selected folder", null)
        } catch (error: Exception) {
            Log.w(TAG, "SAF export failed: ${error.javaClass.simpleName}")
            result.error("saf_export_failed", "Failed to save files to the selected folder", null)
        }
    }

    private fun queryExistingChildNames(
        resolver: ContentResolver,
        treeUri: Uri,
        treeDocumentId: String,
    ): MutableSet<String> {
        val names = HashSet<String>()
        val childrenUri = DocumentsContract.buildChildDocumentsUriUsingTree(treeUri, treeDocumentId)
        val projection = arrayOf(DocumentsContract.Document.COLUMN_DISPLAY_NAME)
        try {
            resolver.query(childrenUri, projection, null, null, null)?.use { cursor ->
                val column = cursor.getColumnIndex(DocumentsContract.Document.COLUMN_DISPLAY_NAME)
                if (column >= 0) {
                    while (cursor.moveToNext()) {
                        val name = cursor.getString(column)
                        if (!name.isNullOrEmpty()) {
                            names.add(name.lowercase(Locale.ROOT))
                        }
                    }
                }
            }
        } catch (_: Exception) {
            // Some providers do not support listing children; createDocument still avoids overwrites.
        }
        return names
    }

    private fun createDocument(
        resolver: ContentResolver,
        parentDocumentUri: Uri,
        displayName: String,
        mimeType: String,
    ): Uri {
        val created =
            try {
                DocumentsContract.createDocument(resolver, parentDocumentUri, mimeType, displayName)
            } catch (error: IllegalArgumentException) {
                if (mimeType == FALLBACK_SAF_MIME_TYPE) throw error
                null
            }
        if (created != null) {
            return created
        }
        if (mimeType != FALLBACK_SAF_MIME_TYPE) {
            val fallback =
                DocumentsContract.createDocument(
                    resolver,
                    parentDocumentUri,
                    FALLBACK_SAF_MIME_TYPE,
                    displayName,
                )
            if (fallback != null) {
                return fallback
            }
        }
        throw IOException("Document provider did not create the destination file")
    }

    private fun copyFileToUri(resolver: ContentResolver, sourceFile: File, targetUri: Uri) {
        val outputStream =
            resolver.openOutputStream(targetUri)
                ?: throw IOException("Document provider did not return a writable output stream")
        sourceFile.inputStream().use { input ->
            outputStream.use { output ->
                input.copyTo(output, bufferSize = COPY_BUFFER_SIZE_BYTES)
                output.flush()
            }
        }
    }
}
