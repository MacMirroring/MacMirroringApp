package com.macmirroring.android

import android.content.ContentResolver
import android.content.ContentValues
import android.net.Uri
import android.os.Environment
import android.provider.MediaStore
import org.json.JSONObject
import java.io.OutputStream
import java.security.MessageDigest
import java.util.UUID

internal class DropInbox(private val resolver: ContentResolver, private val saved: (String) -> Unit) {
    private data class Incoming(
        val id: String,
        val name: String,
        val size: Long,
        val uri: Uri,
        val output: OutputStream,
        val digest: MessageDigest = MessageDigest.getInstance("SHA-256"),
        var received: Long = 0
    )

    private var incoming: Incoming? = null
    private var closed = false

    @Synchronized
    fun close() {
        closed = true
        discard()
    }

    private fun discard() {
        val file = incoming ?: return
        incoming = null
        runCatching { file.output.close() }
        runCatching { resolver.delete(file.uri, null, null) }
    }

    /** "report.pdf" becomes "report (1).pdf" when it already exists, so the extension stays last. */
    private fun uniqueName(name: String): String {
        val folder = "${Environment.DIRECTORY_DOWNLOADS}/Mac Mirroring/"
        val taken = runCatching {
            val found = HashSet<String>()
            resolver.query(MediaStore.Downloads.EXTERNAL_CONTENT_URI, arrayOf(MediaStore.Downloads.DISPLAY_NAME),
                "${MediaStore.Downloads.RELATIVE_PATH}=?", arrayOf(folder), null)?.use {
                while (it.moveToNext()) found += it.getString(0)
            }
            found
        }.getOrDefault(HashSet())
        if (name !in taken) return name
        val dot = name.lastIndexOf('.')
        val stem = if (dot > 0) name.substring(0, dot) else name
        val ext = if (dot > 0) name.substring(dot) else ""
        var n = 1
        while ("$stem ($n)$ext" in taken) n++
        return "$stem ($n)$ext"
    }

    @Synchronized
    fun receive(type: Int, bytes: ByteArray): ByteArray? {
        if (closed) return null
        var id = incoming?.id
        fun reply(state: String, message: String = "") = id?.let {
            JSONObject().put("id", it).put("state", state).put("message", message)
                .toString().toByteArray()
        }
        return try {
            when (type) {
                21 -> {
                    require(bytes.size <= 4096)
                    val offer = JSONObject(String(bytes, Charsets.UTF_8))
                    id = UUID.fromString(offer.getString("id")).toString()
                    if (incoming != null) return reply("error", "Another file is being received.")
                    val size = offer.getLong("size")
                    val name = offer.getString("name")
                    require(size in 0..2_147_483_648L) { "Files must be 2 GB or smaller." }
                    require(name.isNotBlank() && name !in listOf(".", "..") &&
                        name.toByteArray().size <= 240 &&
                        name.none { it == '/' || it == '\\' || it.isISOControl() }) { "Invalid file name." }
                    val extension = name.substringAfterLast('.', "").lowercase()
                    val mime = android.webkit.MimeTypeMap.getSingleton().getMimeTypeFromExtension(extension)
                        ?: "application/octet-stream"
                    val values = ContentValues().apply {
                        put(MediaStore.Downloads.DISPLAY_NAME, uniqueName(name))
                        put(MediaStore.Downloads.MIME_TYPE, mime)
                        put(MediaStore.Downloads.RELATIVE_PATH, "${Environment.DIRECTORY_DOWNLOADS}/Mac Mirroring")
                        put(MediaStore.Downloads.IS_PENDING, 1)
                    }
                    val uri = checkNotNull(resolver.insert(MediaStore.Downloads.EXTERNAL_CONTENT_URI, values))
                    try {
                        incoming = Incoming(id, name, size, uri, checkNotNull(resolver.openOutputStream(uri)))
                    } catch (error: Exception) {
                        resolver.delete(uri, null, null)
                        throw error
                    }
                    reply("ready")
                }
                22 -> {
                    val file = checkNotNull(incoming)
                    require(bytes.size in 1..262_144 && file.received + bytes.size <= file.size)
                    file.output.write(bytes)
                    file.digest.update(bytes)
                    file.received += bytes.size
                    reply("chunk")
                }
                23 -> {
                    val file = checkNotNull(incoming)
                    require(bytes.size <= 4096)
                    val finish = JSONObject(String(bytes, Charsets.UTF_8))
                    val hash = file.digest.digest().joinToString("") { "%02x".format(it) }
                    require(file.id.equals(finish.getString("id"), true) &&
                        file.received == file.size && hash == finish.getString("sha256")) { "File integrity check failed." }
                    file.output.close()
                    val values = ContentValues().apply { put(MediaStore.Downloads.IS_PENDING, 0) }
                    check(resolver.update(file.uri, values, null, null) == 1) { "Could not save the download." }
                    incoming = null
                    val name = runCatching {
                        resolver.query(file.uri, arrayOf(MediaStore.Downloads.DISPLAY_NAME), null, null, null)?.use {
                            if (it.moveToFirst()) it.getString(0) else null
                        }
                    }.getOrNull() ?: file.name
                    saved(name)
                    reply("complete", name)
                }
                25 -> { discard(); null }
                else -> null
            }
        } catch (error: Exception) {
            discard()
            reply("error", error.message ?: "Could not receive the file.")
        }
    }
}
