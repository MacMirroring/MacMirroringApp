package com.macmirroring.android
import org.junit.Assert.*
import org.junit.Test
class WireTest {
 @Test fun originalFoldPanelsUseExactRetinaGeometry() {
  assertEquals(1104 to 920,Wire.viewport(2208,1840))
  assertEquals(920 to 1104,Wire.viewport(1840,2208))
  assertEquals(540 to 1046,Wire.viewport(1080,2092))
  assertEquals(1046 to 540,Wire.viewport(2092,1080))
 }
 @Test fun secretAndFramingAreStrict() {
  assertEquals(16,Wire.key("0123456789abcdef0123456789abcdef").size)
  for(value in listOf("bad","x".repeat(32))){assertTrue(runCatching{Wire.key(value)}.isFailure)}
  for(value in listOf(0,-1,16_777_217)){assertTrue(runCatching{Wire.length(value)}.isFailure)}
 }
 @Test fun avccPreservesNalBoundariesAndFindsIdr() {
  val (bytes,key)=Wire.avcc(byteArrayOf(0,0,0,2,0x65,0x10,0,0,0,1,0x41))
  assertTrue(key);assertArrayEquals(byteArrayOf(0,0,0,1,0x65,0x10,0,0,0,1,0x41),bytes)
  for(value in listOf(byteArrayOf(0),byteArrayOf(0,0,0,9,0x65))){assertTrue(runCatching{Wire.avcc(value)}.isFailure)}
 }
}
