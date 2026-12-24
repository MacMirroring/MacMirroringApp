package com.macmirroring.android

import android.content.ContentResolver
import android.net.Uri
import android.provider.OpenableColumns
import org.json.JSONObject
import java.security.MessageDigest
import java.util.UUID
import java.util.concurrent.ArrayBlockingQueue
import java.util.concurrent.TimeUnit

internal class DropUpload(
    private val resolver: ContentResolver,
    private val uri: Uri,
    private val link: RemoteTransport,
    private val cache: java.io.File,
    private val paste: Boolean = false
) {
    private val id = UUID.randomUUID().toString()
    private val replies = ArrayBlockingQueue<JSONObject>(1)
    @Volatile private var cancelled = false
    private val sendLock = Any()

    fun reply(data: ByteArray) {
        if (data.size > 4096) return
        val message = runCatching { JSONObject(String(data, Charsets.UTF_8)) }.getOrNull() ?: return
        if (message.optString("id").equals(id, ignoreCase = true)) replies.offer(message)
    }

    fun cancel(notifyHost: Boolean = true) {
        synchronized(sendLock) {
            if (cancelled) return
            cancelled = true
            if (notifyHost) link.send(25)
            replies.clear()
            replies.offer(JSONObject().put("state","cancelled"))
        }
    }

    private fun exchange(type: Int, payload: ByteArray, expected: String): JSONObject {
        synchronized(sendLock) {
            check(!cancelled) { "Transfer cancelled" }
            link.send(type,payload)
        }
        val response = checkNotNull(replies.poll(20,TimeUnit.SECONDS)) { "Mac did not respond to the transfer" }
        check(!cancelled) { "Transfer cancelled" }
        val state = response.optString("state")
        check(state == expected || (expected == "complete" && (state == "pasteSent" || state == "savedWithoutPaste"))) { response.optString("message").ifBlank { "Mac declined the transfer" } }
        return response
    }

    fun start(done: (String) -> Unit) {
        Thread({
            var staged: java.io.File? = null
            try {
                val (name, reportedSize) = resolver.query(uri,arrayOf(OpenableColumns.DISPLAY_NAME,OpenableColumns.SIZE),null,null,null)?.use {
                    check(it.moveToFirst()) { "File is unavailable" }
                    it.getString(0) to if (it.isNull(1)) -1L else it.getLong(1)
                } ?: error("File is unavailable")
                require(name.isNotEmpty() && name !in listOf(".","..") && name.toByteArray().size <= 240 &&
                    name.none { it == '/' || it == '\\' || it.isISOControl() }) { "Invalid file name" }
                val limit = 2_147_483_648L
                require(reportedSize <= limit) { "Choose a file of 2 GB or smaller" }
                val size = if (reportedSize >= 0) reportedSize else {
                    val temporary = java.io.File.createTempFile("dropbox-", ".partial", cache)
                    staged = temporary
                    checkNotNull(resolver.openInputStream(uri)).use { input ->
                        temporary.outputStream().use { output ->
                            val buffer = ByteArray(262_144)
                            var total = 0L
                            while (true) {
                                check(!cancelled) { "Transfer cancelled" }
                                val count = input.read(buffer)
                                if (count < 0) break
                                total += count
                                require(total <= limit) { "Choose a file of 2 GB or smaller" }
                                output.write(buffer, 0, count)
                            }
                            total
                        }
                    }
                }
                val digest = MessageDigest.getInstance("SHA-256")
                checkNotNull(staged?.inputStream() ?: resolver.openInputStream(uri)) { "Could not open the selected file" }.use { input ->
                    exchange(21,JSONObject().put("id",id).put("name",name).put("size",size).toString().toByteArray(),"ready")
                    val buffer = ByteArray(262_144)
                    var sent = 0L
                    while (sent < size) {
                        val count = input.read(buffer,0,minOf(buffer.size.toLong(),size-sent).toInt())
                        check(count > 0) { "File changed during transfer" }
                        digest.update(buffer,0,count)
                        exchange(22,buffer.copyOf(count),"chunk")
                        sent += count
                    }
                    check(input.read() == -1) { "File changed during transfer" }
                }
                val hash = digest.digest().joinToString("") { "%02x".format(it) }
                val finish = JSONObject().put("id",id).put("sha256",hash)
                if (paste) finish.put("pasteOnMac",true)
                val confirmed = exchange(23,finish.toString().toByteArray(),"complete")
                done(when (confirmed.optString("state")) {
                    "pasteSent" -> "Sent Paste to the focused Mac app."
                    "savedWithoutPaste" -> "Saved ${confirmed.optString("message",name)} to Downloads → Mac Mirroring. Paste was unavailable."
                    else -> "Sent ${confirmed.optString("message",name)} to Mac Downloads"
                })
            } catch (failure: Exception) {
                val reason = if (cancelled) "Transfer cancelled" else failure.message ?: "File transfer failed"
                cancel()
                done(reason)
            } finally {
                staged?.delete()
            }
        },"MacMirroring-DropBox").start()
    }
}
