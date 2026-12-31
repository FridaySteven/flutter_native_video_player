package dev.nativevideo.flutter_native_video_player

import java.io.File
import java.io.RandomAccessFile

/**
 * Sparse, read-only fallback for a local recording with no native seek table.
 * Called on Media3's loader, only after the extractor reports it cannot seek.
 * File offsets are container boundaries, never estimates based on bitrate.
 */
internal class LocalSeekIndex private constructor(private val input: RandomAccessFile) {
    data class Table(val positions: LongArray, val timesUs: LongArray, val durationUs: Long)

    companion object {
        private const val MAX_TIME_US = 12L * 3600 * 1_000_000
        private const val MAX_GAP_US = 60_000_000L
        private const val MAX_POINTS = 32_768

        fun read(file: File, matroska: Boolean, durationUs: Long,
                 diagnostic: ((String) -> Unit)? = null): Table? {
            var scan: LocalSeekIndex? = null
            var outcome = "unavailable"
            return try {
                if (!file.isFile || file.length() !in 1..(16L shl 30)) {
                    outcome = "notFileOrSizeLimit"
                    return null
                }
                val stamp = file.lastModified()
                RandomAccessFile(file, "r").use { handle ->
                    val index = LocalSeekIndex(handle)
                    scan = index
                    val endUs = if (matroska) index.readMatroska(durationUs) else index.readFragments()
                    val length = if (durationUs > 0) durationUs else endUs
                    outcome = when {
                        !index.inBudget() -> "scanTimeOrCancel"
                        stamp != file.lastModified() || file.length() != index.size -> "fileChanged"
                        length !in 1..MAX_TIME_US -> "invalidDuration"
                        index.count == 0 -> "noIndependentPoints"
                        length - index.times[index.count - 1] !in 1..MAX_GAP_US -> "uncoveredEnd"
                        index.count == 1 && !index.internalSync -> "singlePointNoInternalSync"
                        index.count == 1 && (length > 45_000_000 || index.size > 64L * 1024 * 1024) ->
                            "singlePointCostLimit"
                        else -> "rebuilt"
                    }
                    if (outcome != "rebuilt") return null
                    Table(index.offsets.copyOf(index.count), index.times.copyOf(index.count), length)
                }
            } catch (error: Exception) {
                // Incomplete, changing, over budget or unsupported: retain linear playback.
                outcome = when {
                    error is java.io.IOException -> "readFailure"
                    error is SecurityException -> "accessDenied"
                    scan?.inBudget() == false -> "scanTimeOrCancel"
                    (scan?.pages ?: 0) > 16_384 -> "pageLimit"
                    (scan?.elements ?: 0) > 250_000 -> "elementLimit"
                    error is Rejected -> error.rule
                    else -> "invalidStructure"
                }
                null
            } finally {
                // Never pass exception text or bytes from the source to a host.
                if (diagnostic != null) {
                    val index = scan
                    diagnostic("index=$outcome" + if (index == null) "" else
                        " stage=${index.stage} offset=${index.pos} points=${index.count}" +
                        " innerSync=${index.internalSync} fragments=${index.fragments}" +
                        " pages=${index.pages} scanMs=${(System.nanoTime() - index.started) / 1_000_000}" +
                        (index.video?.summary() ?: ""))
                }
            }
        }
    }

    private class Rejected(val rule: String) : IllegalArgumentException()
    private fun checkIndex(condition: Boolean, rule: String) {
        if (!condition) throw Rejected(rule)
    }

    private var stage = "header"
    private var fragments = 0
    private var video: VideoTrack? = null

    private val size = input.length()
    private val started = System.nanoTime()
    private val page = ByteArray(4096)
    private var pageStart = -1L
    private var pageEnd = -1L
    private var pages = 0
    private var elements = 0
    private var pos = 0L
    private var offsets = LongArray(64)
    private var times = LongArray(64)
    private var count = 0
    private var internalSync = false
    private var previousTimeUs = -1L

    private fun point(offset: Long, timeUs: Long) {
        checkIndex(count < MAX_POINTS && timeUs in 0..MAX_TIME_US && offset in 1 until size, "pointBounds")
        if (count == 0) {
            checkIndex(timeUs <= 500_000, "lateFirstPoint")
        } else {
            checkIndex(offset > offsets[count - 1] && timeUs - previousTimeUs in 1..MAX_GAP_US,
                "nonMonotonicOrLongGap")
        }
        if (count == offsets.size) {
            offsets = offsets.copyOf(count * 2)
            times = times.copyOf(count * 2)
        }
        previousTimeUs = timeUs
        offsets[count] = offset
        // IndexSeekMap otherwise invents an extra seek to byte zero.
        times[count] = if (count == 0) 0 else timeUs
        count++
    }

