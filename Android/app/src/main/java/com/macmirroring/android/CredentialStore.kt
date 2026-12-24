package com.macmirroring.android
import android.content.Context
import android.security.keystore.*
import android.util.Base64
import java.security.KeyStore
import javax.crypto.*
import javax.crypto.spec.GCMParameterSpec

class CredentialStore(context:Context) {
    private val prefs=context.getSharedPreferences("pairing",Context.MODE_PRIVATE)
    private val alias="MacMirroringPairing"
    private fun key():javax.crypto.SecretKey {
        val store=KeyStore.getInstance("AndroidKeyStore").apply{load(null)}
        (store.getKey(alias,null) as? javax.crypto.SecretKey)?.let{return it}
        return KeyGenerator.getInstance(KeyProperties.KEY_ALGORITHM_AES,"AndroidKeyStore").apply{
            init(KeyGenParameterSpec.Builder(alias,KeyProperties.PURPOSE_ENCRYPT or KeyProperties.PURPOSE_DECRYPT).setBlockModes(KeyProperties.BLOCK_MODE_GCM).setEncryptionPaddings(KeyProperties.ENCRYPTION_PADDING_NONE).build())
        }.generateKey()
    }
    data class Mac(val host: String, val name: String, val code: String, val local: String? = null, val lan: String? = null)

    private fun records() = org.json.JSONObject(prefs.getString("macs", "{}") ?: "{}")
    private fun decrypt(secret: String): String {
        val bytes = Base64.decode(secret, Base64.NO_WRAP)
        require(bytes.size > 28)
        val cipher = Cipher.getInstance("AES/GCM/NoPadding")
        cipher.init(Cipher.DECRYPT_MODE, key(), GCMParameterSpec(128, bytes.copyOfRange(0, 12)))
        return String(cipher.doFinal(bytes.copyOfRange(12, bytes.size)), Charsets.UTF_8)
    }

    fun list(): List<Mac> {
        val records = records()
        val legacyHost = prefs.getString("host", null)
        val legacySecret = prefs.getString("secret", null)
        if (legacyHost != null && legacySecret != null && !records.has(legacyHost)) {
            records.put(legacyHost, org.json.JSONObject().put("name", "Mac").put("secret", legacySecret))
            prefs.edit().putString("macs", records.toString()).remove("host").remove("secret").apply()
        }
        return records.keys().asSequence().mapNotNull { host ->
            runCatching {
                val item = records.getJSONObject(host)
                Mac(host, item.getString("name"), decrypt(item.getString("secret")),
                    item.optString("local").ifBlank { null }, item.optString("lan").ifBlank { null })
            }.getOrNull()
        }.toList()
    }

    fun save(host: String, code: String, name: String, local: String? = null, lan: String? = null) {
        list() // Bring forward a pairing created by an earlier build.
        val records = records()
        val item = records.optJSONObject(host) ?: org.json.JSONObject()
        if (!item.optBoolean("renamed")) item.put("name", name.ifBlank { "Mac" }.take(80))
        val cipher = Cipher.getInstance("AES/GCM/NoPadding")
        cipher.init(Cipher.ENCRYPT_MODE, key())
        item.put("secret", Base64.encodeToString(cipher.iv + cipher.doFinal(code.toByteArray()), Base64.NO_WRAP))
        if (local != null || lan != null) { item.put("local", local ?: ""); item.put("lan", lan ?: "") }
        records.put(host, item)
        prefs.edit().putString("macs", records.toString()).apply()
    }

    fun rename(host: String, name: String) {
        val records = records()
        records.optJSONObject(host)?.put("name", name.trim().take(80))?.put("renamed", true)
        prefs.edit().putString("macs", records.toString()).apply()
    }

    fun forget(host: String) {
        val records = records()
        records.remove(host)
        prefs.edit().putString("macs", records.toString()).apply()
    }
}
