package dev.nativevideo.flutter_native_video_player

import org.junit.Assert.*
import org.junit.Test

class PlaybackPolicyTest {
    @Test fun progressiveRangesCheckOffsetsAndClipTheTailAtEof() {
        assertEquals(900000L, RangeDataSource.documentSize("bytes 0-131071/900000", 0, 131071, 131072))
        assertEquals(900000L, RangeDataSource.documentSize("bytes 899990-899999/900000", 899990, 920000, -1))
        assertNull(RangeDataSource.documentSize(null, 0, 9, 10))
        assertNull(RangeDataSource.documentSize("bytes 1-9/30", 0, 9, 10))
        assertNull(RangeDataSource.documentSize("bytes 0-10/30", 0, 9, 10))
        assertNull(RangeDataSource.documentSize("bytes 0-9/30", 0, 9, 9))
        assertNull(RangeDataSource.documentSize("bytes 0-9/*", 0, 9, 10))
        assertNull(RangeDataSource.documentSize("bytes 0-9/9999999999999999999999", 0, 9, 10))
    }

    @Test fun croppedUhdAvcExcludesAlignedPicturesAndHighFrameRates() {
        for (fps in listOf(-1f, 24f, 29.97f, 30f)) {
            assertTrue(PlaybackPolicy.croppedUhdAvc("video/avc", 3840, 1714, fps))
            assertTrue(PlaybackPolicy.croppedUhdAvc("video/avc", 1714, 3840, fps))
        }
        assertFalse(PlaybackPolicy.croppedUhdAvc("video/avc", 3840, 2160, 24f))
        assertFalse(PlaybackPolicy.croppedUhdAvc("video/avc", 3840, 1714, 60f))
        assertFalse(PlaybackPolicy.croppedUhdAvc("video/avc", 1920, 1080, 24f))
        assertFalse(PlaybackPolicy.croppedUhdAvc("video/avc", 3840, -1, -1f))
        assertFalse(PlaybackPolicy.croppedUhdAvc("video/hevc", 3840, 1714, 24f))
    }

    @Test fun transportSeeksKeepTheInitialResetAndBoundTheLeadIn() {
        assertEquals(0L, PlaybackPolicy.transportSearchUs(0))
        assertEquals(1L, PlaybackPolicy.transportSearchUs(720_000))
        assertEquals(1L, PlaybackPolicy.transportSearchUs(3_000_000))
        assertEquals(9_349_000L, PlaybackPolicy.transportSearchUs(12_349_000))
    }

    @Test fun shiftedFramesAreDistinctFromRightAndBottomPadding() {
        fun sps(bytes: String) = ("00000001" + bytes).chunked(2)
            .map { it.toInt(16).toByte() }.toByteArray()
        val avc = sps("6742c01fda02d022f35f0110")
        val hevc = sps("42010101600000030090000003000003005da005a2004519af96")
        assertTrue(OffsetCrop.affected("c2.goldfish.h264.decoder"))
        assertTrue(OffsetCrop.affected("c2.goldfish.hevc.decoder"))
        assertFalse(OffsetCrop.affected("OMX.qcom.video.decoder.avc"))
        assertFalse(OffsetCrop.affected("c2.qti.hevc.decoder"))
        assertTrue(OffsetCrop.present("video/avc", listOf(avc)))
        assertTrue(OffsetCrop.present("video/hevc", listOf(sps("40010c01ff") + hevc)))
        assertFalse(OffsetCrop.present("video/avc", listOf(sps("6742c01fda02d022f8897011"))))
        assertFalse(OffsetCrop.present("video/hevc", listOf(hevc.copyOf(12))))
        assertFalse(OffsetCrop.present("video/avc", listOf(avc.copyOf(9))))
        assertFalse(OffsetCrop.present("video/av01", listOf(avc)))
    }

