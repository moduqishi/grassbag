package dev.grassbag.grassbag

import android.content.ComponentCallbacks2
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

@Suppress("DEPRECATION")
class MainActivityMemoryTrimTest {

    @Test
    fun `background transitions UI_HIDDEN and BACKGROUND are not classified as severe`() {
        // Android numeric constants:
        // RUNNING_MODERATE=5, RUNNING_LOW=10, RUNNING_CRITICAL=15,
        // UI_HIDDEN=20, BACKGROUND=40, MODERATE=60, COMPLETE=80.
        assertTrue(MemoryTrimPolicy.shouldNotifyMemoryPressure(ComponentCallbacks2.TRIM_MEMORY_UI_HIDDEN))
        assertFalse(
            "TRIM_MEMORY_UI_HIDDEN (20) must NOT be treated as severe memory pressure",
            MemoryTrimPolicy.isSevereMemoryPressure(ComponentCallbacks2.TRIM_MEMORY_UI_HIDDEN)
        )

        assertTrue(MemoryTrimPolicy.shouldNotifyMemoryPressure(ComponentCallbacks2.TRIM_MEMORY_BACKGROUND))
        assertFalse(
            "TRIM_MEMORY_BACKGROUND (40) must NOT be treated as severe memory pressure",
            MemoryTrimPolicy.isSevereMemoryPressure(ComponentCallbacks2.TRIM_MEMORY_BACKGROUND)
        )
    }

    @Test
    fun `all standard Android trim levels map to exact notify and severe semantics`() {
        data class Case(val level: Int, val expectedNotify: Boolean, val expectedSevere: Boolean)

        val cases = listOf(
            Case(ComponentCallbacks2.TRIM_MEMORY_RUNNING_MODERATE, expectedNotify = true, expectedSevere = false), // 5
            Case(ComponentCallbacks2.TRIM_MEMORY_RUNNING_LOW, expectedNotify = true, expectedSevere = true),       // 10
            Case(ComponentCallbacks2.TRIM_MEMORY_RUNNING_CRITICAL, expectedNotify = true, expectedSevere = true),  // 15
            Case(ComponentCallbacks2.TRIM_MEMORY_UI_HIDDEN, expectedNotify = true, expectedSevere = false),        // 20
            Case(ComponentCallbacks2.TRIM_MEMORY_BACKGROUND, expectedNotify = true, expectedSevere = false),       // 40
            Case(ComponentCallbacks2.TRIM_MEMORY_MODERATE, expectedNotify = true, expectedSevere = true),          // 60
            Case(ComponentCallbacks2.TRIM_MEMORY_COMPLETE, expectedNotify = true, expectedSevere = true),          // 80
        )

        for (c in cases) {
            assertTrue(
                "level=${c.level} shouldNotify expected=${c.expectedNotify}",
                MemoryTrimPolicy.shouldNotifyMemoryPressure(c.level) == c.expectedNotify
            )
            assertTrue(
                "level=${c.level} isSevere expected=${c.expectedSevere}",
                MemoryTrimPolicy.isSevereMemoryPressure(c.level) == c.expectedSevere
            )
        }
    }

    @Test
    fun `boundary and unknown trim levels stay safe`() {
        assertFalse(MemoryTrimPolicy.shouldNotifyMemoryPressure(-1))
        assertFalse(MemoryTrimPolicy.shouldNotifyMemoryPressure(0))
        assertFalse(MemoryTrimPolicy.shouldNotifyMemoryPressure(4))
        assertFalse(MemoryTrimPolicy.isSevereMemoryPressure(0))
        assertFalse(MemoryTrimPolicy.isSevereMemoryPressure(5))
        assertFalse(MemoryTrimPolicy.isSevereMemoryPressure(25))
        assertFalse(MemoryTrimPolicy.isSevereMemoryPressure(59))
        assertTrue(MemoryTrimPolicy.isSevereMemoryPressure(60))
        assertTrue(MemoryTrimPolicy.isSevereMemoryPressure(81))
    }
}