    private fun inBudget() = !Thread.currentThread().isInterrupted &&
        System.nanoTime() - started < 1_500_000_000L

    private fun byte(): Int {
        if (pos < pageStart || pos >= pageEnd) {
            // Up to 64 MiB of header reads. Each page is independent of file size.
            require(++pages <= 16_384 && pos in 0 until size && inBudget())
            input.seek(pos)
            pageStart = pos
            pageEnd = pos + input.read(page)
            require(pageEnd > pos)
        }
        return page[(pos++ - pageStart).toInt()].toInt() and 255
    }

    private fun number(bytes: Long): Long {
        require(bytes in 1..8)
        var value = 0L
        repeat(bytes.toInt()) { value = (value shl 8) or byte().toLong() }
        require(value >= 0)
        return value
    }

    private fun vint(id: Boolean = false): Long {
        val first = byte()
        val extra = Integer.numberOfLeadingZeros(first) - 24
        require(extra in 0..(if (id) 3 else 7))
        var value = (if (id) first else first xor (128 shr extra)).toLong()
        repeat(extra) { value = (value shl 8) or byte().toLong() }
        return if (!id && value == (1L shl (7 * (extra + 1))) - 1) -1 else value
    }

    private inline fun ebml(limit: Long, visit: (Long, Long, Long) -> Unit) {
        while (pos < limit) {
            val start = pos
            val id = vint(true)
            val bytes = vint()
            require(++elements <= 250_000 && bytes in 0..(limit - pos))
            val end = pos + bytes
            visit(id, end, start)
            require(pos <= end)
            pos = end
        }
    }

    private fun readMatroska(durationUs: Long): Long {
        require(vint(true) == 0x1a45dfa3L)
        val header = vint()
        require(header in 1..(size - pos))
        pos += header
        require(vint(true) == 0x18538067L)
        val segment = vint()
        require(segment == -1L || segment == size - pos)
        var scaleNs = 1_000_000L
        var video = -1L
        var frameNs = 0L
        var lastCluster = -1L
        var lastPictureCluster = -1L
        fun timestamp(ticks: Long): Long {
            require(ticks in 0..(MAX_TIME_US * 1000 / scaleNs))
            return ticks * scaleNs / 1000
        }
        fun cluster(end: Long, start: Long, last: Boolean): Long {
            var clock = -1L
            var latest = -1L
            ebml(end) { id, stop, _ ->
                when (id) {
                    0xe7L -> clock = number(stop - pos)
                    0xa3L -> if (vint() == video) { // SimpleBlock
                        require(clock >= 0 && stop - pos > 3)
                        val relative = number(2).toShort().toLong()
                        val flags = byte()
                        val time = timestamp(clock + relative)
                        latest = maxOf(latest, time)
                        if (!last) {
                            if (flags and 0x86 == 0x80) point(start, time)
                            return latest
                        }
                    }
                }
            }
            return latest
        }
        ebml(size) { id, end, start ->
            when (id) {
                0x1549a966L -> {
                    require(lastCluster < 0)
                    ebml(end) { tag, stop, _ ->
                        if (tag == 0x2ad7b1L) {
                            scaleNs = number(stop - pos)
                            require(scaleNs in 1..1_000_000_000)
                        }
                    }
                }
                0x1654ae6bL -> {
                    stage = "mkvTracks"
                    require(lastCluster < 0)
                    ebml(end) { tag, stop, _ ->
                        if (tag == 0xaeL) {
                            var track = -1L
                            var type = -1L
                            var ns = 0L
                            ebml(stop) { key, limit, _ ->
                                when (key) {
                                    0xd7L -> track = number(limit - pos)
                                    0x83L -> type = number(limit - pos)
                                    0x23e383L -> ns = number(limit - pos)
                                }
                            }
                            if (type == 1L) {
                                require(video < 0 && track > 0)
                                video = track
                                frameNs = ns
                            }
                        }
                    }
                }
                0x1f43b675L -> {
                    stage = "mkvCluster"
                    fragments++
                    require(video > 0)
                    lastCluster = start
                    if (cluster(end, start, false) >= 0) lastPictureCluster = start
                }
            }
        }
        if (durationUs > 0) return durationUs
        // A finalized capture may still have an unknown segment size and no
        // Duration. Only infer its end from a timed final video sample.
        checkIndex(lastPictureCluster >= 0 && frameNs in 1_000_000..1_000_000_000, "missingFrameDuration")
        pos = lastPictureCluster
        require(vint(true) == 0x1f43b675L)
        val bytes = vint()
        require(bytes in 1..(size - pos))
        val last = cluster(pos + bytes, lastPictureCluster, true)
        require(last >= 0)
        return last + frameNs / 1000
    }