    @Test fun optimisticHardwareSelectionOnlyAdmitsKnownVideoWithinFourK() {
        fun trial(width: Int, height: Int, fps: Float, mime: String? = "video/avc") =
            PlaybackPolicy.mayTryHardware(mime, width, height, fps)
        for (mime in listOf("video/avc", "video/hevc", "video/x-vnd.on2.vp9", "video/av01")) {
            assertTrue(trial(3840, 2160, 59.94f, mime))
            assertTrue(trial(2160, 3840, 60f, mime))
        }
        assertTrue(trial(4096, 2160, -1f))
        assertFalse(trial(7680, 4320, 30f))
        assertFalse(trial(3000, 3000, 30f))
        assertFalse(trial(1920, 0, 30f))
        assertFalse(trial(-1, -1, 30f))
        assertFalse(trial(1920, 1080, 30f, "audio/aac"))
        assertFalse(trial(1920, 1080, 30f, null))
        for (fps in listOf(Float.NaN, Float.POSITIVE_INFINITY, -2f, 0f, 120f)) {
            assertFalse(trial(3840, 2160, fps))
        }
    }

    @Test fun reopenOnlyTheAffectedEmulatorDecoderAndPictureOnSeek() {
        assertTrue(PlaybackPolicy.reopenOnSeek("c2.goldfish.hevc.decoder", 1720))
        assertTrue(PlaybackPolicy.reopenOnSeek("c2.goldfish.hevc.decoder", 1920))
        assertTrue(PlaybackPolicy.reopenOnSeek("c2.goldfish.hevc.decoder", 3840))
        assertFalse(PlaybackPolicy.reopenOnSeek("c2.qti.hevc.decoder", 1920))
        assertFalse(PlaybackPolicy.reopenOnSeek("c2.goldfish.hevc.decoder", -1))
        assertFalse(PlaybackPolicy.reopenOnSeek("c2.android.hevc.decoder", 1720))
        assertFalse(PlaybackPolicy.reopenOnSeek("c2.goldfish.h264.decoder", 1720))
        assertTrue(PlaybackPolicy.reopenOnSeek("c2.goldfish.h264.decoder", 720, 718))
        assertTrue(PlaybackPolicy.reopenOnSeek("c2.goldfish.h264.decoder", 706, 706, 1104, 1096))
        assertFalse(PlaybackPolicy.reopenOnSeek("c2.goldfish.h264.decoder", 706, 706, 1096, 1096))
        assertFalse(PlaybackPolicy.reopenOnSeek("c2.qti.avc.decoder", 706, 706, 1104, 1096))
        assertTrue(PlaybackPolicy.reopenOnSeek("c2.goldfish.hevc.decoder", 720, 710))
        assertFalse(PlaybackPolicy.reopenOnSeek("c2.goldfish.h264.decoder", 720, 704))
        assertFalse(PlaybackPolicy.reopenOnSeek("OMX.qcom.video.decoder.avc", 720, 718))
    }

    @Test fun knownInvalidHevcLevelsAreRejectedBeforeCodecAllocation() {
        assertTrue(PlaybackPolicy.invalidHevcLevel("hvc1.1.6.L0.B0"))
        assertTrue(PlaybackPolicy.invalidHevcLevel("hev1.2.4.H0"))
        assertFalse(PlaybackPolicy.invalidHevcLevel("hvc1.1.6.L120.B0"))
        assertFalse(PlaybackPolicy.invalidHevcLevel("av01.0.04M.08"))
        assertFalse(PlaybackPolicy.invalidHevcLevel(null))
    }

    @Test fun timedOutVideoProvidersAreSkippedAcrossPlayersButNeverAcrossEngines() {
        var now = 0L
        val cooldown = DecoderCooldown { now }
        cooldown.releaseTimedOut(null)
        assertFalse(cooldown.active)
        cooldown.releaseTimedOut("c2.goldfish.hevc.decoder")
        assertTrue(cooldown.avoids("c2.goldfish.h264.decoder"))
        assertTrue(cooldown.avoids("c2.goldfish.vp9.decoder"))
        assertFalse(cooldown.avoids("c2.goldfish2.hevc.decoder"))
        assertFalse(cooldown.avoids("c2.android.avc.decoder"))
        assertFalse(DecoderCooldown { now }.active)
        now = 10_000
        cooldown.releaseTimedOut("vendor")
        cooldown.releaseTimedOut("OMX.example.video.decoder.avc")
        assertTrue(cooldown.avoids("vendor"))
        assertFalse(cooldown.avoids("vendor2"))
        assertTrue(cooldown.avoids("OMX.example.video.decoder.hevc"))
        now = 29_999
        assertTrue(cooldown.avoids("c2.goldfish.hevc.decoder"))
        now = 30_000
        assertFalse(cooldown.avoids("c2.goldfish.hevc.decoder"))
        assertTrue(cooldown.active)
        now = 40_000
        assertFalse(cooldown.active)
    }

