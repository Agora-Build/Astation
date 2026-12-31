package build.agora.astation_mobile

import android.app.Activity
import android.content.ActivityNotFoundException
import android.content.ClipboardManager
import android.content.Intent
import android.graphics.Bitmap
import android.graphics.BitmapFactory
import android.graphics.ImageDecoder
import android.graphics.Matrix
import android.net.Uri
import android.os.Build
import android.provider.DocumentsContract
import android.provider.OpenableColumns
import android.webkit.MimeTypeMap
import androidx.activity.result.PickVisualMediaRequest
import androidx.activity.result.contract.ActivityResultContracts
import androidx.core.content.FileProvider
import androidx.exifinterface.media.ExifInterface
import java.io.ByteArrayOutputStream
import java.io.File
import java.text.SimpleDateFormat
import java.util.Date
import java.util.Locale
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.withContext
import uniffi.atem_client_ffi.chatFileLimits
import uniffi.atem_client_ffi.chatFileName

/** Lets the owner pick files for a message in the system's own windows, which give only what was picked there and need no
 * permission, and copies them into this app's cache. */
internal class MobileChatFilePicker(private val activity: Activity, private val results: MobileActivityResult,
    private val askCamera: suspend () -> Boolean) {
    private val limits by lazy { chatFileLimits() }
    val pieceBytes get() = limits.pieceBytes.toInt()
    val pictures = MobileChatPictures(File(activity.cacheDir, "chat-pictures"), File(activity.cacheDir, ORIGINALS), MobilePictureFiles::small)
    private val copies by lazy {
        MobileChatFileCopies(File(activity.cacheDir, FOLDER), limits.fileBytes.toLong(), ::chatFileName,
            ::typeOf, MobilePictureFiles::jpeg)
    }

    private fun typeOf(extension: String): String? = MimeTypeMap.getSingleton().getMimeTypeFromExtension(extension)

    private fun shared(file: File): Uri = FileProvider.getUriForFile(activity, activity.packageName + ".chatfiles", file)

    /** Shows a file of the chat in another app, which may read only this one. The answer is where a picture is that Astation
     * shows itself. */
    fun open(id: String): String? = pictures.open(id) { file ->
        try {
            activity.startActivity(Intent(Intent.ACTION_VIEW).addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
                .setDataAndType(shared(file), typeOf(file.extension.lowercase()) ?: "application/octet-stream"))
        } catch (_: ActivityNotFoundException) { throw MobileChatFileRefusal("No app on this phone can open this file.") }
    }

    /** What an earlier run left. Not for the main thread. */
    fun removeLeftovers() {
        copies.removeLeftovers()
        pictures.removeOld()
    }

    /** The files, and why others can't be sent. Empty when nothing was picked. */
    suspend fun pick(source: String): List<Result<MobileChatFile>> = when (source) {
        "photos" -> {
            val photos = ActivityResultContracts.PickMultipleVisualMedia(limits.files.toInt())
            read(photos.parseResult(Activity.RESULT_OK, results.open(photos.createIntent(activity,
                PickVisualMediaRequest(ActivityResultContracts.PickVisualMedia.ImageAndVideo)))))
        }
        "camera" -> takePhoto()
        "files" -> {
            val files = ActivityResultContracts.OpenMultipleDocuments()
            read(files.parseResult(Activity.RESULT_OK, results.open(files.createIntent(activity, arrayOf("*/*")))))
        }
        "paste" -> read(activity.getSystemService(ClipboardManager::class.java).primaryClip?.let { clip ->
            (0 until clip.itemCount).mapNotNull { clip.getItemAt(it).uri }.filter { it.scheme == "content" }
        }.orEmpty())
        else -> throw IllegalArgumentException("Unknown source")
    }

    /** Something this app made itself, such as a drawing. */
    suspend fun add(name: String, bytes: ByteArray): Result<MobileChatFile> = withContext(Dispatchers.IO) {
        runCatching { copies.copy(name, bytes.size.toLong(), null, bytes::inputStream).let(pictures::keep) }
    }

    /** Looks only at the kinds of what was copied: reading it is for the owner's Paste, and Android tells of it. */
    fun canPaste(): Boolean {
        val copied = activity.getSystemService(ClipboardManager::class.java).primaryClipDescription ?: return false
        return isFile((0 until copied.mimeTypeCount).map(copied::getMimeType))
    }

    private suspend fun takePhoto(): List<Result<MobileChatFile>> {
        if (!askCamera()) throw MobileChatFileRefusal("Allow camera access in Android settings to take a photo.")
        val photo = copies.newFile()
        try {
            results.open(ActivityResultContracts.TakePicture().createIntent(activity, shared(photo)))
        } catch (_: ActivityNotFoundException) { throw MobileChatFileRefusal("This phone has no camera app.") }
        val name = "Photo ${SimpleDateFormat("yyyy-MM-dd HH.mm.ss", Locale.US).format(Date())}.jpg"
        return withContext(Dispatchers.IO) {
            // The camera's answer has no file, so an empty one means that no photo was taken.
            if (photo.length() == 0L) { photo.delete(); return@withContext emptyList() }
            listOf(runCatching { copies.read(photo, name, "image/jpeg").let(pictures::keep) })
        }
    }

    private suspend fun read(picked: List<Uri>): List<Result<MobileChatFile>> = withContext(Dispatchers.IO) {
        val most = limits.files.toInt()
        picked.take(most).map { uri -> runCatching { copy(uri).let(pictures::keep) } } +
            if (picked.size > most) listOf(Result.failure(MobileChatFileRefusal("A message can have up to $most files."))) else emptyList()
    }

    private fun copy(uri: Uri): MobileChatFile {
        val content = activity.contentResolver
        val type = runCatching { content.getType(uri) }.getOrNull()
        var name: String? = null
        var size: Long? = null
        runCatching {
            content.query(uri, arrayOf(OpenableColumns.DISPLAY_NAME, OpenableColumns.SIZE), null, null, null)?.use { row ->
                if (row.moveToFirst()) {
                    name = row.getColumnIndex(OpenableColumns.DISPLAY_NAME).takeIf { it >= 0 }?.let(row::getString)
                    size = row.getColumnIndex(OpenableColumns.SIZE).takeIf { it >= 0 && !row.isNull(it) }?.let(row::getLong)
                }
            }
        }
        val shown = name?.takeIf { it.isNotBlank() } ?: uri.lastPathSegment?.substringAfterLast('/').orEmpty()
        if (type == DocumentsContract.Document.MIME_TYPE_DIR) throw MobileChatFileRefusal.folder(chatFileName(shown))
        val extension = if ('.' in shown) null else MimeTypeMap.getSingleton().getExtensionFromMimeType(type)
        return copies.copy(if (extension == null) shown else "$shown.$extension", size, type) { content.openInputStream(uri) }
    }

    companion object {
        /** Both as in `res/xml/chat_file_paths.xml`: the camera writes into the first, and other apps show what is in the second. */
        const val FOLDER = "chat-files"
        const val ORIGINALS = "chat-originals"

        /** Copied words are pasted as words. */
        fun isFile(types: List<String>) = types.any { it == "text/uri-list" || !it.startsWith("text/") }
    }
}