    private data class Box(val name: String, val start: Long, val data: Long, val end: Long)
    private fun boxes(parent: Box): Sequence<Box> = sequence {
        var at = parent.data
        while (at < parent.end) {
            require(++elements <= 250_000 && parent.end - at >= 8)
            pos = at
            var length = number(4)
            val name = String(CharArray(4) { byte().toChar() })
            if (length == 1L) length = number(8)
            require(length in (pos - at)..(parent.end - at))
            yield(Box(name, at, pos, at + length))
            at += length
        }
    }
    private fun Box.child(name: String) = boxes(this).singleOrNull { it.name == name }
        ?: throw Rejected("missingOrMultiple_$name")
    private fun Box.uint(at: Long, width: Long = 4): Long {
        require(at >= 0 && at <= end - data - width)
        pos = data + at
        return number(width)
    }

    // Match FragmentedMp4Extractor: a single whole-track edit subtracts
    // the media start. A leading empty edit followed by the track leaves
    // the fragment timestamps unchanged. Reject cuts and rate changes.
    private fun videoEdit(track: Box): Long {
        val edits = boxes(track).filter { it.name == "edts" }.take(2).toList()
        if (edits.isEmpty()) return 0
        stage = "mp4Edit"
        val list = edits.single().child("elst")
        require(list.uint(0) == 0L)
        return when (list.uint(4)) {
            1L -> {
                require(list.uint(8) == 0L && list.uint(16) == 0x10000L)
                list.uint(12)
            }
            2L -> {
                require(list.uint(12) == 0xffffffffL && list.uint(16) == 0x10000L &&
                    list.uint(20) == 0L && list.uint(24) < 0x80000000L && list.uint(28) == 0x10000L)
                0
            }
            else -> error("Unsupported edit list")
        }
    }

    private fun Box.trackField(): Long = when (uint(0, 1)) {
        0L -> uint(12)
        1L -> uint(20)
        else -> error("Unknown track header version")
    }

    private data class SampleDefaults(val duration: Long, val size: Long, val flags: Long)

    // trex applies to a track ID, regardless of the order of the audio and
    // video tracks. Never substitute another track's clock for a missing one.
    private fun trackDefaults(movie: Box, id: Long): SampleDefaults? {
        stage = "mp4Defaults"
        val extensions = boxes(movie).filter { it.name == "mvex" }.take(2).toList()
        checkIndex(extensions.size <= 1, "multipleMvex")
        val mvex = extensions.firstOrNull() ?: return null
        var result: SampleDefaults? = null
        for (box in boxes(mvex)) {
            if (box.name != "trex" || box.uint(4) != id) continue
            checkIndex(result == null, "duplicateTrex")
            checkIndex(box.end - box.data == 24L && box.uint(0) == 0L, "invalidTrex")
            result = SampleDefaults(box.uint(12), box.uint(16), box.uint(20))
        }
        return result
    }

    private fun mp4Video(movie: Box): VideoTrack {
        val track = boxes(movie).singleOrNull {
            it.name == "trak" && it.child("mdia").child("hdlr").uint(8) == 0x76696465L // vide
        } ?: throw Rejected("videoTrackCount")
        val id = track.child("tkhd").trackField()
        val scale = track.child("mdia").child("mdhd").trackField()
        val edit = videoEdit(track)
        require(id > 0 && scale in 1..1_000_000_000 && edit <= scale)
        return VideoTrack(id, scale, edit, trackDefaults(movie, id))
    }