    @Test fun decoderReserveOnlyCoversSmallOrdinaryAvc() {
        fun permit(w: Int, h: Int, fps: Float = 30f, type: String? = "video/avc") =
            PlaybackPolicy.reserveSmallAvc(type, w, h, fps)
        assertTrue(permit(270, 480))
        assertTrue(permit(640, 360))
        assertTrue(permit(720, 720))
        assertFalse(permit(720, 721))
        assertFalse(permit(1280, 720))
        assertFalse(permit(-1, 360))
        assertFalse(permit(360, 640, 60f))
        assertFalse(permit(360, 640, type = "video/hevc"))
        assertFalse(permit(360, 640, type = null))
    }

    @Test fun interruptedOpensStartABoundedQuietInterval() {
        fun delay(elapsed: Long) = PlaybackPolicy.openingDelay(elapsed, true, false)
        assertEquals(80L, delay(0))
        assertEquals(80L, delay(25))
        assertEquals(80L, delay(99))
        assertEquals(0L, delay(100))
        assertEquals(0L, delay(1000))
        assertEquals(0L, PlaybackPolicy.openingDelay(1, false, false))
        assertEquals(0L, PlaybackPolicy.openingDelay(1, true, true))
        // Finishing the superseded opening must not launch an intermediate
        // selection. Each new settle replaces the one pending item.
        for (ms in 0L..370L step 48) {
            assertEquals(80L, PlaybackPolicy.openingDelay(ms + 15, false, false, burstMs = ms))
        }
        assertEquals(15L, PlaybackPolicy.openingDelay(450, false, false, burstMs = 435))
        assertEquals(0L, PlaybackPolicy.openingDelay(465, false, false, burstMs = 450))
        assertEquals(0L, PlaybackPolicy.openingDelay(100, true, true, burstMs = 50))
    }

    @Test fun firstPictureDoesNotBypassProtectionForNewDecodersOrBackToBackBursts() {
        fun delay(age: Long, overlap: Long? = null) =
            PlaybackPolicy.openingDelay(70, false, false, decoderAgeMs = age, lastOverlapMs = overlap)
        assertEquals(80L, delay(50))
        assertEquals(80L, delay(99))
        assertEquals(0L, delay(100))
        assertEquals(0L, delay(1500))
        assertEquals(80L, delay(1500, 499))
        assertEquals(0L, delay(1500, 500))
        // A retained picture, a standby or a recovery attempt remains immediate.
        assertEquals(0L, PlaybackPolicy.openingDelay(50, false, true, 40, 20, 10))
    }

    @Test fun steppingUsesPresentationOrderWithVariableCadenceAndBFrames() {
        val times = listOf(0L, 166667L, 33333L, 66667L, 33333L, 100000L, -1L)
        assertEquals(67L, PlaybackPolicy.adjacentTime(times, 33000, 1))
        assertEquals(33L, PlaybackPolicy.adjacentTime(times, 67000, -1))
        assertEquals(167L, PlaybackPolicy.adjacentTime(times, 101000, 1))
        assertEquals(67L, PlaybackPolicy.adjacentTime(times, 154000, -1))
        assertNull(PlaybackPolicy.adjacentTime(times, 0, -1))
        assertNull(PlaybackPolicy.adjacentTime(times, 167000, 1))
        assertNull(PlaybackPolicy.adjacentTime(emptyList(), 0, 1))
    }

