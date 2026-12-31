package dev.nativevideo.flutter_native_video_player

import java.nio.ByteBuffer
import org.junit.Assert.*
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder

class LocalSeekIndexTest {
    @get:Rule val temp = TemporaryFolder()

    private fun read(bytes: ByteArray, mkv: Boolean = false, duration: Long = -1): LocalSeekIndex.Table? {
        val file = temp.newFile()
        file.writeBytes(bytes)
        val table = LocalSeekIndex.read(file, mkv, duration)
        assertArrayEquals(bytes, file.readBytes())
        return table
    }

    private fun words(vararg values: Int) = ByteBuffer.allocate(values.size * 4).apply {
        values.forEach { putInt(it) }
    }.array()
    private fun box(name: String, data: ByteArray) = words(8 + data.size) + name.toByteArray() + data
    private val video = box("trak",
        box("tkhd", words(0, 0, 0, 7)) +
        box("mdia", box("mdhd", words(0, 0, 0, 1000)) + box("hdlr", words(0, 0, 0x76696465))))
    private val moov = box("moov", video)

    private fun trex(id: Int = 7, duration: Int = 500, size: Int = 2, flags: Int = 0x01010000) =
        box("trex", words(0, id, 1, duration, size, flags))
    private fun movie(defaults: ByteArray) = box("moov", video + box("mvex", defaults))

    // No duration in either tfhd or trun. The audio track has a different clock.
    private fun inherited(time: Int, flags: Int = 0xe01,
                          entries: ByteArray = words(2, 0x02000000, 0, 2, 0x01010000, 0),
                          header: ByteArray = words(0x20000, 7)): ByteArray {
        fun moof(offset: Int) = box("moof", box("traf", box("tfhd", header) +
            box("tfdt", words(0, time)) + box("trun", words(flags, 2, offset) + entries)))
        return moof(moof(0).size + 8) + box("mdat", words(7))
    }

    @Test fun fragmentedMp4UsesTheVideoTrackDefaultsWhenRunsOmitTiming() {
        val init = movie(trex(id = 3, duration = 1024) + trex(size = 0))
        val first = inherited(0)
        val table = requireNotNull(read(init + first + inherited(1000)))
        assertArrayEquals(longArrayOf(init.size.toLong(), (init + first).size.toLong()), table.positions)
        assertArrayEquals(longArrayOf(0, 1_000_000), table.timesUs)
        assertEquals(2_000_000L, table.durationUs)
    }

    @Test fun fragmentAndSampleFieldsOverrideTrackDefaultsIndividually() {
        val init = movie(trex(duration = 400))
        val first = inherited(0, 5, words(0x02000000))
        val middle = inherited(800, 1, words(), words(0x20008, 7, 100))
        val last = inherited(1000, 0x101, words(500, 300),
            words(0x20028, 7, 250, 0x02000000))
        val table = requireNotNull(read(init + first + middle + last))
        assertArrayEquals(longArrayOf(0, 1_000_000), table.timesUs)
        assertEquals(1_800_000L, table.durationUs)
        // An explicit zero is not a missing field and must not fall through.
        assertNull(read(init + first + inherited(800, header = words(0x20008, 7, 0))))
        assertNull(read(init + first + inherited(800, 0x105, words(0x02000000, 500, 0))))
    }

    @Test fun missingAmbiguousOrInvalidTrackDefaultsDoNotEnableSeeking() {
        val runs = inherited(0) + inherited(1000)
        assertNull(read(moov + runs))
        assertNull(read(movie(trex(id = 3)) + runs))
        assertNull(read(movie(trex() + trex()) + runs))
        assertNull(read(box("moov", video + box("mvex", trex()) + box("mvex", trex())) + runs))
        assertNull(read(movie(trex(duration = 0)) + runs))
        assertNull(read(movie(trex(duration = 1001)) + runs))
        assertNull(read(movie(box("trex", words(0, 7, 1, 500))) + runs))
        assertNull(read(movie(box("trex", words(0x01000000, 7, 1, 500, 2, 0))) + runs))
        assertNull(read(movie(trex(size = 3, flags = 0x02000000)) +
            inherited(0, 1, words()) + inherited(1000, 1, words())))
    }