    private inner class VideoTrack(
        val id: Long, val scale: Long, val edit: Long, val trex: SampleDefaults?
    ) {
        private var samples = 0L
        private var nextDecode = 0L
        private var presentationEnd = 0L
        private var runFlags: Int? = null
        private var durationSource = "-"
        private var firstFlags: Long? = null
        val durationUs get() = timeUs(presentationEnd)

        fun summary() = buildString {
            runFlags?.let { append(" trunFlags=0x${it.toString(16)}") }
            append(" scale=$scale trexDuration=${trex?.duration ?: "-"} durationSource=$durationSource")
            firstFlags?.let { append(" firstFlags=0x${it.toString(16)}") }
        }

        private fun timeUs(ticks: Long): Long {
            require(ticks in 0..(MAX_TIME_US / 1_000_000 * scale))
            return ticks / scale * 1_000_000 + (ticks % scale) * 1_000_000 / scale
        }

        fun fragment(fragment: Box, data: Box) {
            stage = "mp4Fragment"
            fragments++
            var seen = false
            for (track in boxes(fragment).filter { it.name == "traf" }) {
                val header = track.child("tfhd")
                // Each track must reset its decode clock after a random seek.
                val decode = track.child("tfdt")
                require(decode.uint(0, 1) <= 1)
                val base = decode.uint(4, if (decode.uint(0, 1) == 1L) 8 else 4)
                if (header.uint(4) != id) continue
                checkIndex(!seen && base >= nextDecode && base <= MAX_TIME_US / 1_000_000 * scale,
                    "overlappingOrInvalidDecodeTime")
                seen = true
                run(fragment.start, header, track.child("trun"), base, data)
            }
        }

        // Only index fragments containing a single contiguous video run.
        // Match Media3's precedence for each field: trun, then tfhd, then trex.
        // An explicit zero is never replaced by a lower-priority default.
        private fun run(start: Long, header: Box, run: Box, base: Long, data: Box) {
            stage = "mp4Run"
            val flags = run.uint(0).toInt() and 0xffffff
            runFlags = flags
            val n = run.uint(4)
            samples += n
            checkIndex(n in 1..65_536 && samples <= 3_000_000, "sampleLimit")
            checkIndex(flags and 0x0f05 == flags && flags and 1 != 0 &&
                flags and 0x404 != 0x404 && run.uint(0, 1) <= 1, "unsupportedRunFlags")
            val perSampleFlags = flags and 0x400 != 0
            var cursor = 12L
            fun next() = run.uint(cursor).also { cursor += 4 }
            val first = if (flags and 4 != 0) next() else null
            val defaults = header.uint(0).toInt()
            var field = 8L
            fun fieldIf(flag: Int, width: Long = 4): Long? = if (defaults and flag == 0)
                null else header.uint(field, width).also { field += width }
            val offset = fieldIf(1, 8) ?: start
            require(offset <= size)
            val videoStart = offset + run.uint(8).toInt()
            checkIndex(videoStart in data.data until data.end, "invalidDataOffset")
            fieldIf(2) // sample description index
            val fragmentDuration = fieldIf(8)
            val duration = fragmentDuration ?: trex?.duration ?: 0
            val bytes = fieldIf(16) ?: trex?.size ?: 0
            val sampleFlags = fieldIf(32) ?: trex?.flags
            durationSource = when {
                flags and 0x100 != 0 -> "trun"
                fragmentDuration != null -> "tfhd"
                trex != null -> "trex"
                else -> "missing"
            }
            var ticks = base
            var remaining = data.end - videoStart
            var firstPresentation = 0L
            var startFlags = 0L
            var marksNonSync = false
            var laterKey = false
            repeat(n.toInt()) { i ->
                val step = if (flags and 0x100 != 0) next() else duration
                checkIndex(step in 1..scale, "invalidSampleDuration")
                val length = if (flags and 0x200 != 0) next() else bytes
                checkIndex(length in 1..remaining, "invalidSampleSize")
                remaining -= length
                val sample = if (perSampleFlags) next() else
                    if (i == 0) first ?: sampleFlags else sampleFlags
                // Like FragmentedMp4Extractor, accept signed offsets in version
                // zero runs too. The one-second bound still applies either way.
                val shift = if (flags and 0x800 != 0) next().toInt().toLong() else 0L
                checkIndex(shift in -scale..scale, "invalidCompositionOffset")
                val presentation = ticks + shift - edit
                presentationEnd = maxOf(presentationEnd, presentation + step)
                if (i == 0) {
                    startFlags = sample ?: throw Rejected("missingSyncFlags")
                    if (firstFlags == null) firstFlags = startFlags
                    firstPresentation = presentation
                } else if (perSampleFlags && sample != null) {
                    if (sample and 0x10000L != 0L) marksNonSync = true
                    if (sample and 0x03010000L == 0x02000000L && presentation > firstPresentation) {
                        laterKey = true
                    }
                }
                ticks += step
            }
            require(cursor == run.end - run.data)
            // Media3 reads the non-sync bit. When sample_depends_on is
            // unspecified, require explicit per-sample contrast in this run.
            // A stream of zero defaults alone cannot establish a keyframe.
            val independent = startFlags and 0x03010000L == 0x02000000L
            val syncBitOnly = startFlags and 0x0f010000L == 0L && marksNonSync
            if (independent || syncBitOnly) {
                point(start, timeUs(firstPresentation))
                if (count == 1 && laterKey) internalSync = true
            }
            nextDecode = ticks
        }
    }

    private fun readFragments(): Long {
        val top = boxes(Box("file", 0, 0, size)).iterator()
        for (box in top) {
            when (box.name) {
                "moov" -> {
                    stage = "mp4Tracks"
                    require(video == null)
                    video = mp4Video(box)
                }
                "moof" -> {
                    stage = "mp4Fragment"
                    if (!top.hasNext()) throw Rejected("missingMdat")
                    val data = top.next()
                    checkIndex(data.name == "mdat" && data.end > data.data, "missingMdat")
                    requireNotNull(video).fragment(box, data)
                }
                "mdat" -> throw Rejected("standaloneMdat")
                "sidx" -> throw Rejected("existingSidx")
            }
        }
        return requireNotNull(video).durationUs
    }
}
