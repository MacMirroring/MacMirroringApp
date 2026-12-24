package com.macmirroring.android

import java.net.URI
import java.net.URLDecoder

internal object PairingQr {
    /** [address] is the Mac's Tailscale address. [local] and [lan] are optional local-network routes. */
    data class Result(val address: String, val code: String, val local: String? = null, val lan: String? = null)

    private fun ipv4(text: String): List<Int>? {
        val octets = text.split('.')
        if (octets.size != 4 || !octets.all { it.matches(Regex("[0-9]{1,3}")) && it.toInt() in 0..255 }) return null
        return octets.map { it.toInt() }
    }

    fun isPrivateIpv4(text: String): Boolean {
        val o = ipv4(text) ?: return false
        return o[0] == 10 || (o[0] == 172 && o[1] in 16..31) || (o[0] == 192 && o[1] == 168)
    }

    fun isLocalName(text: String): Boolean =
        text.toByteArray().size <= 80 && text.length > ".local".length && text.endsWith(".local") &&
            !text.startsWith("-") && !text.startsWith(".") && text.all { it.code < 128 && (it.isLetterOrDigit() || it == '-' || it == '.') }

    fun parse(value: String): Result? {
        if (value.toByteArray().size > 1024) return null
        return runCatching {
            val uri = URI(value)
            require(uri.scheme == "macmirroring" && uri.rawAuthority == "pair")
            require(uri.rawPath.isNullOrEmpty() && uri.rawFragment == null)
            val parts = requireNotNull(uri.rawQuery).split('&')
            require(parts.size in 3..5)
            val entries = parts.associate {
                val pair = it.split('=', limit = 2)
                require(pair.size == 2)
                pair[0] to URLDecoder.decode(pair[1], "UTF-8")
            }
            require(entries.size == parts.size)
            require(entries.keys.containsAll(setOf("v", "address", "code")) && setOf("v", "address", "code", "local", "lan").containsAll(entries.keys) && entries["v"] == "1")
            val address = entries.getValue("address")
            require(ipv4(address) != null)
            val code = entries.getValue("code")
            require(code.matches(Regex("[0-9a-fA-F]{32}")))
            val local = entries["local"]?.lowercase()?.also { require(isLocalName(it)) }
            val lan = entries["lan"]?.also { require(isPrivateIpv4(it)) }
            Result(address, code.lowercase(), local, lan)
        }.getOrNull()
    }
}