    @Test fun explicitSyncBitChangesIdentifyKeysWithoutGuessingFromEmptyOrConflictingFlags() {
        fun clip(first: Int, second: Int): ByteArray {
            val samples = words(2, first, 0, 2, second, 0)
            return movie(trex()) + inherited(0, entries = samples) + inherited(1000, entries = samples)
        }
        assertArrayEquals(longArrayOf(0, 1_000_000),
            requireNotNull(read(clip(0, 0x10000))).timesUs)
        assertNull(read(clip(0, 0)))
        assertNull(read(clip(0x01000000, 0x10000)))
        assertNull(read(clip(0x02010000, 0x10000)))
        assertNull(read(clip(0x10000, 0)))
    }

    @Test fun inheritedTimingUsesTheSameBoundedCompositionOffsetsAsMedia3() {
        // Some muxers write signed offsets with a version 0 trun.
        val init = movie(trex())
        for (version in listOf(0, 0x01000000)) {
            fun run(time: Int, shift: Int) = inherited(time, version or 0xe01,
                words(2, 0x02000000, 100, 2, 0x01010000, shift))
            val table = requireNotNull(read(init + run(0, -100) + run(1000, -100)))
            assertArrayEquals(longArrayOf(0, 1_100_000), table.timesUs)
            assertEquals(1_900_000L, table.durationUs)
            assertNull(read(init + run(0, -1001) + run(1000, -100)))
        }
    }

    private fun fragment(time: Int, key: Boolean = true, declaredSize: Int = 2,
                         offsetAdjustment: Int = 0): ByteArray {
        val tfhd = box("tfhd", words(0x20038, 7, 500, declaredSize, 0x01010000))
        val tfdt = box("tfdt", words(0x01000000, 0, time))
        fun moof(offset: Int): ByteArray {
            // Non-key fragments inherit the non-sync default sample flags.
            val trun = if (key) words(5, 2, offset, 0x02000000) else words(1, 2, offset)
            return box("moof", box("traf", tfhd + tfdt + box("trun", trun)))
        }
        return moof(moof(0).size + 8 + offsetAdjustment) + box("mdat", words(7))
    }

    @Test fun fragmentedMp4IndexesOnlyIndependentVideoFragments() {
        val start = fragment(0)
        val middle = fragment(1000, key = false)
        val last = fragment(2000)
        val table = requireNotNull(read(moov + start + middle + last))
        assertArrayEquals(longArrayOf(moov.size.toLong(), (moov + start + middle).size.toLong()), table.positions)
        assertArrayEquals(longArrayOf(0, 2_000_000), table.timesUs)
        assertEquals(3_000_000L, table.durationUs)
    }

    @Test fun reportsIndexDecisionsWithoutPathsOrExceptionMessages() {
        val file = temp.newFile("private-name.mp4")
        var summary = ""
        fun inspect(bytes: ByteArray): LocalSeekIndex.Table? {
            file.writeBytes(bytes)
            summary = ""
            val result = LocalSeekIndex.read(file, false, -1) { summary = it }
            assertTrue(summary.length in 1..400)
            assertFalse(summary.contains("private-name"))
            assertFalse(summary.contains(file.parent))
            assertArrayEquals(bytes, file.readBytes())
            return result
        }
        assertNotNull(inspect(moov + fragment(0) + fragment(1000)))
        assertTrue(summary.contains("index=rebuilt"))
        assertTrue(summary.contains("points=2"))
        assertNull(inspect(moov + fragment(0)))
        assertTrue(summary.contains("singlePointNoInternalSync"))
        assertNull(inspect(moov + fragment(0, offsetAdjustment = -1)))
        assertTrue(summary.contains("invalidDataOffset"))
        assertNull(inspect(moov + fragment(0) + fragment(0)))
        assertTrue(summary.contains("overlappingOrInvalidDecodeTime"))
        assertNull(inspect(box("free", "private-name".toByteArray())))
    }

