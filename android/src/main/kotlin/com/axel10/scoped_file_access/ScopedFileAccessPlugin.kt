package com.axel10.scoped_file_access

import android.Manifest
import android.app.Activity
import android.content.ContentUris
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.net.Uri
import android.os.Build
import android.os.Environment
import android.os.ParcelFileDescriptor
import android.provider.DocumentsContract
import android.provider.MediaStore
import android.provider.OpenableColumns
import android.webkit.MimeTypeMap
import androidx.core.app.ActivityCompat
import androidx.core.content.ContextCompat
import androidx.documentfile.provider.DocumentFile
import io.flutter.embedding.engine.plugins.FlutterPlugin
import io.flutter.embedding.engine.plugins.activity.ActivityAware
import io.flutter.embedding.engine.plugins.activity.ActivityPluginBinding
import io.flutter.plugin.common.PluginRegistry
import kotlinx.coroutines.CancellableContinuation
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.cancel
import kotlinx.coroutines.launch
import kotlinx.coroutines.suspendCancellableCoroutine
import kotlinx.coroutines.withContext
import java.io.File
import java.io.FileInputStream
import java.io.FileOutputStream
import java.io.IOException
import java.io.InputStream
import java.util.UUID
import java.util.concurrent.ConcurrentHashMap
import kotlin.coroutines.resume

