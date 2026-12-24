package com.macmirroring.android

import java.io.*
import java.net.*
import java.security.SecureRandom
import java.util.concurrent.*
import org.bouncycastle.tls.*
import org.bouncycastle.tls.crypto.impl.bc.BcTlsCrypto

/** Identical TLS1.2 PSK identity/cipher and length framing to Shared/Wire.swift. */
class RemoteTransport(private val packet: (Int,ByteArray)->Unit, private val ended: (String)->Unit): Closeable {
    @Volatile private var socket: Socket? = null
    @Volatile private var tls: TlsClientProtocol? = null
    @Volatile private var closed = false
    /** Application bytes (including the 5-byte frame header) for Connection Details. */
    @Volatile var bytesIn = 0L; private set
    @Volatile var bytesOut = 0L; private set
    private val writes = ThreadPoolExecutor(1,1,0,TimeUnit.SECONDS,ArrayBlockingQueue<Runnable>(128))
    fun connect(host: String, code: String, ready: ()->Unit) {
        Thread({
            try {
                val key = Wire.key(code)
                val s = Socket(); socket = s
                if (closed) { s.close(); return@Thread }
                s.tcpNoDelay = true; s.soTimeout = 15000
                s.connect(InetSocketAddress(host,49734),10000)
                if(closed) { s.close(); return@Thread }
                val protocol = TlsClientProtocol(s.getInputStream(),s.getOutputStream()); tls = protocol
                val client = object: PSKTlsClient(BcTlsCrypto(SecureRandom()),BasicTlsPSKIdentity("BareRemote-v1",key)) {
                    override fun getSupportedVersions() = arrayOf(ProtocolVersion.TLSv12)
                    override fun getSupportedCipherSuites() = intArrayOf(CipherSuite.TLS_PSK_WITH_AES_128_GCM_SHA256)
                }
                protocol.connect(client); key.fill(0); s.soTimeout = 15000
                if(closed) return@Thread
                ready()
                val input = DataInputStream(protocol.inputStream)
                while(!closed) { val size = Wire.length(input.readInt()); val type = input.readUnsignedByte(); val bytes = ByteArray(size-1); input.readFully(bytes); bytesIn += size + 4; packet(type,bytes) }
            } catch(e:Exception) { if(!closed) ended("Connection ended: ${e.javaClass.simpleName}. Check Tailscale and the pairing code.") }
            finally { close() }
        },"MacMirroring-TLS").start()
    }
    private class Outgoing(val type: Int, var bytes: ByteArray, val motion: Boolean)
    private val enqueueLock = Any()
    private var pendingTail: Outgoing? = null

    fun send(type: Int, bytes: ByteArray = byteArrayOf(), coalesceMotion: Boolean = false) {
        if (closed) return
        try {
            synchronized(enqueueLock) {
                val tail = pendingTail
                if (coalesceMotion && tail?.motion == true) {
                    tail.bytes = bytes
                    return
                }
                val packet = Outgoing(type, bytes, coalesceMotion)
                pendingTail = packet
                writes.execute {
                    val payload = synchronized(enqueueLock) {
                        if (pendingTail === packet) pendingTail = null
                        packet.bytes
                    }
                    try {
                        val output = tls?.outputStream ?: return@execute
                        val frame = java.nio.ByteBuffer.allocate(payload.size + 5)
                            .putInt(payload.size + 1).put(packet.type.toByte()).put(payload).array()
                        output.write(frame)
                        bytesOut += frame.size
                        output.flush()
                    } catch (_: Exception) {
                        if (!closed) { ended("Connection interrupted"); close() }
                    }
                }
            }
        } catch (_: RejectedExecutionException) {
            if (!closed) { ended("Input queue full; reconnect"); close() }
        }
    }
    override fun close() { closed = true; runCatching { socket?.close() }; writes.shutdownNow() }
}
internal object HelperManagement {
    data class Reply(
        val state: String,
        val instance: java.util.UUID,
        val sessionActive: Boolean,
        val restarting: Boolean
    )

    // Runs on the management worker, independently of the desktop connection.
    fun request(host: String, code: String, restart: Boolean): Reply? {
        val finished = CountDownLatch(1)
        val reply = java.util.concurrent.atomic.AtomicReference<Reply>()
        RemoteTransport({ type, bytes ->
            if (type == 106 && bytes.size <= 512) {
                runCatching {
                    val json = org.json.JSONObject(bytes.toString(Charsets.UTF_8))
                    Reply(json.getString("state"), java.util.UUID.fromString(json.getString("instance")),
                        json.optBoolean("sessionActive"), json.optBoolean("restarting"))
                }.getOrNull()?.let {
                    reply.set(it)
                    finished.countDown()
                }
            }
        }, { finished.countDown() }).use { link ->
            link.connect(host, code) {
                link.send(if (restart) 105 else 107,
                    (if (restart) "restart-v1" else "status-v1").toByteArray())
            }
            return if (finished.await(6, TimeUnit.SECONDS)) reply.get() else null
        }
    }
}

object Wire {
    fun key(code:String):ByteArray { val clean = code.filterNot { it.isWhitespace() }; require(clean.matches(Regex("[0-9a-fA-F]{32}"))) { "Pairing code must contain32 hex digits" }; return ByteArray(16) { clean.substring(it*2,it*2+2).toInt(16).toByte() } }
    fun length(value:Int):Int { require(value in 1..16_777_216); return value }
    fun avcc(data:ByteArray):Pair<ByteArray,Boolean> {
        val input = DataInputStream(ByteArrayInputStream(data)); val out = ByteArrayOutputStream(); var key=false
        while(input.available()>0) { require(input.available()>=4); val n=input.readInt(); require(n in 1..input.available()); val nal=ByteArray(n);input.readFully(nal);key=key || (nal[0].toInt() and 31)==5;out.write(byteArrayOf(0,0,0,1));out.write(nal) }
        return out.toByteArray() to key
    }
    fun viewport(w:Int,h:Int):Pair<Int,Int> {
        require(w>0&&h>0)
        // Physical pixels /2 => Retina logical geometry. Preserve active Fold screen aspect.
        val factor=minOf(0.5,1376.0/maxOf(w,h));return ((w*factor).toInt()/2*2).coerceAtLeast(320) to ((h*factor).toInt()/2*2).coerceAtLeast(320)
    }
}
