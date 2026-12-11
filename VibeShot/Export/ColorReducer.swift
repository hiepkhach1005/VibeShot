import CoreGraphics
import Foundation

/// How a lossless container gives up colour precision for size. PNG and BMP have no quality knob
/// of their own (Image I/O silently ignores one), so the quality percentage selects one of these.
enum ColorReduction: Equatable, Sendable {
    /// Direct colour with each channel rounded to a multiple of this power of two. Other steps break
    /// PNG's modulo-256 row filters and can make the file larger than the lossless one.
    case channelStep(Int)
    /// Indexed colour with at most this many palette entries.
    case palette(Int)

    static let paletteThreshold = 75

    /// Returns nil at 100%, which must stay pixel-exact.
    init?(quality: Int) {
        let quality = min(max(quality, 1), 100)
        guard quality < 100 else { return nil }
        if quality >= Self.paletteThreshold {
            self = .channelStep(quality >= 90 ? 2 : quality >= 80 ? 4 : 8)
        } else {
            // 1% -> 8 colours, 74% -> 256 colours, evenly spaced in powers of two.
            let exponent = 3 + 5 * Double(quality - 1) / Double(Self.paletteThreshold - 2)
            self = .palette(Int(pow(2, exponent).rounded()))
        }
    }
}

/// Opaque 8-bit sRGB pixels, four bytes each (R, G, B, unused), top row first.
struct OpaquePixels {
    let width: Int
    let height: Int
    /// `Data` so an image can be created without copying; a 6K display is about 100 MB.
    var bytes: Data

    /// Display captures are opaque; any alpha is flattened against white.
    init(_ image: CGImage) throws {
        width = image.width
        height = image.height
        bytes = Data(count: image.width * image.height * 4)
        let size = CGRect(x: 0, y: 0, width: image.width, height: image.height)
        let drawn = bytes.withUnsafeMutableBytes { buffer -> Bool in
            guard let context = CGContext(
                data: buffer.baseAddress,
                width: image.width,
                height: image.height,
                bitsPerComponent: 8,
                bytesPerRow: image.width * 4,
                space: Self.colorSpace,
                bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
            ) else { return false }
            context.interpolationQuality = .none
            context.setFillColor(CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 1))
            context.fill(size)
            context.draw(image, in: size)
            return true
        }
        guard drawn else { throw ImageEncodingError.flattenFailed }
    }

    static var colorSpace: CGColorSpace { CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB() }

    mutating func roundChannels(toMultipleOf step: Int) {
        // Clamping to 255 keeps pure white exact; black already is.
        let table = (0...255).map { UInt8(min(($0 + step / 2) / step * step, 255)) }
        bytes.withUnsafeMutableBytes { pixels in
            for index in pixels.indices { pixels[index] = table[Int(pixels[index])] }
        }
    }

    func makeImage() throws -> CGImage {
        guard let provider = CGDataProvider(data: bytes as CFData),
              let image = CGImage(
                width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: width * 4,
                space: Self.colorSpace, bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue),
                provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent
              )
        else { throw ImageEncodingError.finalizeFailed }
        return image
    }
}

/// One palette index per pixel, top row first. The palette is packed R, G, B.
struct IndexedPixels {
    let width: Int
    let height: Int
    let indices: [UInt8]
    let palette: [UInt8]
    var colorCount: Int { palette.count / 3 }

    /// Variance-based colour quantization over a 6-bit-per-channel histogram. It is linear in the
    /// pixel count and does not dither, so flat interface areas stay flat and compress well.
    init(_ source: OpaquePixels, maxColors: Int) {
        var counts = [Int](repeating: 0, count: 1 << 18)
        var sums = [Int](repeating: 0, count: 3 << 18)
        source.bytes.withUnsafeBytes { pixels in
            for offset in stride(from: 0, to: pixels.count, by: 4) {
                let red = Int(pixels[offset]), green = Int(pixels[offset + 1]), blue = Int(pixels[offset + 2])
                let key = Self.key(red, green, blue)
                counts[key] += 1
                sums[key * 3] += red
                sums[key * 3 + 1] += green
                sums[key * 3 + 2] += blue
            }
        }
        var cells: [Cell] = []
        for key in counts.indices where counts[key] > 0 {
            let count = Double(counts[key])
            cells.append(Cell(key: key, count: count, mean: SIMD3(
                Double(sums[key * 3]) / count, Double(sums[key * 3 + 1]) / count, Double(sums[key * 3 + 2]) / count
            )))
        }

        var boxes = [Box(cells[...])]
        while boxes.count < min(max(maxColors, 1), 256) {
            guard let worst = boxes.indices.max(by: { boxes[$0].error < boxes[$1].error }),
                  boxes[worst].error > 0, let (low, high) = boxes[worst].split()
            else { break }
            boxes[worst] = low
            boxes.append(high)
        }

        var lookup = [UInt8](repeating: 0, count: 1 << 18)
        var palette: [UInt8] = []
        for (index, box) in boxes.enumerated() {
            for channel in 0..<3 { palette.append(UInt8(min(max(box.mean[channel].rounded(), 0), 255))) }
            for cell in box.cells { lookup[cell.key] = UInt8(index) }
        }
        var indices = [UInt8](repeating: 0, count: source.width * source.height)
        source.bytes.withUnsafeBytes { pixels in
            for pixel in indices.indices {
                let offset = pixel * 4
                indices[pixel] = lookup[Self.key(Int(pixels[offset]), Int(pixels[offset + 1]), Int(pixels[offset + 2]))]
            }
        }
        width = source.width
        height = source.height
        self.indices = indices
        self.palette = palette
    }