    @Test fun singleFragmentRequiresALaterIndependentVideoSampleAndAShortTimeline() {
        fun recording(second: Int): ByteArray {
            val header = box("tfhd", words(0x20038, 7, 500, 2, 0x01010000))
            val clock = box("tfdt", words(0, 0))
            fun moof(at: Int) = box("moof", box("traf", header + clock +
                box("trun", words(0x401, 2, at, 0x02000000, second))))
            return moov + moof(moof(0).size + 8) + box("mdat", words(7))
        }
        val clip = recording(0x02000000)
        val result = requireNotNull(read(clip))
        assertArrayEquals(longArrayOf(moov.size.toLong()), result.positions)
        assertEquals(1_000_000, result.durationUs)
        assertNull(read(clip, duration = 46_000_000))
        assertNull(read(recording(0x01010000)))
    }

    @Test fun mp4RejectsTruncationOutOfBoundsSamplesAndAmbiguousClocks() {
        val two = moov + fragment(0) + fragment(1000)
        assertNull(read(two.copyOf(two.size - 1)))
        assertNull(read(two + fragment(2000, declaredSize = Int.MAX_VALUE)))
        assertNull(read(two + fragment(2000, offsetAdjustment = -1)))
        assertNull(read(two + fragment(1000)))
        assertNull(read(two + fragment(180000)))
        assertNull(read(moov + fragment(0) + fragment(1000, key = false)))
        assertNull(read(two + words(0, 0)))
        assertNull(read(two + box("mdat", words(0))))
        assertNull(read(two + words(1, 0, -1, -1)))
        assertNull(read(moov + moov + fragment(0) + fragment(1000)))
        assertNull(read(two, duration = 500000))
    }

    private fun hex(str: String) = str.chunked(2).map { it.toInt(16).toByte() }.toByteArray()
    private fun tag(id: String, data: ByteArray) = hex(id) + (128 + data.size).toByte() + data
    private val mkvStart = tag("1a45dfa3", hex("00")) + hex("1853806701ffffffffffffff") +
        tag("1654ae6b", tag("ae", tag("d7", hex("01")) + tag("83", hex("01")) +
            tag("23e383", words(40_000_000))))

    private fun cluster(clock: Int, key: Boolean = true) = tag("1f43b675",
        tag("e7", words(clock)) + tag("a3", hex("8200008001")) +
            tag("a3", hex(if (key) "8100008001" else "8100000001")) +
            tag("a3", hex("8100280001")))

    @Test fun missingCuesUseVideoKeyframesAndTheLastPicture() {
        val head = mkvStart + cluster(0) + cluster(500, false)
        val file = head + cluster(1000)
        val table = requireNotNull(read(file, mkv = true))
        assertArrayEquals(longArrayOf(mkvStart.size.toLong(), head.size.toLong()), table.positions)
        assertArrayEquals(longArrayOf(0, 1_000_000), table.timesUs)
        assertEquals(1_080_000L, table.durationUs)
        assertEquals(1_120_000L, read(file, true, 1_120_000)?.durationUs)
    }

    @Test fun matroskaRejectsUnsafeOrNonVideoPoints() {
        assertNull(read(mkvStart + cluster(0) + cluster(500, false), true))
        assertNull(read(mkvStart + cluster(0) + cluster(1200) + cluster(220), true))
        assertNull(read(mkvStart + cluster(0) + cluster(1000) + hex("1f43b675ff"), true))
        assertNull(read(mkvStart + cluster(0) + cluster(1000) + hex("00"), true))
        assertNull(read(mkvStart + cluster(600) + cluster(1000), true))
    }
}
