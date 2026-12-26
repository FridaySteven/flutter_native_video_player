import AVFoundation

/// MP4 sample entries can describe the padded buffer even when the AVC/HEVC
/// parameter sets specify a smaller picture. Core Media parses the parameter
/// sets for us. Never infer a crop from alignment or the colours of a frame.
struct PictureAperture {
    let encoded: CGSize
    let visible: CGRect
    let aspect: CGFloat

    init?(_ format: CMVideoFormatDescription) {
        let size = CMVideoFormatDescriptionGetDimensions(format)
        let encoded = CGSize(width: Int(size.width), height: Int(size.height))
        let clean = CMVideoFormatDescriptionGetCleanAperture(format, originIsAtTopLeft: true)
        let display = CMVideoFormatDescriptionGetPresentationDimensions(
            format, usePixelAspectRatio: true, useCleanAperture: false)
        let explicit = clean != CGRect(origin: .zero, size: encoded)
        guard encoded.width > 0, encoded.height > 0, display.height > 0 else { return nil }
        let picture: CGRect
        let canvas: CGSize
        if explicit {
            picture = clean
            canvas = encoded
        } else {
            guard let parsed = Self.bitstreamPicture(format),
                  encoded.width == parsed.coded.width || encoded.width == parsed.rect.width,
                  encoded.height == parsed.coded.height || encoded.height == parsed.rect.height,
                  parsed.coded.width - parsed.rect.width <= 64,
                  parsed.coded.height - parsed.rect.height <= 64 else { return nil }
            picture = parsed.rect
            canvas = parsed.coded
        }
        self.init(encoded: canvas, visible: picture,
                  pixelAspect: display.width / display.height * encoded.height / encoded.width)
    }

    init?(encoded: CGSize, visible: CGRect, pixelAspect: CGFloat) {
        guard encoded.width.isFinite, encoded.height.isFinite,
              visible.size.width >= 1, visible.size.height >= 1,
              visible.minX >= 0, visible.minY >= 0,
              visible.maxX <= encoded.width, visible.maxY <= encoded.height,
              pixelAspect.isFinite, pixelAspect > 0 else { return nil }
        self.encoded = encoded
        self.visible = visible
        aspect = visible.width * pixelAspect / visible.height
    }

    // Core Video reports clean pixels in lower-left coordinates. Texture
    // sampling starts at the top left, before applying the track rotation.
    static func fromBuffer(_ size: CGSize, clean: CGRect) -> PictureAperture? {
        guard clean.size != size else { return nil }
        let rect = CGRect(x: clean.minX, y: size.height - clean.maxY,
                          width: clean.size.width, height: clean.size.height)
        return PictureAperture(encoded: size, visible: rect, pixelAspect: 1)
    }

    // AVPlayer can already return a cropped pixel buffer (especially HEVC).
    // The decoder can remove padding on only one axis.
    func matches(_ buffer: CGSize) -> Bool {
        (buffer.width == encoded.width || buffer.width == visible.width) &&
            (buffer.height == encoded.height || buffer.height == visible.height)
    }

    func crop(buffer: CGSize) -> [Double]? {
        guard matches(buffer), visible.size != buffer else { return nil }
        // Clamp sampling inside the visible chroma texels. A bilinear filter
        // can otherwise interpolate a padded neighbour across the boundary.
        // One chroma radius plus half a luma sample on this 4:2:0 output.
        let inset: CGFloat = 1.5
        let left = buffer.width == encoded.width && visible.minX > 0 ? visible.minX + inset : 0
        let top = buffer.height == encoded.height && visible.minY > 0 ? visible.minY + inset : 0
        let right = visible.maxX < buffer.width ? visible.maxX - inset : buffer.width
        let bottom = visible.maxY < buffer.height ? visible.maxY - inset : buffer.height
        guard right > left, bottom > top else { return nil }
        return [left / buffer.width, top / buffer.height,
                right / buffer.width, bottom / buffer.height].map(Double.init)
    }

    private static func bitstreamPicture(_ format: CMVideoFormatDescription) -> SPSWindow.Bounds? {
        let codec = CMFormatDescriptionGetMediaSubType(format)
        let avc = codec == kCMVideoCodecType_H264
        guard avc || codec == kCMVideoCodecType_HEVC else { return nil }
        // Pointers returned by Core Media are owned by the original description.
        return withExtendedLifetime(format) {
            var pointers = [UnsafePointer<UInt8>]()
            var lengths = [Int]()
            var count = 1
            var header: Int32 = 0
            while pointers.count < count {
                var bytes: UnsafePointer<UInt8>?
                var length = 0
                let status = avc
                    ? CMVideoFormatDescriptionGetH264ParameterSetAtIndex(format,
                        parameterSetIndex: pointers.count, parameterSetPointerOut: &bytes,
                        parameterSetSizeOut: &length, parameterSetCountOut: &count, nalUnitHeaderLengthOut: &header)
                    : CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(format,
                        parameterSetIndex: pointers.count, parameterSetPointerOut: &bytes,
                        parameterSetSizeOut: &length, parameterSetCountOut: &count, nalUnitHeaderLengthOut: &header)
                guard status == noErr, let bytes, (1...32).contains(count), (1...65535).contains(length) else { return nil }
                pointers.append(bytes)
                lengths.append(length)
            }
            var parsed: CMFormatDescription?
            let status = avc
                ? CMVideoFormatDescriptionCreateFromH264ParameterSets(allocator: nil, parameterSetCount: count,
                    parameterSetPointers: pointers, parameterSetSizes: lengths,
                    nalUnitHeaderLength: header, formatDescriptionOut: &parsed)
                : CMVideoFormatDescriptionCreateFromHEVCParameterSets(allocator: nil, parameterSetCount: count,
                    parameterSetPointers: pointers, parameterSetSizes: lengths,
                    nalUnitHeaderLength: header, extensions: nil, formatDescriptionOut: &parsed)
            guard status == noErr, let parsed else { return nil }
            let size = CMVideoFormatDescriptionGetDimensions(parsed)
            let visible = CGSize(width: Int(size.width), height: Int(size.height))
            // Core Media gives us the visible dimensions but resets the origin
            // to zero. The SPS disambiguates left/top from right/bottom padding.
            let sets = pointers.indices.filter { i in
                avc ? pointers[i][0] & 31 == 7 : pointers[i][0] >> 1 & 63 == 33
            }
            guard sets.count == 1, let index = sets.first else { return nil }
            let units = UnsafeBufferPointer(start: pointers[index], count: lengths[index])
            guard let window = SPSWindow.read(Array(units), avc: avc),
                  window.rect.size == visible else { return nil }
            return window
        }
    }
}