    func makeImage() throws -> CGImage {
        guard let space = CGColorSpace(indexedBaseSpace: OpaquePixels.colorSpace, last: colorCount - 1, colorTable: palette),
              let provider = CGDataProvider(data: Data(indices) as CFData),
              let image = CGImage(
                width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 8, bytesPerRow: width,
                space: space, bitmapInfo: [], provider: provider, decode: nil,
                shouldInterpolate: false, intent: .defaultIntent
              )
        else { throw ImageEncodingError.finalizeFailed }
        return image
    }

    private static func key(_ red: Int, _ green: Int, _ blue: Int) -> Int {
        (red >> 2) << 12 | (green >> 2) << 6 | (blue >> 2)
    }

    private struct Cell {
        let key: Int
        let count: Double
        let mean: SIMD3<Double>
    }

    private struct Box {
        let cells: ArraySlice<Cell>
        let mean: SIMD3<Double>
        /// Total squared distance along the widest channel; the box with the most is split next.
        let error: Double
        private let channel: Int

        init(_ cells: ArraySlice<Cell>) {
            var count = 0.0, sum = SIMD3<Double>(), spread = SIMD3<Double>()
            for cell in cells { count += cell.count; sum += cell.mean * cell.count }
            let mean = sum / max(count, 1)
            for cell in cells { let delta = cell.mean - mean; spread += delta * delta * cell.count }
            let channel = (0..<3).max { spread[$0] < spread[$1] } ?? 0
            self.cells = cells
            self.mean = mean
            self.channel = channel
            error = cells.count > 1 ? spread[channel] : 0
        }

        func split() -> (Box, Box)? {
            var ordered = Array(cells)
            let middle = ordered.partition { $0.mean[channel] > mean[channel] }
            guard middle > 0, middle < ordered.count else { return nil }
            return (Box(ordered[..<middle]), Box(ordered[middle...]))
        }
    }
}

/// Writes the reduced-depth BMP variants Image I/O cannot produce. BMP is uncompressed, so bits per
/// pixel are the only size control: 16 (RGB565), 8, or 4.
enum ReducedBMPWriter {
    static func encode(_ pixels: OpaquePixels) -> Data {
        let masks: [UInt32] = [0xF800, 0x07E0, 0x001F]
        var table = Data()
        for mask in masks { table.appendLittleEndian(mask) }
        return file(width: pixels.width, height: pixels.height, bitsPerPixel: 16, compression: 3, colorCount: 0, table: table) { row, line in
            pixels.bytes.withUnsafeBytes { bytes in
                for x in 0..<pixels.width {
                    let offset = (row * pixels.width + x) * 4
                    let red = (Int(bytes[offset]) * 31 + 127) / 255
                    let green = (Int(bytes[offset + 1]) * 63 + 127) / 255
                    let blue = (Int(bytes[offset + 2]) * 31 + 127) / 255
                    let value = red << 11 | green << 5 | blue
                    line[x * 2] = UInt8(value & 0xFF)
                    line[x * 2 + 1] = UInt8(value >> 8)
                }
            }
        }
    }

    static func encode(_ pixels: IndexedPixels) -> Data {
        var table = Data()
        for index in 0..<pixels.colorCount {
            table.append(contentsOf: [pixels.palette[index * 3 + 2], pixels.palette[index * 3 + 1], pixels.palette[index * 3], 0])
        }
        let packed = pixels.colorCount <= 16
        return file(width: pixels.width, height: pixels.height, bitsPerPixel: packed ? 4 : 8, compression: 0, colorCount: pixels.colorCount, table: table) { row, line in
            for x in 0..<pixels.width {
                let index = pixels.indices[row * pixels.width + x]
                if packed { line[x / 2] |= x.isMultiple(of: 2) ? index << 4 : index } else { line[x] = index }
            }
        }
    }

    private static func file(
        width: Int, height: Int, bitsPerPixel: Int, compression: UInt32, colorCount: Int, table: Data,
        fillRow: (Int, inout [UInt8]) -> Void
    ) -> Data {
        let rowBytes = (width * bitsPerPixel + 31) / 32 * 4
        let pixelOffset = 14 + 40 + table.count
        var data = Data(capacity: pixelOffset + rowBytes * height)
        data.append(contentsOf: [0x42, 0x4D])
        data.appendLittleEndian(UInt32(pixelOffset + rowBytes * height))
        data.appendLittleEndian(UInt32(0))
        data.appendLittleEndian(UInt32(pixelOffset))
        data.appendLittleEndian(UInt32(40))
        data.appendLittleEndian(Int32(width))
        data.appendLittleEndian(Int32(height))
        data.appendLittleEndian(UInt16(1))
        data.appendLittleEndian(UInt16(bitsPerPixel))
        data.appendLittleEndian(compression)
        data.appendLittleEndian(UInt32(rowBytes * height))
        data.appendLittleEndian(Int32(2_835)) // 72 dpi
        data.appendLittleEndian(Int32(2_835))
        data.appendLittleEndian(UInt32(colorCount))
        data.appendLittleEndian(UInt32(0))
        data.append(table)
        for row in stride(from: height - 1, through: 0, by: -1) {
            var line = [UInt8](repeating: 0, count: rowBytes)
            fillRow(row, &line)
            data.append(contentsOf: line)
        }
        return data
    }
}

private extension Data {
    mutating func appendLittleEndian<T: FixedWidthInteger>(_ value: T) {
        Swift.withUnsafeBytes(of: value.littleEndian) { append(contentsOf: $0) }
    }
}
