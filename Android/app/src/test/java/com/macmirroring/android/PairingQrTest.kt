package com.macmirroring.android

import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Test

class PairingQrTest {
    private val code = "0123456789abcdef0123456789abcdef"
    private val base = "macmirroring://pair?v=1&address=100.64.0.1&code=$code"

    @Test fun tailscaleOnlyCodeStillParses() {
        assertEquals(PairingQr.Result("100.64.0.1", code), PairingQr.parse(base))
    }

    @Test fun localRoutesParse() {
        val parsed = PairingQr.parse("$base&local=My-Mac.local&lan=192.168.1.20")
        assertEquals("my-mac.local", parsed?.local)
        assertEquals("192.168.1.20", parsed?.lan)
    }

    @Test fun badRoutesAreRejected() {
        for (extra in listOf("local=evil.example", "local=-a.local", "lan=8.8.8.8", "lan=100.64.0.1", "lan=10.0.0.999")) {
            assertNull(extra, PairingQr.parse("$base&$extra"))
        }
        assertNull(PairingQr.parse("$base&extra=1"))
        assertNull(PairingQr.parse("$base&lan=10.0.0.5&lan=10.0.0.6&local=a.local"))
        assertNull(PairingQr.parse("$base&v=1"))
    }
}