class ScopedFileAccessPlugin :
    FlutterPlugin,
    ActivityAware,
    PluginRegistry.ActivityResultListener,
    PluginRegistry.RequestPermissionsResultListener,
    AndroidSafHostApi {

    companion object {
        private const val REQUEST_PICK_DIRECTORY = 42119
        private const val REQUEST_MEDIA_WRITE_PERMISSION = 42120
        private const val REQUEST_MEDIA_READ_PERMISSION = 42121
        private const val MAX_LIST_FILES_LIMIT = 50000
    }

    private var context: Context? = null
    private var activity: Activity? = null
    private var activityBinding: ActivityPluginBinding? = null
    private var pendingDirectoryContinuation: CancellableContinuation<AndroidSafDirectoryPickResult?>? = null
    private var pendingWritePermissionContinuation: CancellableContinuation<Boolean>? = null
    private var pendingReadPermissionContinuation: CancellableContinuation<Boolean>? = null
    private val activeReadStreams = ConcurrentHashMap<String, InputStream>()

    // --- 「用 Vynody 打开文件」-------------------------------------------------
    // intent 由插件自己接：启动 intent 在 onAttachedToActivity 读，运行中到达的
    // 走 addOnNewIntentListener。解析成可读路径后排队或推给 Dart。
    private var openedFilesApi: AndroidOpenedFilesFlutterApi? = null
    private var openedFilesScope = CoroutineScope(Dispatchers.IO + SupervisorJob())
    private val pendingOpenedPaths = mutableListOf<String>()
    private var isOpenedFilesReady = false
    /** 启动 intent 的对象身份。配置变更会用同一个 Intent 重新 attach，靠它去重。 */
    private var lastLaunchIntentIdentity: Int? = null
    private var newIntentListener: ((Intent) -> Boolean)? = null

    override fun onAttachedToEngine(binding: FlutterPlugin.FlutterPluginBinding) {
        context = binding.applicationContext
        AndroidSafHostApi.setUp(binding.binaryMessenger, this)
        openedFilesApi = AndroidOpenedFilesFlutterApi(binding.binaryMessenger)
        // engine 可能被 detach 后再 attach（add-to-app / 重建），每次重建 scope。
        openedFilesScope = CoroutineScope(Dispatchers.IO + SupervisorJob())
    }

    override fun onDetachedFromEngine(binding: FlutterPlugin.FlutterPluginBinding) {
        AndroidSafHostApi.setUp(binding.binaryMessenger, null)
        activeReadStreams.values.forEach { stream -> runCatching { stream.close() } }
        activeReadStreams.clear()
        openedFilesApi = null
        openedFilesScope.cancel()
        context = null
    }

    override fun onAttachedToActivity(binding: ActivityPluginBinding) {
        activity = binding.activity
        activityBinding = binding
        binding.addActivityResultListener(this)
        binding.addRequestPermissionsResultListener(this)
        attachOpenedFilesIntents(binding)
    }

    override fun onDetachedFromActivityForConfigChanges() {
        detachOpenedFilesIntents()
        activityBinding?.removeActivityResultListener(this)
        activityBinding?.removeRequestPermissionsResultListener(this)
        activityBinding = null
        activity = null
    }

    override fun onReattachedToActivityForConfigChanges(binding: ActivityPluginBinding) {
        activity = binding.activity
        activityBinding = binding
        binding.addActivityResultListener(this)
        binding.addRequestPermissionsResultListener(this)
        attachOpenedFilesIntents(binding)
    }

    override fun onDetachedFromActivity() {
        detachOpenedFilesIntents()
        activityBinding?.removeActivityResultListener(this)
        activityBinding?.removeRequestPermissionsResultListener(this)
        activityBinding = null
        activity = null
    }

    override fun onRequestPermissionsResult(
        requestCode: Int,
        permissions: Array<out String>,
        grantResults: IntArray,
    ): Boolean {
        if (requestCode != REQUEST_MEDIA_READ_PERMISSION) {
            return false
        }
        // 无论结果如何都要回传，永久拒绝（grantResults 为空或全 deny）时返回 false，
        // 由 Dart 侧决定是否引导用户去系统设置，插件不抛异常。
        val continuation = pendingReadPermissionContinuation
        pendingReadPermissionContinuation = null
        if (continuation != null && continuation.isActive) {
            val granted = grantResults.isNotEmpty() &&
                grantResults.all { it == PackageManager.PERMISSION_GRANTED }
            continuation.resume(granted)
        }
        return true
    }

    override fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?): Boolean {
        if (requestCode == REQUEST_MEDIA_WRITE_PERMISSION) {
            val continuation = pendingWritePermissionContinuation
            pendingWritePermissionContinuation = null
            if (continuation != null && continuation.isActive) {
                continuation.resume(resultCode == Activity.RESULT_OK)
            }
            return true
        }
        if (requestCode != REQUEST_PICK_DIRECTORY) {
            return false
        }

        val continuation = pendingDirectoryContinuation
        pendingDirectoryContinuation = null
        if (continuation == null || !continuation.isActive) {
            return true
        }

        if (resultCode != Activity.RESULT_OK || data?.data == null) {
            continuation.resume(null)
            return true
        }

        val treeUri = data.data!!
        val resolver = (activity ?: context)?.contentResolver
        if (resolver != null) {
            val rawFlags = data.flags and
                (Intent.FLAG_GRANT_READ_URI_PERMISSION or Intent.FLAG_GRANT_WRITE_URI_PERMISSION)
            val takeFlags = if (rawFlags != 0) {
                rawFlags
            } else {
                Intent.FLAG_GRANT_READ_URI_PERMISSION or Intent.FLAG_GRANT_WRITE_URI_PERMISSION
            }
            try {
                resolver.takePersistableUriPermission(treeUri, takeFlags)
            } catch (_: SecurityException) {
                // Best effort: some custom providers grant non-persistable permissions.
            }
        }

        continuation.resume(
            AndroidSafDirectoryPickResult(
                treeUri = treeUri.toString(),
                displayPath = resolveDisplayPath(treeUri),
            ),
        )
        return true
    }

    override suspend fun pickDirectory(initialPath: String?): AndroidSafDirectoryPickResult? {
        val safeActivity = activity
            ?: throw FlutterError("NO_ACTIVITY", "Android activity is not available.", null)

        if (pendingDirectoryContinuation != null) {
            throw FlutterError("PICKER_ALREADY_ACTIVE", "A directory picker is already active.", null)
        }

        return suspendCancellableCoroutine { continuation ->
            pendingDirectoryContinuation = continuation
            continuation.invokeOnCancellation {
                if (pendingDirectoryContinuation === continuation) {
                    pendingDirectoryContinuation = null
                }
            }

            val intent = Intent(Intent.ACTION_OPEN_DOCUMENT_TREE).apply {
                addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
                addFlags(Intent.FLAG_GRANT_WRITE_URI_PERMISSION)
                addFlags(Intent.FLAG_GRANT_PERSISTABLE_URI_PERMISSION)
                if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                    val initialUri = buildInitialUri(initialPath)
                    if (initialUri != null) {
                        putExtra(DocumentsContract.EXTRA_INITIAL_URI, initialUri)
                    }
                }
            }

            try {
                safeActivity.startActivityForResult(intent, REQUEST_PICK_DIRECTORY)
            } catch (e: Exception) {
                if (pendingDirectoryContinuation === continuation) {
                    pendingDirectoryContinuation = null
                }
                if (continuation.isActive) {
                    continuation.resumeWith(Result.failure(FlutterError("PICK_FAILED", e.message, null)))
                }
            }
        }
    }

    override suspend fun saveFileFromPath(
        treeUri: String,
        sourcePath: String,
        relativePath: String,
        overwrite: Boolean,
    ): AndroidSafSaveResult = withContext(Dispatchers.IO) {
        val ctx = requireContext()
        val parsedTreeUri = Uri.parse(treeUri)
        val (created, resolvedRelative) = createTargetDocument(ctx, parsedTreeUri, relativePath, overwrite)

        try {
            FileInputStream(File(sourcePath)).use { fileIn ->
                ctx.contentResolver.openFileDescriptor(created.uri, "w")?.use { pfd ->
                    FileOutputStream(pfd.fileDescriptor).use { fileOut ->
                        val inChannel = fileIn.channel
                        val outChannel = fileOut.channel
                        var transferred = 0L
                        val total = inChannel.size()
                        while (transferred < total) {
                            val chunk = inChannel.transferTo(transferred, total - transferred, outChannel)
                            if (chunk <= 0) break
                            transferred += chunk
                        }
                    }
                } ?: throw IOException("Failed to open output file descriptor.")
            }
        } catch (e: Exception) {
            runCatching { created.delete() }
            throw FlutterError("SAVE_FAILED", e.message ?: "Failed to save file via SAF.", null)
        }

        AndroidSafSaveResult(
            savedUri = created.uri.toString(),
            displayPath = buildDisplayPath(parsedTreeUri, resolvedRelative),
        )
    }

    override suspend fun saveBytes(
        treeUri: String,
        bytes: ByteArray,
        relativePath: String,
        overwrite: Boolean,
    ): AndroidSafSaveResult = withContext(Dispatchers.IO) {
        val ctx = requireContext()
        val parsedTreeUri = Uri.parse(treeUri)
        val (created, resolvedRelative) = createTargetDocument(ctx, parsedTreeUri, relativePath, overwrite)

        try {
            ctx.contentResolver.openOutputStream(created.uri, "w")?.use { output ->
                output.write(bytes)
                output.flush()
            } ?: throw IOException("Failed to open SAF output stream.")
        } catch (e: Exception) {
            runCatching { created.delete() }
            throw FlutterError("SAVE_FAILED", e.message ?: "Failed to write bytes via SAF.", null)
        }

        AndroidSafSaveResult(
            savedUri = created.uri.toString(),
            displayPath = buildDisplayPath(parsedTreeUri, resolvedRelative),
        )
    }

    override suspend fun readBytes(treeUri: String, relativePath: String): ByteArray? =
        withContext(Dispatchers.IO) {
            val ctx = requireContext()
            val doc = findDocument(ctx, Uri.parse(treeUri), relativePath) ?: return@withContext null
            if (!doc.isFile) return@withContext null
            readBytesInternal(ctx, doc.uri)
        }

    override suspend fun readBytesFromUri(uri: String): ByteArray? =
        withContext(Dispatchers.IO) {
            val ctx = requireContext()
            readBytesInternal(ctx, Uri.parse(uri))
        }

    override suspend fun fileExists(treeUri: String, relativePath: String): Boolean =
        withContext(Dispatchers.IO) {
            val ctx = requireContext()
            val doc = findDocument(ctx, Uri.parse(treeUri), relativePath) ?: return@withContext false
            doc.exists() && doc.isFile
        }

    override suspend fun directoryExists(treeUri: String, relativePath: String?): Boolean =
        withContext(Dispatchers.IO) {
            val ctx = requireContext()
            val parsed = Uri.parse(treeUri)
            val doc = if (relativePath.isNullOrEmpty() || relativePath == ".") {
                DocumentFile.fromTreeUri(ctx, parsed)
            } else {
                findDocument(ctx, parsed, relativePath)
            } ?: return@withContext false
            doc.exists() && doc.isDirectory
        }

    override suspend fun stat(treeUri: String, relativePath: String): AndroidSafStatResult? =
        withContext(Dispatchers.IO) {
            val ctx = requireContext()
            val parsed = Uri.parse(treeUri)
            val doc = if (relativePath.isEmpty() || relativePath == ".") {
                DocumentFile.fromTreeUri(ctx, parsed)
            } else {
                findDocument(ctx, parsed, relativePath)
            } ?: return@withContext null
            if (!doc.exists()) return@withContext null
            AndroidSafStatResult(
                exists = true,
                isDirectory = doc.isDirectory,
                size = if (doc.isDirectory) 0L else doc.length(),
                lastModifiedMs = doc.lastModified(),
            )
        }

    override suspend fun statUri(uri: String): AndroidSafStatResult? =
        withContext(Dispatchers.IO) {
            val ctx = requireContext()
            val parsed = Uri.parse(uri)
            val doc = DocumentFile.fromSingleUri(ctx, parsed)
            if (doc != null && doc.exists()) {
                return@withContext AndroidSafStatResult(
                    exists = true,
                    isDirectory = doc.isDirectory,
                    size = if (doc.isDirectory) 0L else doc.length(),
                    lastModifiedMs = doc.lastModified(),
                )
            }
            // Non-DocumentsContract content:// URIs (e.g. MediaStore) are not
            // recognized by DocumentFile.fromSingleUri; fall back to
            // ContentResolver query / AssetFileDescriptor.
            statGenericContentUri(ctx, parsed)
        }

    private fun statGenericContentUri(ctx: Context, parsed: Uri): AndroidSafStatResult? {
        val resolver = ctx.contentResolver
        val queried = runCatching {
            resolver.query(
                parsed,
                arrayOf(OpenableColumns.SIZE, MediaStore.MediaColumns.DATE_MODIFIED),
                null,
                null,
                null,
            )?.use { cursor ->
                if (!cursor.moveToFirst()) return@use null
                val sizeIndex = cursor.getColumnIndex(OpenableColumns.SIZE)
                val modIndex = cursor.getColumnIndex(MediaStore.MediaColumns.DATE_MODIFIED)
                val size = if (sizeIndex >= 0 && !cursor.isNull(sizeIndex)) {
                    cursor.getLong(sizeIndex).coerceAtLeast(0L)
                } else {
                    0L
                }
                val dateModSec = if (modIndex >= 0 && !cursor.isNull(modIndex)) {
                    cursor.getLong(modIndex).coerceAtLeast(0L)
                } else {
                    0L
                }
                AndroidSafStatResult(
                    exists = true,
                    isDirectory = false,
                    size = size,
                    lastModifiedMs = dateModSec * 1000L,
                )
            }
        }.getOrNull()
        if (queried != null) return queried

        val sizeOnly = runCatching {
            resolver.query(
                parsed,
                arrayOf(OpenableColumns.SIZE),
                null,
                null,
                null,
            )?.use { cursor ->
                if (!cursor.moveToFirst()) return@use null
                val sizeIndex = cursor.getColumnIndex(OpenableColumns.SIZE)
                val size = if (sizeIndex >= 0 && !cursor.isNull(sizeIndex)) {
                    cursor.getLong(sizeIndex).coerceAtLeast(0L)
                } else {
                    0L
                }
                AndroidSafStatResult(
                    exists = true,
                    isDirectory = false,
                    size = size,
                    lastModifiedMs = 0L,
                )
            }
        }.getOrNull()
        if (sizeOnly != null) return sizeOnly

        return runCatching {
            resolver.openAssetFileDescriptor(parsed, "r")?.use { afd ->
                AndroidSafStatResult(
                    exists = true,
                    isDirectory = false,
                    size = if (afd.length >= 0L) afd.length else 0L,
                    lastModifiedMs = 0L,
                )
            }
        }.getOrNull()
    }

    override suspend fun deleteFile(treeUri: String, relativePath: String): Boolean =
        withContext(Dispatchers.IO) {
            val ctx = requireContext()
            val doc = findDocument(ctx, Uri.parse(treeUri), relativePath) ?: return@withContext false
            doc.delete()
        }

    override suspend fun deleteUri(uri: String): Boolean =
        withContext(Dispatchers.IO) {
            val ctx = requireContext()
            val parsed = Uri.parse(uri)
            val doc = DocumentFile.fromSingleUri(ctx, parsed) ?: return@withContext false
            doc.delete()
        }

    override suspend fun writeBytesToUri(uri: String, bytes: ByteArray): Boolean =
        withContext(Dispatchers.IO) {
            val ctx = requireContext()
            val parsed = Uri.parse(uri)
            ctx.contentResolver.openOutputStream(parsed, "wt")?.use { output ->
                output.write(bytes)
                output.flush()
                return@withContext true
            }
            false
        }

    override suspend fun saveFileFromPathToUri(uri: String, sourcePath: String): Boolean =
        withContext(Dispatchers.IO) {
            val ctx = requireContext()
            val parsed = Uri.parse(uri)
            FileInputStream(File(sourcePath)).use { fileIn ->
                ctx.contentResolver.openFileDescriptor(parsed, "wt")?.use { pfd ->
                    FileOutputStream(pfd.fileDescriptor).use { fileOut ->
                        val inChannel = fileIn.channel
                        val outChannel = fileOut.channel
                        var transferred = 0L
                        val total = inChannel.size()
                        while (transferred < total) {
                            val chunk = inChannel.transferTo(transferred, total - transferred, outChannel)
                            if (chunk <= 0) break
                            transferred += chunk
                        }
                        return@withContext true
                    }
                }
            }
            false
        }

    override suspend fun listFiles(
        treeUri: String,
        relativeSubPath: String,
        recursive: Boolean,
        extensions: List<String>?,
    ): List<String> {
        return listFileEntries(
            treeUri = treeUri,
            relativeSubPath = relativeSubPath,
            recursive = recursive,
            extensions = extensions,
        ).map { it.relativePath }
    }

    override suspend fun listFileEntries(
        treeUri: String,
        relativeSubPath: String,
        recursive: Boolean,
        extensions: List<String>?,
    ): List<AndroidSafFileEntry> = withContext(Dispatchers.IO) {
        val ctx = requireContext()
        val parsedTreeUri = Uri.parse(treeUri)
        val tree = DocumentFile.fromTreeUri(ctx, parsedTreeUri)
            ?: throw FlutterError("LIST_FAILED", "Failed to resolve SAF tree URI.", null)

        var targetDir: DocumentFile = tree
        if (relativeSubPath.isNotEmpty() && relativeSubPath != ".") {
            val segments = splitRelativeSegments(relativeSubPath)
            for (segment in segments) {
                val next = targetDir.findFile(segment)
                if (next == null || !next.isDirectory) {
                    return@withContext emptyList()
                }
                targetDir = next
            }
        }

        val normalizedExtensions = extensions
            ?.map { it.trim().lowercase().removePrefix(".") }
            ?.filter { it.isNotEmpty() }
            ?.toSet()

        val resolver = ctx.contentResolver
        val results = mutableListOf<AndroidSafFileEntry>()
        val targetDocId = DocumentsContract.getDocumentId(targetDir.uri)
        val queue = ArrayDeque<Pair<String, String>>()
        queue.add(Pair(targetDocId, ""))

        while (queue.isNotEmpty()) {
            val (currentDocId, relativePrefix) = queue.removeFirst()
            val childrenUri = DocumentsContract.buildChildDocumentsUriUsingTree(parsedTreeUri, currentDocId)
            val projection = arrayOf(
                DocumentsContract.Document.COLUMN_DOCUMENT_ID,
                DocumentsContract.Document.COLUMN_DISPLAY_NAME,
                DocumentsContract.Document.COLUMN_MIME_TYPE,
                DocumentsContract.Document.COLUMN_SIZE,
                DocumentsContract.Document.COLUMN_LAST_MODIFIED,
            )

            resolver.query(childrenUri, projection, null, null, null)?.use { cursor ->
                val idIdx = cursor.getColumnIndexOrThrow(DocumentsContract.Document.COLUMN_DOCUMENT_ID)
                val nameIdx = cursor.getColumnIndexOrThrow(DocumentsContract.Document.COLUMN_DISPLAY_NAME)
                val mimeIdx = cursor.getColumnIndexOrThrow(DocumentsContract.Document.COLUMN_MIME_TYPE)
                val sizeIdx = cursor.getColumnIndex(DocumentsContract.Document.COLUMN_SIZE)
                val mtimeIdx = cursor.getColumnIndex(DocumentsContract.Document.COLUMN_LAST_MODIFIED)

                while (cursor.moveToNext()) {
                    val childId = cursor.getString(idIdx)
                    val displayName = cursor.getString(nameIdx) ?: continue
                    val mimeType = cursor.getString(mimeIdx) ?: ""

                    if (displayName.startsWith(".") || displayName.startsWith("._")) {
                        continue
                    }

                    val relPath = if (relativePrefix.isEmpty()) {
                        displayName
                    } else {
                        "$relativePrefix/$displayName"
                    }

                    if (mimeType == DocumentsContract.Document.MIME_TYPE_DIR) {
                        if (recursive) {
                            queue.add(Pair(childId, relPath))
                        }
                    } else {
                        if (normalizedExtensions.isNullOrEmpty() ||
                            normalizedExtensions.contains(getExtension(displayName).lowercase())
                        ) {
                            val size = if (sizeIdx >= 0 && !cursor.isNull(sizeIdx)) cursor.getLong(sizeIdx) else 0L
                            val lastModified = if (mtimeIdx >= 0 && !cursor.isNull(mtimeIdx)) cursor.getLong(mtimeIdx) else 0L
                            results.add(
                                AndroidSafFileEntry(
                                    relativePath = relPath,
                                    size = size,
                                    lastModifiedMs = lastModified,
                                ),
                            )
                            if (results.size >= MAX_LIST_FILES_LIMIT) {
                                return@withContext results
                            }
                        }
                    }
                }
            }
        }

        results
    }

    override suspend fun openReadStream(uri: String): String? =
        withContext(Dispatchers.IO) {
            val ctx = requireContext()
            val inputStream: InputStream = if (uri.startsWith("content://")) {
                ctx.contentResolver.openInputStream(Uri.parse(uri)) ?: return@withContext null
            } else {
                val file = File(uri)
                if (!file.exists()) return@withContext null
                FileInputStream(file)
            }
            val streamId = UUID.randomUUID().toString()
            activeReadStreams[streamId] = inputStream
            streamId
        }

    override suspend fun readStreamChunk(streamId: String, maxBytes: Long): ByteArray? =
        withContext(Dispatchers.IO) {
            val stream = activeReadStreams[streamId] ?: return@withContext null
            val safeSize = maxBytes.coerceIn(4096L, 1024L * 1024L).toInt()
            val buffer = ByteArray(safeSize)
            val bytesRead = stream.read(buffer)
            if (bytesRead <= 0) {
                return@withContext null
            }
            if (bytesRead == safeSize) buffer else buffer.copyOf(bytesRead)
        }

    override suspend fun closeReadStream(streamId: String) {
        withContext(Dispatchers.IO) {
            activeReadStreams.remove(streamId)?.let { stream ->
                runCatching { stream.close() }
            }
        }
    }

    override suspend fun openFileDescriptor(uri: String, mode: String): Long? =
        withContext(Dispatchers.IO) {
            val ctx = requireContext()
            val normalizedMode = mode.trim().ifEmpty { "r" }
            if (uri.startsWith("content://")) {
                val parsed = Uri.parse(uri)
                val pfd = ctx.contentResolver.openFileDescriptor(parsed, normalizedMode)
                    ?: return@withContext null
                return@withContext pfd.detachFd().toLong()
            }

            val file = File(uri)
            if (!file.exists() && !normalizedMode.contains("w")) {
                return@withContext null
            }
            val modeBits = ParcelFileDescriptor.parseMode(normalizedMode)
            ParcelFileDescriptor.open(file, modeBits).detachFd().toLong()
        }

    // MARK: - Internal Helpers

    private fun requireContext(): Context {
        return activity ?: context
            ?: throw FlutterError("NO_CONTEXT", "Android context is not available.", null)
    }

    private fun readBytesInternal(ctx: Context, uri: Uri): ByteArray? {
        return ctx.contentResolver.openInputStream(uri)?.use { it.readBytes() }
    }

    private fun findDocument(ctx: Context, treeUri: Uri, relativePath: String): DocumentFile? {
        val tree = DocumentFile.fromTreeUri(ctx, treeUri) ?: return null
        val segments = splitRelativeSegments(relativePath)
        if (segments.isEmpty()) return null

        var current: DocumentFile = tree
        for (i in 0 until segments.size - 1) {
            val next = current.findFile(segments[i]) ?: return null
            if (!next.isDirectory) return null
            current = next
        }
        return current.findFile(segments.last())
    }

    private fun createTargetDocument(
        ctx: Context,
        treeUri: Uri,
        relativePath: String,
        overwrite: Boolean,
    ): Pair<DocumentFile, String> {
        val tree = DocumentFile.fromTreeUri(ctx, treeUri)
            ?: throw FlutterError("SAVE_FAILED", "Failed to resolve SAF tree URI.", null)

        val segments = splitRelativeSegments(relativePath)
        if (segments.isEmpty()) {
            throw FlutterError("INVALID_ARGUMENT", "Invalid relativePath: $relativePath", null)
        }

        var currentDir = tree
        for (i in 0 until segments.size - 1) {
            val segment = segments[i]
            var nextDir = currentDir.findFile(segment)
            if (nextDir == null) {
                nextDir = currentDir.createDirectory(segment)
            }
            if (nextDir == null || !nextDir.isDirectory) {
                throw FlutterError("SAVE_FAILED", "Failed to resolve or create directory: $segment", null)
            }
            currentDir = nextDir
        }

        val targetName = segments.last()
        var resolvedName = targetName
        val existing = currentDir.findFile(targetName)
        if (existing != null) {
            if (overwrite) {
                existing.delete()
            } else {
                val dotIndex = targetName.lastIndexOf('.')
                val base = if (dotIndex >= 0) targetName.substring(0, dotIndex) else targetName
                val ext = if (dotIndex >= 0) targetName.substring(dotIndex) else ""
                var index = 1
                var candidate = "$base ($index)$ext"
                while (currentDir.findFile(candidate) != null && index < 1000) {
                    index++
                    candidate = "$base ($index)$ext"
                }
                resolvedName = candidate
            }
        }

        val created = currentDir.createFile(mimeTypeForFileName(resolvedName), resolvedName)
            ?: throw FlutterError("SAVE_FAILED", "Failed to create file: $resolvedName", null)
        val resolvedRelative = (segments.dropLast(1) + resolvedName).joinToString("/")
        return Pair(created, resolvedRelative)
    }

    private fun splitRelativeSegments(path: String): List<String> {
        return path.replace('\\', '/')
            .split('/')
            .filter { it.isNotEmpty() && it != "." && it != ".." }
    }

    private fun buildInitialUri(initialPath: String?): Uri? {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.O) return null
        val trimmed = initialPath?.trim().orEmpty()
        if (trimmed.startsWith("content://")) {
            return Uri.parse(trimmed)
        }
        val docId = when {
            trimmed.startsWith("/storage/emulated/0/") ->
                "primary:" + trimmed.removePrefix("/storage/emulated/0/").trim('/')
            trimmed == "/storage/emulated/0" -> "primary:"
            else -> "primary:${Environment.DIRECTORY_MUSIC}"
        }
        return DocumentsContract.buildDocumentUri(
            "com.android.externalstorage.documents",
            docId,
        )
    }

    private fun resolveDisplayPath(treeUri: Uri): String {
        return try {
            val docId = DocumentsContract.getTreeDocumentId(treeUri)
            val colonIdx = docId.indexOf(':')
            if (colonIdx >= 0) {
                val volume = docId.substring(0, colonIdx)
                val rel = docId.substring(colonIdx + 1).trimStart('/')
                val root = if ("primary".equals(volume, ignoreCase = true)) {
                    Environment.getExternalStorageDirectory().toString()
                } else {
                    "/storage/$volume"
                }
                if (rel.isEmpty()) root else "$root/$rel"
            } else {
                treeUri.toString()
            }
        } catch (_: Exception) {
            treeUri.toString()
        }
    }

    private fun buildDisplayPath(treeUri: Uri, relativePath: String): String {
        val base = resolveDisplayPath(treeUri).trimEnd('/')
        val rel = relativePath.trimStart('/')
        return if (rel.isEmpty()) base else "$base/$rel"
    }

    private fun getExtension(fileName: String): String {
        val dot = fileName.lastIndexOf('.')
        return if (dot in 0 until fileName.length - 1) fileName.substring(dot + 1) else ""
    }

    private fun mimeTypeForFileName(fileName: String): String {
        val ext = getExtension(fileName).lowercase()
        if (ext.isEmpty()) return "application/octet-stream"
        return MimeTypeMap.getSingleton().getMimeTypeFromExtension(ext)
            ?: when (ext) {
                "flac" -> "audio/flac"
                "mp3" -> "audio/mpeg"
                "m4a", "m4b", "mp4" -> "audio/mp4"
                "aac" -> "audio/aac"
                "ogg", "opus" -> "audio/ogg"
                "wav" -> "audio/wav"
                "lrc" -> "text/plain"
                else -> "application/octet-stream"
            }
    }

    override suspend fun hasMediaReadPermission(): Boolean {
        val ctx = activity ?: context ?: return false
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R && Environment.isExternalStorageManager()) {
            return true
        }
        return ContextCompat.checkSelfPermission(ctx, mediaReadPermission()) ==
            PackageManager.PERMISSION_GRANTED
    }

    // SDK 版本阶梯只存在于这一处：Android 13+ 用 READ_MEDIA_AUDIO，
    // 以下用 READ_EXTERNAL_STORAGE。调用方不需要知道这一区别。
    //
    // 注意 Android 13+ 授予的是「媒体库可见性」，不代表外部存储可被
    // dart:io 直接读取，拿 SAF 授权仍然是访问目录内文件的唯一途径。
    private fun mediaReadPermission(): String =
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
            Manifest.permission.READ_MEDIA_AUDIO
        } else {
            Manifest.permission.READ_EXTERNAL_STORAGE
        }

    override suspend fun requestMediaReadPermission(): Boolean {
        // 已经可用时不弹窗：包含 MANAGE_EXTERNAL_STORAGE 已授权的情况。
        if (hasMediaReadPermission()) return true
        val currentActivity = activity ?: return false
        return withContext(Dispatchers.Main) {
            suspendCancellableCoroutine { cont ->
                pendingReadPermissionContinuation?.takeIf { it.isActive }?.resume(false)
                pendingReadPermissionContinuation = cont
                cont.invokeOnCancellation { pendingReadPermissionContinuation = null }
                try {
                    ActivityCompat.requestPermissions(
                        currentActivity,
                        arrayOf(mediaReadPermission()),
                        REQUEST_MEDIA_READ_PERMISSION,
                    )
                } catch (_: Exception) {
                    // 没有 Activity / 系统拒绝受理时不要挂死协程。
                    if (cont.isActive) {
                        pendingReadPermissionContinuation = null
                        cont.resume(false)
                    }
                }
            }
        }
    }

    override suspend fun requestWritePermissions(urisOrPaths: List<String>): Map<String, String?> {
        if (urisOrPaths.isEmpty()) return emptyMap()
        val currentActivity = activity
        val ctx = currentActivity ?: context ?: return urisOrPaths.associateWith { null }

        val results = LinkedHashMap<String, String?>()
        val pendingUris = ArrayList<Uri>()
        val uriToInputs = LinkedHashMap<Uri, MutableList<String>>()

        for (raw in urisOrPaths) {
            val trimmed = raw.trim()
            if (trimmed.isEmpty()) {
                results[raw] = null
                continue
            }
            if (trimmed.startsWith("content://")) {
                val uri = Uri.parse(trimmed)
                pendingUris.add(uri)
                uriToInputs.getOrPut(uri) { mutableListOf() }.add(raw)
                continue
            }
            val file = File(trimmed)
            if (file.exists() && file.canWrite()) {
                results[raw] = trimmed
                continue
            }
            val mediaUri = resolveMediaStoreAudioUri(ctx, trimmed)
            if (mediaUri != null) {
                pendingUris.add(mediaUri)
                uriToInputs.getOrPut(mediaUri) { mutableListOf() }.add(raw)
            } else {
                results[raw] = null
            }
        }

        if (pendingUris.isEmpty() || Build.VERSION.SDK_INT < Build.VERSION_CODES.R || currentActivity == null) {
            for ((uri, inputs) in uriToInputs) {
                val fallback = if (Build.VERSION.SDK_INT < Build.VERSION_CODES.R) uri.toString() else null
                for (input in inputs) {
                    results[input] = fallback
                }
            }
            return results
        }
        // 上面的判空让 currentActivity 在这里是智能转换后的非空类型：
        // 没有 Activity 时无法弹系统写权限对话框，只能走 fallback。
        val hostActivity = currentActivity

        val granted = try {
            val distinctUris = pendingUris.distinct()
            val pendingIntent = MediaStore.createWriteRequest(ctx.contentResolver, distinctUris)
            pendingWritePermissionContinuation?.takeIf { it.isActive }?.resume(false)
            // startIntentSenderForResult 必须在主线程发起。
            withContext(Dispatchers.Main) {
                suspendCancellableCoroutine<Boolean> { cont ->
                    pendingWritePermissionContinuation = cont
                    try {
                        hostActivity.startIntentSenderForResult(
                            pendingIntent.intentSender,
                            REQUEST_MEDIA_WRITE_PERMISSION,
                            null,
                            0,
                            0,
                            0,
                        )
                    } catch (_: Exception) {
                        if (cont.isActive) {
                            pendingWritePermissionContinuation = null
                            cont.resume(false)
                        }
                    }
                }
            }
        } catch (_: Exception) {
            false
        }

        for ((uri, inputs) in uriToInputs) {
            for (input in inputs) {
                results[input] = if (granted) uri.toString() else null
            }
        }
        return results
    }

    private fun resolveMediaStoreAudioUri(ctx: Context, filePath: String): Uri? {
        val projection = arrayOf(MediaStore.Audio.Media._ID)
        val selection = "${MediaStore.Audio.Media.DATA} = ?"
        return runCatching {
            ctx.contentResolver.query(
                MediaStore.Audio.Media.EXTERNAL_CONTENT_URI,
                projection,
                selection,
                arrayOf(filePath),
                null,
            )?.use { cursor ->
                if (cursor.moveToFirst()) {
                    val id = cursor.getLong(0)
                    ContentUris.withAppendedId(MediaStore.Audio.Media.EXTERNAL_CONTENT_URI, id)
                } else {
                    null
                }
            }
        }.getOrNull()
    }
    // --- 外部打开文件 ---------------------------------------------------------

    override suspend fun drainPendingOpenedFiles(): List<String> {
        isOpenedFilesReady = true
        synchronized(pendingOpenedPaths) {
            val paths = pendingOpenedPaths.toList()
            pendingOpenedPaths.clear()
            return paths
        }
    }

    private fun attachOpenedFilesIntents(binding: ActivityPluginBinding) {
        // 只认「打开文件」这一类 intent。返回 true 表示已消费：Flutter 分发
        // new intent 时会停下，所以不能对所有 intent 都返回 true，否则会把
        // 别的插件的 intent（媒体按键、深链等）吞掉。
        val listener: (Intent) -> Boolean = { intent ->
            if (!isOpenFileIntent(intent)) {
                false
            } else {
                dispatchOpenedIntent(intent)
                true
            }
        }
        newIntentListener = listener
        binding.addOnNewIntentListener(listener)
        maybeHandleLaunchIntent(binding.activity.intent)
    }

    private fun detachOpenedFilesIntents() {
        val listener = newIntentListener ?: return
        activityBinding?.removeOnNewIntentListener(listener)
        newIntentListener = null
    }

    /**
     * 冷启动那一次 intent。
     *
     * 配置变更会让同一个 Intent 实例重新 attach 一次，所以按**对象身份**去重。
     * 不能用「action + uri 相同」去重，否则用户连续两次打开同一个文件时第二次会被吞掉。
     */
    private fun maybeHandleLaunchIntent(intent: Intent?) {
        if (intent == null || !isOpenFileIntent(intent)) return
        val identity = System.identityHashCode(intent)
        if (identity == lastLaunchIntentIdentity) return
        lastLaunchIntentIdentity = identity
        dispatchOpenedIntent(intent)
    }

    private fun isOpenFileIntent(intent: Intent): Boolean = when (intent.action) {
        Intent.ACTION_VIEW,
        Intent.ACTION_EDIT,
        Intent.ACTION_SEND,
        Intent.ACTION_SEND_MULTIPLE,
        -> true
        else -> false
    }

    private fun dispatchOpenedIntent(intent: Intent) {
        if (!isOpenFileIntent(intent)) return
        val uris = collectIntentUris(intent)
        if (uris.isEmpty()) return
        openedFilesScope.launch {
            val paths = ArrayList<String>(uris.size)
            for (uri in uris) {
                val path = runCatching { resolveUriToReadablePath(uri) }.getOrNull()
                if (!path.isNullOrBlank() && !paths.contains(path)) {
                    paths.add(path)
                }
            }
            if (paths.isEmpty()) return@launch
            deliverOpenedPaths(paths)
        }
    }

    private suspend fun deliverOpenedPaths(paths: List<String>) {
        val api = openedFilesApi
        if (api == null || !isOpenedFilesReady) {
            synchronized(pendingOpenedPaths) { pendingOpenedPaths.addAll(paths) }
            return
        }
        withContext(Dispatchers.Main) {
            runCatching { api.onOpenedFiles(paths) }
        }
    }

    private fun collectIntentUris(intent: Intent): List<Uri> {
        val uris = LinkedHashSet<Uri>()
        intent.data?.let { uris.add(it) }

        if (intent.action == Intent.ACTION_SEND) {
            val stream = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
                intent.getParcelableExtra(Intent.EXTRA_STREAM, Uri::class.java)
            } else {
                @Suppress("DEPRECATION")
                intent.getParcelableExtra<Uri>(Intent.EXTRA_STREAM)
            }
            stream?.let { uris.add(it) }
        }

        if (intent.action == Intent.ACTION_SEND_MULTIPLE) {
            val streams = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
                intent.getParcelableArrayListExtra(Intent.EXTRA_STREAM, Uri::class.java)
            } else {
                @Suppress("DEPRECATION")
                intent.getParcelableArrayListExtra<Uri>(Intent.EXTRA_STREAM)
            }
            streams?.forEach { uris.add(it) }
        }

        intent.clipData?.let { clip ->
            for (index in 0 until clip.itemCount) {
                clip.getItemAt(index).uri?.let { uris.add(it) }
            }
        }
        return uris.toList()
    }

    /**
     * 把外部给的 URI 变成应用能直接读的路径。
     *
     * 优先还原真实路径（MediaStore / externalstorage 文档），实在拿不到才把流拷进
     * `cacheDir/external_opened` 兜底。调用方（Dart）只消费路径，不需要知道这里
     * 走过哪条分支。
     */
    private fun resolveUriToReadablePath(uri: Uri): String? {
        val ctx = context ?: return null

        if (uri.scheme == "file") {
            val path = uri.path ?: return null
            val file = File(path)
            return if (file.exists() && file.canRead()) file.absolutePath else null
        }

        if (uri.scheme != "content") return null

        // 1. SAF 文档
        if (DocumentsContract.isDocumentUri(ctx, uri)) {
            when (uri.authority) {
                "com.android.externalstorage.documents" -> {
                    val docId = DocumentsContract.getDocumentId(uri)
                    val split = docId.split(":")
                    if (split.isNotEmpty()) {
                        val type = split[0]
                        val relative = if (split.size > 1) split[1] else ""
                        val file = if (type.equals("primary", ignoreCase = true)) {
                            File(Environment.getExternalStorageDirectory(), relative)
                        } else {
                            File("/storage/$type/$relative")
                        }
                        if (file.exists() && file.canRead()) return file.absolutePath
                    }
                }
                "com.android.providers.media.documents" -> {
                    val docId = DocumentsContract.getDocumentId(uri)
                    val split = docId.split(":")
                    val id = if (split.size > 1) split[1] else docId
                    queryMediaDataPath(
                        ctx,
                        MediaStore.Audio.Media.EXTERNAL_CONTENT_URI,
                        "${MediaStore.Audio.Media._ID}=?",
                        arrayOf(id),
                    )?.let { return it }
                }
            }
        }

        // 2. 直接是 MediaStore 的 uri
        if (uri.authority?.contains("media") == true) {
            queryMediaDataPath(
                ctx,
                uri,
                null,
                null,
            )?.let { return it }
        }

        // 3. uri 里直接带 /storage/ 路径（部分第三方文件管理器这么给）
        val decoded = Uri.decode(uri.toString())
        val storageIndex = decoded.indexOf("/storage/")
        if (storageIndex != -1) {
            val candidate = File(decoded.substring(storageIndex))
            if (candidate.exists() && candidate.canRead()) return candidate.absolutePath
        }

        // 4. 兜底：把内容拷进 cacheDir，返回副本路径
        return copyUriToOpenedCache(ctx, uri)
    }

    private fun queryMediaDataPath(
        ctx: Context,
        contentUri: Uri,
        selection: String?,
        selectionArgs: Array<String>?,
    ): String? = runCatching {
        ctx.contentResolver.query(
            contentUri,
            arrayOf(MediaStore.Audio.Media.DATA),
            selection,
            selectionArgs,
            null,
        )?.use { cursor ->
            if (cursor.moveToFirst()) {
                val index = cursor.getColumnIndex(MediaStore.Audio.Media.DATA)
                if (index != -1) {
                    val dataPath = cursor.getString(index)
                    if (!dataPath.isNullOrBlank() && File(dataPath).exists()) dataPath else null
                } else {
                    null
                }
            } else {
                null
            }
        }
    }.getOrNull()

    private fun copyUriToOpenedCache(ctx: Context, uri: Uri): String? {
        val displayName = queryDisplayName(ctx, uri) ?: uri.lastPathSegment ?: "opened_${System.currentTimeMillis()}"
        val fileName = if (displayName.contains(".")) displayName else "$displayName.mp3"
        val cacheFolder = File(ctx.cacheDir, "external_opened")
        if (!cacheFolder.exists() && !cacheFolder.mkdirs()) return null
        val destFile = File(cacheFolder, fileName)
        return runCatching {
            ctx.contentResolver.openInputStream(uri)?.use { input ->
                FileOutputStream(destFile).use { output -> input.copyTo(output) }
            }
            if (destFile.exists() && destFile.length() > 0) destFile.absolutePath else null
        }.getOrNull()
    }

    private fun queryDisplayName(ctx: Context, uri: Uri): String? = runCatching {
        ctx.contentResolver.query(
            uri,
            arrayOf(OpenableColumns.DISPLAY_NAME),
            null,
            null,
            null,
        )?.use { cursor ->
            if (cursor.moveToFirst()) {
                val index = cursor.getColumnIndex(OpenableColumns.DISPLAY_NAME)
                if (index != -1) cursor.getString(index) else null
            } else {
                null
            }
        }
    }.getOrNull()
}