// Read only through the H.264 frame crop or H.265 conformance window.
// Bounds on codes and lists also limit work on a malformed parameter set.
struct SPSWindow {
    typealias Bounds = (coded: CGSize, rect: CGRect)
    private enum Invalid: Error { case data }
    private var data: [UInt8] = []
    private var cursor = 0

    static func read(_ bytes: [UInt8], avc: Bool) -> Bounds? {
        guard (4...65535).contains(bytes.count) else { return nil }
        var reader = SPSWindow()
        var zeros = 0
        for byte in bytes.dropFirst(avc ? 1 : 2) {
            if zeros == 2 && byte == 3 {
                zeros = 0
                continue
            }
            reader.data.append(byte)
            zeros = byte == 0 ? zeros + 1 : 0
        }
        return try? reader.window(avc: avc)
    }

    private mutating func bits(_ n: Int = 1) throws -> Int {
        guard cursor + n <= data.count * 8 else { throw Invalid.data }
        var value = 0
        for _ in 0..<n {
            value = (value << 1) | Int((data[cursor / 8] >> (7 - cursor % 8)) & 1)
            cursor += 1
        }
        return value
    }

    @discardableResult private mutating func ue() throws -> Int {
        var zeros = 0
        while try bits() == 0 {
            zeros += 1
            guard zeros <= 16 else { throw Invalid.data }
        }
        return try (1 << zeros) - 1 + bits(zeros)
    }

    private mutating func avcChroma() throws -> Int {
        let profile = try bits(8)
        cursor += 16
        try ue()
        if [66, 77, 88].contains(profile) { return 1 }
        guard [100, 110, 122, 244].contains(profile) else { throw Invalid.data }
        let chroma = try ue()
        if chroma == 3 { cursor += 1 }
        try ue()
        try ue()
        cursor += 1
        if try bits() == 1 {
            for i in 0..<(chroma == 3 ? 12 : 8) {
                guard try bits() == 1 else { continue }
                var scale = 8
                for _ in 0..<(i < 6 ? 16 : 64) {
                    if scale == 0 { break }
                    let code = try ue()
                    let delta = code % 2 == 0 ? -(code / 2) : (code + 1) / 2
                    scale = (scale + delta) & 255
                }
            }
        }
        return chroma
    }

    private mutating func window(avc: Bool) throws -> Bounds {
        let chroma, width, height, fields: Int
        if avc {
            chroma = try avcChroma()
            try ue()
            switch try ue() {
            case 0: try ue()
            case 1:
                cursor += 1
                try ue()
                try ue()
                let n = try ue()
                guard n <= 255 else { throw Invalid.data }
                for _ in 0..<n { try ue() }
            case 2: break
            default: throw Invalid.data
            }
            try ue()
            cursor += 1
            width = try (ue() + 1) * 16
            let rows = try ue() + 1
            fields = try 2 - bits()
            height = rows * 16 * fields
            cursor += fields
        } else {
            cursor += 4
            let layers = try bits(3)
            cursor += 1 + 96
            if layers > 0 {
                let flags = try (0..<layers).map { _ in try bits(2) }
                cursor += (8 - layers) * 2
                for pair in flags {
                    if pair & 2 != 0 { cursor += 88 }
                    if pair & 1 != 0 { cursor += 8 }
                }
            }
            try ue()
            chroma = try ue()
            if chroma == 3 { cursor += 1 }
            width = try ue()
            height = try ue()
            fields = 1
        }
        guard chroma <= 3, try bits() == 1 else { throw Invalid.data }
        let subX = chroma == 1 || chroma == 2 ? 2 : 1
        let subY = (chroma == 1 ? 2 : 1) * fields
        let left = try ue() * subX, right = try ue() * subX
        let top = try ue() * subY, bottom = try ue() * subY
        guard width > left + right, height > top + bottom else { throw Invalid.data }
        let rect = CGRect(x: left, y: top, width: width - left - right, height: height - top - bottom)
        return (CGSize(width: width, height: height), rect)
    }
}