    @Test fun estimatedFrameStepRejectsUnknownAndOutOfBoundsCadence() {
        for (fps in listOf(null, 0f, -1f, Float.NaN, Float.POSITIVE_INFINITY, 900f)) {
            assertNull(PlaybackPolicy.estimatedStep(1000, fps, 1, 2000))
        }
        assertEquals(33L, PlaybackPolicy.estimatedStep(67, 30f, -1, 2000))
        assertEquals(67L, PlaybackPolicy.estimatedStep(33, 30f, 1, 2000))
        assertNull(PlaybackPolicy.estimatedStep(0, 10f, -1, 2000))
        assertNull(PlaybackPolicy.estimatedStep(1900, 10f, 1, 2000))
    }

    @Test fun largeVideoLeavesTheSystemReserveUntouched() {
        val mib = 1024L * 1024
        fun room(width: Int, height: Int, free: Long, low: Boolean = false) =
            PlaybackPolicy.allowsPicture(width, height, low, free * mib, 192 * mib)
        assertTrue(room(1920, 1080, 100, true))
        assertTrue(room(-1, -1, 0))
        assertFalse(room(3840, 2160, 1024, true))
        assertFalse(room(3840, 2160, 192))
        assertFalse(room(2160, 3840, 256))
        assertTrue(room(3840, 2160, 320))
        assertFalse(room(7680, 4320, 512))
        assertTrue(room(7680, 4320, 640))
        assertFalse(room(Int.MAX_VALUE, Int.MAX_VALUE, 32000))
    }

    @Test fun everyPressureSignalPreventsASecondDecoder() {
        for (flags in 0..63) {
            assertEquals(flags == 0, PlaybackPolicy.allowSecond(
                flags and 1 != 0, if (flags and 2 != 0) 2048 else 6000,
                if (flags and 4 != 0) 800 else 2400,
                flags and 8 != 0, flags and 16 != 0, flags and 32 != 0))
        }
    }

    @Test fun speculativeFormatsNeedKnownConservativeBounds() {
        fun accepts(w: Int, h: Int, fps: Float, mime: String? = "video/avc") =
            PlaybackPolicy.lightAvc(mime, w, h, fps)
        assertTrue(accepts(1080, 1920, 30f))
        assertTrue(accepts(1280, 720, 29.97f))
        assertFalse(accepts(3840, 2160, 30f))
        assertFalse(accepts(1920, 1080, 60f))
        assertFalse(accepts(1920, -1, 30f))
        assertFalse(accepts(720, 1280, -1f))
        assertFalse(accepts(720, 1280, 30f, "video/hevc"))
    }

    @Test fun limitsCompressedPreloads() {
        assertEquals(1, PlaybackPolicy.preloadCount(true, true))
        assertEquals(2, PlaybackPolicy.preloadCount(true, false))
        assertEquals(3, PlaybackPolicy.preloadCount(false, false))
    }

    @Test fun invalidDisplayMetadataCannotBreakTheReporter() {
        for (ratio in listOf(Float.NaN, Float.POSITIVE_INFINITY, 0f, -1f)) {
            assertEquals(720, PlaybackPolicy.displayWidth(720, ratio))
        }
        assertEquals(640, PlaybackPolicy.displayWidth(720, 8f / 9))
        assertEquals(0, PlaybackPolicy.displayWidth(-1, 1f))
    }

    @Test fun av1AdmissionChecksMp4AndWebmWithoutTrustingConflictingMetadata() {
        val eight = byteArrayOf(0x81.toByte(), 5, 0x0c, 0)
        val ten = byteArrayOf(0x81.toByte(), 1, 0x4c, 0)
        assertTrue(PlaybackPolicy.knownEightBitAv1(8, 8, null, null))
        assertTrue(PlaybackPolicy.knownEightBitAv1(-1, -1, "av01.0.04M.08", null))
        assertTrue(PlaybackPolicy.knownEightBitAv1(null, null, null, eight))
        assertFalse(PlaybackPolicy.knownEightBitAv1(null, null, null, ten))
        assertFalse(PlaybackPolicy.knownEightBitAv1(8, 8, "av01.0.04M.10", eight))
        assertFalse(PlaybackPolicy.knownEightBitAv1(10, 10, null, null))
        assertFalse(PlaybackPolicy.knownEightBitAv1(null, -1, null, byteArrayOf(1, 2)))
    }
}