/** What the system reads and writes of pictures. Not for the main thread. */
internal object MobilePictureFiles {
    private const val LONGEST = 760
    private val apples = setOf("heic", "heix", "heim", "heis", "hevc", "hevx", "mif1", "msf1")

    /** Whether [start] is that of an HEIC. */
    fun isApples(start: ByteArray) = start.size >= 12 && String(start, 4, 4, Charsets.ISO_8859_1) == "ftyp" &&
        String(start, 8, 4, Charsets.ISO_8859_1) in apples

    /** False when [from] isn't an HEIC, or this phone can't read it: then it goes as it is. */
    fun jpeg(from: File, to: File): Boolean {
        if (Build.VERSION.SDK_INT < 28 || !isApples(start(from))) return false
        return try {
            val picture = ImageDecoder.decodeBitmap(ImageDecoder.createSource(from)) { decoder, _, _ ->
                decoder.allocator = ImageDecoder.ALLOCATOR_SOFTWARE
            }
            to.outputStream().use { picture.compress(Bitmap.CompressFormat.JPEG, 90, it) }
        } catch (_: Exception) { false } catch (_: OutOfMemoryError) { false }
    }

    private fun start(file: File): ByteArray = file.inputStream().use { input ->
        val start = ByteArray(12)
        start.copyOf(input.read(start).coerceAtLeast(0))
    }

    fun small(file: File): ByteArray? = try {
        (if (Build.VERSION.SDK_INT >= 28) decoded(file) else sampled(file))?.let { picture ->
            ByteArrayOutputStream().also {
                picture.compress(if (picture.hasAlpha()) Bitmap.CompressFormat.PNG else Bitmap.CompressFormat.JPEG, 85, it)
            }.toByteArray()
        }
    } catch (_: Exception) { null } catch (_: OutOfMemoryError) { null }

    @androidx.annotation.RequiresApi(28)
    private fun decoded(file: File): Bitmap = ImageDecoder.decodeBitmap(ImageDecoder.createSource(file)) { decoder, info, _ ->
        decoder.allocator = ImageDecoder.ALLOCATOR_SOFTWARE
        val (width, height) = fitted(info.size.width, info.size.height)
        decoder.setTargetSize(width, height)
    }

    private fun sampled(file: File): Bitmap? {
        val size = BitmapFactory.Options().apply { inJustDecodeBounds = true }
        BitmapFactory.decodeFile(file.path, size)
        if (size.outWidth <= 0 || size.outHeight <= 0) return null
        val (width, height) = fitted(size.outWidth, size.outHeight)
        val picture = BitmapFactory.decodeFile(file.path, BitmapFactory.Options().apply {
            inSampleSize = (size.outWidth / width).coerceAtLeast(1)
        }) ?: return null
        val turned = Matrix().apply { postRotate(ExifInterface(file).rotationDegrees.toFloat()) }
        return Bitmap.createScaledBitmap(picture, width, height, true).let { Bitmap.createBitmap(it, 0, 0, width, height, turned, true) }
    }

    /** At most [LONGEST] pixels long, and never bigger than it was. */
    fun fitted(width: Int, height: Int): Pair<Int, Int> {
        val scale = minOf(1.0, LONGEST.toDouble() / maxOf(width, height))
        return (width * scale).toInt().coerceAtLeast(1) to (height * scale).toInt().coerceAtLeast(1)
    }
}
