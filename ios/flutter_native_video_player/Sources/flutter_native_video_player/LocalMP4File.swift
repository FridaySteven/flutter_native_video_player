import AVFoundation
import Darwin

/// Bounded sample-table inspection for local audio and picture recovery.
/// Some AVC decoders discard the right/bottom edge when the MP4 describes a
/// smaller picture and the SPS crops the left/top. Expose coded dimensions
/// in the four-byte sample entry field. The original file is never written.
final class LocalMP4File {
    private let handle: FileHandle
    private let modified: timespec
    private let position: Int64
    private let dimensions: [UInt8]
    let length: Int64

    init?(asset: AVURLAsset, track: AVAssetTrack, aperture: PictureAperture) {
        guard asset.url.isFileURL, aperture.visible.origin != .zero,
              !asset.hasProtectedContent,
              let formats = track.formatDescriptions as? [CMFormatDescription],
              formats.count == 1, let format = formats.first,
              CMFormatDescriptionGetMediaSubType(format) == kCMVideoCodecType_H264 else { return nil }
        let size = CMVideoFormatDescriptionGetDimensions(format)
        let declared = CGSize(width: Int(size.width), height: Int(size.height))
        guard (aperture.visible.minX > 0 && declared.width == aperture.visible.width) ||
              (aperture.visible.minY > 0 && declared.height == aperture.visible.height),
              let atoms = CMFormatDescriptionGetExtension(format,
                  extensionKey: kCMFormatDescriptionExtension_SampleDescriptionExtensionAtoms) as? [String: Any],
              let avcC = atoms["avcC"] as? Data, !avcC.isEmpty,
              let file = try? FileHandle(forReadingFrom: asset.url) else { return nil }
        var status = stat()
        guard fstat(file.fileDescriptor, &status) == 0,
              status.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG),
              let header = Self.header(file, length: status.st_size),
              let field = Self.dimensionOffset(header.data, config: avcC, size: declared),
              aperture.encoded.width <= 65535, aperture.encoded.height <= 65535 else { return nil }
        handle = file
        length = status.st_size
        modified = status.st_mtimespec
        position = header.offset + Int64(field)
        dimensions = [Int(aperture.encoded.width), Int(aperture.encoded.height)].flatMap {
            [UInt8($0 >> 8), UInt8($0 & 255)]
        }
    }

    private static func page(_ file: FileHandle, _ at: Int64, _ n: Int) -> Data? {
        var data = Data(count: n)
        let count = data.withUnsafeMutableBytes { bytes in
            pread(file.fileDescriptor, bytes.baseAddress, n, at)
        }
        return count == n ? data : nil
    }

    func read(_ offset: Int64, _ count: Int) -> Data? {
        var status = stat()
        guard (1...131072).contains(count), offset >= 0, offset <= length - Int64(count),
              fstat(handle.fileDescriptor, &status) == 0, status.st_size == length,
              status.st_mtimespec.tv_sec == modified.tv_sec,
              status.st_mtimespec.tv_nsec == modified.tv_nsec,
              var data = Self.page(handle, offset, count) else { return nil }
        let relative = Int(position - offset)
        for (i, byte) in dimensions.enumerated() where data.indices.contains(relative + i) {
            data[relative + i] = byte
        }
        return data
    }

    private static func header(_ file: FileHandle, length: Int64) -> (offset: Int64, data: Data)? {
        var at: Int64 = 0
        for _ in 0..<32 {
            guard at <= length - 8, let header = page(file, at, 8) else { return nil }
            let name = String(decoding: header[4..<8], as: UTF8.self)
            guard at != 0 || name == "ftyp", name != "pssh", name != "moof" else { return nil }
            var n = header.prefix(4).reduce(Int64(0)) { $0 << 8 | Int64($1) }
            if n == 1 {
                guard name != "moov", at <= length - 16, let extended = page(file, at + 8, 8) else { return nil }
                n = extended.reduce(Int64(0)) { $0 << 8 | Int64($1) }
                guard n >= 16 else { return nil }
            }
            guard n >= 8, n <= length - at else { return nil }
            if name == "moov" {
                guard n <= 2 * 1024 * 1024, let movie = page(file, at, Int(n)) else { return nil }
                return (at, movie)
            }
            at += n
        }
        return nil
    }

    // AVFoundation can silently omit mp4a entries containing MP3 or DTS.
    // Detect an actual soundtrack before the first silent picture is sent.
    static func hasOmittedAudio(_ asset: AVURLAsset) -> Bool {
        guard asset.url.isFileURL, !asset.hasProtectedContent,
              let file = try? FileHandle(forReadingFrom: asset.url) else { return false }
        var status = stat()
        guard fstat(file.fileDescriptor, &status) == 0,
              status.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG),
              let movie = header(file, length: status.st_size) else { return false }
        return sampleEntries(movie.data)?.contains { entry in
            ["mp4a", "dtsc", "dtsh", "dtsl", "dtse"].contains(entry.name) &&
                (entry.config?.name == "esds" || entry.config?.name == "ddts")
        } == true
    }

    static func dimensionOffset(_ movie: Data, config: Data, size: CGSize) -> Int? {
        guard let tracks = sampleEntries(movie)?.filter({ $0.name == "avc1" }),
              tracks.count == 1, let entry = tracks.first,
              let record = entry.config, record.name == "avcC",
              movie[record.range.dropFirst(8)] == config else { return nil }
        let field = entry.range.lowerBound + 32
        let width = Int(movie[field]) << 8 | Int(movie[field + 1])
        let height = Int(movie[field + 2]) << 8 | Int(movie[field + 3])
        return CGSize(width: width, height: height) == size ? field : nil
    }

    private typealias Box = (name: String, range: Range<Int>)
    private typealias Entry = (name: String, range: Range<Int>, config: Box?)

    // Walk the sample table only. Never search payloads for codec names.
    private static func sampleEntries(_ movie: Data) -> [Entry]? {
        func value(_ start: Int, _ count: Int) -> Int {
            movie[start..<(start + count)].reduce(0) { $0 << 8 | Int($1) }
        }
        func boxes(_ parent: Range<Int>, after: Int = 8) -> [Box]? {
            var result = [Box]()
            var at = parent.lowerBound + after
            while at < parent.upperBound {
                guard at <= parent.upperBound - 8, result.count < 64 else { return nil }
                let n = value(at, 4)
                guard n >= 8, n <= parent.upperBound - at else { return nil }
                let name = String(decoding: movie[(at + 4)..<(at + 8)], as: UTF8.self)
                result.append((name, at..<(at + n)))
                at += n
            }
            return result
        }
        guard movie.count >= 8, let top = boxes(movie.indices),
              !top.contains(where: { $0.name == "mvex" || $0.name == "pssh" }) else { return nil }
        var result = [Entry]()
        for track in top where track.name == "trak" {
            var range = track.range
            for name in ["mdia", "minf", "stbl", "stsd"] {
                guard let nested = boxes(range)?.filter({ $0.name == name }), nested.count == 1 else { return nil }
                range = nested[0].range
            }
            guard range.count >= 16, value(range.lowerBound + 12, 4) == 1,
                  let entries = boxes(range, after: 16), entries.count == 1 else { return nil }
            let entry = entries[0]
            guard !["enca", "encv", "drms", "drmi"].contains(entry.name) else { return nil }
            let prefix: Int
            switch entry.name {
            case "avc1": prefix = 86
            case "mp4a", "dtsc", "dtsh", "dtsl", "dtse":
                guard entry.range.count >= 36 else { return nil }
                if value(entry.range.lowerBound + 16, 2) != 0 { continue }
                prefix = 36
            default: continue
            }
            guard entry.range.count >= prefix,
                  let children = boxes(entry.range, after: prefix),
                  !children.contains(where: { $0.name == "sinf" }) else { return nil }
            let configs = children.filter { ["avcC", "esds", "ddts"].contains($0.name) }
            result.append((entry.name, entry.range, configs.count == 1 ? configs[0] : nil))
        }
        return result
    }
}
