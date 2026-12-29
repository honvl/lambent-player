package org.moonfin.nativevideo

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner

@RunWith(RobolectricTestRunner::class)
class LambentDeepenBlacksTest {
    private fun flat(bin: Int) = IntArray(LambentBlackFloor.BINS).also { it[bin] = 256 * 144 }

    /** The same pictures through Lambent Server's own filter (live-enhancer-mac's DeepenBlacks.swift). */
    @Test
    fun theFloorFollowsAsTheServersDoes() {
        val black = LambentBlackFloor()
        val expected = listOf(
            Triple(70, 0.0, 0.068847656f to 0.07107293f),
            Triple(70, 0.7, 0.068847656f to 0.07107293f),
            Triple(30, 1.4, 0.06542969f to 0.06543464f),
            Triple(100, 2.1, 0.06829224f to 0.07014512f),
            Triple(0, 2.8, 0.062359393f to 0.060512137f),
            // No dark parts: held.
            Triple(255, 3.5, 0.062359393f to 0.060512137f),
            // A long gap counts as a second.
            Triple(70, 9.0, 0.063170426f to 0.06179961f),
            Triple(147, 9.04, 0.06357479f to 0.062444933f),
        )
        for ((bin, time, want) in expected) {
            black.follow(flat(bin), time)
            assertEquals("floor at $time", want.first, black.floor, 1e-6f)
            assertEquals("lift at $time", want.second, black.lift, 1e-6f)
        }
    }

    @Test
    fun aTitleWithRealBlacksIsLeftAlone() {
        val black = LambentBlackFloor()
        // Black in just over a hundredth of the picture is enough.
        black.follow(IntArray(LambentBlackFloor.BINS).also { it[0] = 400; it[200] = 36864 - 400 }, 0.0)
        assertEquals(0f, black.lift, 0f)
        assertTrue(black.floor in 0f..0.001f)
    }

    @Test
    fun onlyTheDevicesOwnStepAsks() {
        val direct = "http://pc:47800/Videos/abc/stream?Static=true&cup=2160&chdr=1"
        assertTrue(LambentAutoHdrPolicy.deepensBlacks("$direct&cblk=1"))
        assertFalse(LambentAutoHdrPolicy.deepensBlacks(direct))
        // The PC has done its own stream's already.
        assertFalse(LambentAutoHdrPolicy.deepensBlacks("http://pc:47800/v1/enhanced/i_42/index.m3u8?tv=1&blacks=1&chdr=1"))
        assertFalse(LambentAutoHdrPolicy.deepensBlacks("http://pc:47800/Items/abc/Download?cblk=1"))
        assertTrue(LambentAutoHdrPolicy.asked(direct, false))
        assertTrue(LambentAutoHdrPolicy.asked("http://pc/other", true))
        assertFalse(LambentAutoHdrPolicy.asked("http://pc/other?chdr=1", false))
    }
}
