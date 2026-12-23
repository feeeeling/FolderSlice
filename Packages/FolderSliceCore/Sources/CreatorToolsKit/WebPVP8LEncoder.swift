import CoreGraphics
import Foundation

/// 纯原生 Swift 6 零外部依赖的 RFC 9649 `VP8L` WebP 离线图像编码器（Phase 3 F-21）。
/// macOS `ImageIO` 原生仅内置 WebP 解码器（`CGImageSource`）而未开放 `CGImageDestination` WebP 写出器；
/// 本编码器在无任何第三方 C 动态库依赖（完整满足 Hardened Runtime Library Validation 与 Snapshot E 洁净机）的前提下，
/// 提供带 Subtract-Green 通道去相关变换、2D LZ77 游程后向引用（左邻与上邻行匹配）、可选有损色阶量化（`quality < 0.99`）与 Canonical Huffman 编码的标准 `.webp` 生成能力。
public enum WebPVP8LEncoder {
    private struct LSBFirstBitWriter {
        var bytes: [UInt8] = []
        var accumulator: UInt64 = 0
        var bitCount: Int = 0

        mutating func write(_ value: Int, bits: Int) {
            guard bits > 0 else { return }
            let mask: UInt64 = (bits >= 64) ? UInt64.max : ((UInt64(1) << UInt64(bits)) - 1)
            accumulator |= (UInt64(bitPattern: Int64(value)) & mask) << UInt64(bitCount)
            bitCount += bits
            while bitCount >= 8 {
                bytes.append(UInt8(truncatingIfNeeded: accumulator & 0xFF))
                accumulator >>= 8
                bitCount -= 8
            }
        }

        mutating func finish() -> [UInt8] {
            if bitCount > 0 {
                bytes.append(UInt8(truncatingIfNeeded: accumulator & 0xFF))
                accumulator = 0
                bitCount = 0
            }
            return bytes
        }
    }

    // Compact 8-byte packed token (vs 40-byte enum with four 64-bit Ints) to keep high-MP peak RAM < 250MB:
    // - Bit 63 == 0: literal pixel UInt32 in bits 0..<32 (rPrime | g<<8 | bPrime<<16 | a<<24)
    // - Bit 63 == 1: backward reference with length in bits 8..<24 and planeDistanceCode in bits 0..<8
    private static let backwardRefFlag: UInt64 = 1 << 63

    /// 将 `CGImage` 编码为符合 RFC 9649 的 RIFF `WEBP` (`VP8L`) 二进制数据。
    /// - Parameters:
    ///   - cgImage: 源 `CGImage`（宽高上限 `16384 x 16384`）。
    ///   - quality: 质量系数 `0.0 ... 1.0`。`>= 0.99` 执行 100% 像素级无损编码；`< 0.99` 执行自适应低位色阶平滑量化以进一步提升 LZ77 与熵编码压缩比。
    public static func encode(_ cgImage: CGImage, quality: Double = 0.82) -> Data? {
        let width = cgImage.width
        let height = cgImage.height
        guard width >= 1, width <= 16_384, height >= 1, height <= 16_384 else {
            return nil
        }

        let pixelCount = width * height
        var packedPixels = [UInt32](repeating: 0, count: pixelCount)
        let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue

        let rendered: Bool = packedPixels.withUnsafeMutableBytes { ptr in
            guard let baseAddress = ptr.baseAddress,
                  let ctx = CGContext(
                      data: baseAddress,
                      width: width,
                      height: height,
                      bitsPerComponent: 8,
                      bytesPerRow: width * 4,
                      space: colorSpace,
                      bitmapInfo: bitmapInfo
                  )
            else {
                return false
            }
            ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        guard rendered else { return nil }

        // In-place unpremultiply alpha + 可选低位平滑量化 (quality < 0.99) + Subtract-Green 变换
        let clampedQuality = max(0.05, min(1.0, quality))
        let quantStep: Int = if clampedQuality >= 0.99 {
            1
        } else {
            // quality 0.80 -> step 4, quality 0.50 -> step 10, quality 0.10 -> step 18
            max(2, min(24, Int(((1.0 - clampedQuality) * 20.0).rounded())))
        }

        var hasNonOpaqueAlpha = false

        for i in 0 ..< pixelCount {
            let raw = UInt32(littleEndian: packedPixels[i])
            var r = Int(raw & 0xFF)
            var g = Int((raw >> 8) & 0xFF)
            var b = Int((raw >> 16) & 0xFF)
            let a = Int((raw >> 24) & 0xFF)

            if a == 0 {
                r = 0; g = 0; b = 0
                hasNonOpaqueAlpha = true
            } else if a < 255 {
                hasNonOpaqueAlpha = true
                r = min(255, (r * 255 + a / 2) / a)
                g = min(255, (g * 255 + a / 2) / a)
                b = min(255, (b * 255 + a / 2) / a)
            }

            if quantStep > 1 {
                r = quantizeChannel(r, step: quantStep)
                g = quantizeChannel(g, step: quantStep)
                b = quantizeChannel(b, step: quantStep)
            }

            // Subtract-Green Transform (RFC 9649 §4.2.3): R' = (R - G) & 0xFF, B' = (B - G) & 0xFF
            let rPrime = (r - g) & 0xFF
            let bPrime = (b - g) & 0xFF
            packedPixels[i] = UInt32(rPrime)
                | (UInt32(g) << 8)
                | (UInt32(bPrime) << 16)
                | (UInt32(a) << 24)
        }

        // 2D LZ77 Tokenization: planeCode 0 -> lut[0]=(0, 1) 上方相邻行像素; planeCode 1 -> lut[1]=(1, 0) 左侧相邻像素
        var tokens: [UInt64] = []
        tokens.reserveCapacity(pixelCount / 2)

        var gFreq = [Int](repeating: 0, count: 256 + 24)
        var rFreq = [Int](repeating: 0, count: 256)
        var bFreq = [Int](repeating: 0, count: 256)
        var aFreq = [Int](repeating: 0, count: 256)
        var dFreq = [Int](repeating: 0, count: 40)

        var idx = 0
        while idx < pixelCount {
            var bestLen = 0
            var bestPlaneCode = 1 // 1 -> left (1,0), 0 -> top (0,1)

            if idx >= 1 {
                let maxAllowed = min(4096, pixelCount - idx)
                var lenLeft = 0
                while lenLeft < maxAllowed && packedPixels[idx + lenLeft] == packedPixels[idx - 1 + lenLeft] {
                    lenLeft += 1
                }
                if lenLeft >= 2 {
                    bestLen = lenLeft
                    bestPlaneCode = 1
                }
            }

            if idx >= width {
                let maxAllowed = min(4096, pixelCount - idx)
                var lenTop = 0
                while lenTop < maxAllowed && packedPixels[idx + lenTop] == packedPixels[idx - width + lenTop] {
                    lenTop += 1
                }
                if lenTop > bestLen && lenTop >= 2 {
                    bestLen = lenTop
                    bestPlaneCode = 0
                }
            }

            if bestLen >= 2 {
                let (lenPrefix, _, _) = encodeLZ77PrefixValue(bestLen)
                gFreq[256 + lenPrefix] += 1
                dFreq[bestPlaneCode] += 1
                tokens.append(backwardRefFlag | (UInt64(bestLen) << 8) | UInt64(bestPlaneCode))
                idx += bestLen
            } else {
                let p = packedPixels[idx]
                let rp = Int(p & 0xFF)
                let gp = Int((p >> 8) & 0xFF)
                let bp = Int((p >> 16) & 0xFF)
                let ap = Int((p >> 24) & 0xFF)
                gFreq[gp] += 1
                rFreq[rp] += 1
                bFreq[bp] += 1
                aFreq[ap] += 1
                tokens.append(UInt64(p))
                idx += 1
            }
        }

        // Release raw pixel buffer before allocating output bitstream
        packedPixels.removeAll(keepingCapacity: false)

        if dFreq.allSatisfy({ $0 == 0 }) {
            dFreq[1] = 1
        }

        var bw = LSBFirstBitWriter()
        bw.bytes.reserveCapacity(min(pixelCount * 2, 65_536))

        // 1. VP8L 5-byte (40-bit) Header
        bw.write(0x2F, bits: 8)
        bw.write(width - 1, bits: 14)
        bw.write(height - 1, bits: 14)
        bw.write(hasNonOpaqueAlpha ? 1 : 0, bits: 1)
        bw.write(0, bits: 3) // version 0

        // 2. Subtract-Green Transform Header
        bw.write(1, bits: 1) // transform present = 1
        bw.write(2, bits: 2) // SUBTRACT_GREEN_TRANSFORM = 2
        bw.write(0, bits: 1) // next transform present = 0

        // 3. No Color Cache & Single Meta-Huffman Group
        bw.write(0, bits: 1) // use_color_cache = 0
        bw.write(0, bits: 1) // use_meta_huffman = 0

        // 4. Five Prefix Code Trees (Green+Len, Red, Blue, Alpha, Distance)
        let (gLen, gCode) = writePrefixCodeTree(&bw, frequencies: gFreq, alphabetSize: 280)
        let (rLen, rCode) = writePrefixCodeTree(&bw, frequencies: rFreq, alphabetSize: 256)
        let (bLen, bCode) = writePrefixCodeTree(&bw, frequencies: bFreq, alphabetSize: 256)
        let (aLen, aCode) = writePrefixCodeTree(&bw, frequencies: aFreq, alphabetSize: 256)
        let (dLen, dCode) = writePrefixCodeTree(&bw, frequencies: dFreq, alphabetSize: 40)

        // 5. Image Data Stream
        for packedToken in tokens {
            if (packedToken & backwardRefFlag) == 0 {
                let r = Int(packedToken & 0xFF)
                let g = Int((packedToken >> 8) & 0xFF)
                let b = Int((packedToken >> 16) & 0xFF)
                let a = Int((packedToken >> 24) & 0xFF)
                bw.write(gCode[g], bits: gLen[g])
                bw.write(rCode[r], bits: rLen[r])
                bw.write(bCode[b], bits: bLen[b])
                bw.write(aCode[a], bits: aLen[a])
            } else {
                let length = Int((packedToken >> 8) & 0xFFFF)
                let planeCode = Int(packedToken & 0xFF)
                let (lenPrefix, extraBits, extraVal) = encodeLZ77PrefixValue(length)
                let gSym = 256 + lenPrefix
                bw.write(gCode[gSym], bits: gLen[gSym])
                if extraBits > 0 {
                    bw.write(extraVal, bits: extraBits)
                }
                bw.write(dCode[planeCode], bits: dLen[planeCode])
            }
        }

        let vp8lPayload = bw.finish()
        let paddingByteCount = vp8lPayload.count % 2

        var riff = Data()
        riff.reserveCapacity(20 + vp8lPayload.count + paddingByteCount)
        riff.append(contentsOf: [0x52, 0x49, 0x46, 0x46]) // "RIFF"
        let riffChunkSize = UInt32(4 + 8 + vp8lPayload.count + paddingByteCount)
        withUnsafeBytes(of: riffChunkSize.littleEndian) { riff.append(contentsOf: $0) }
        riff.append(contentsOf: [0x57, 0x45, 0x42, 0x50]) // "WEBP"
        riff.append(contentsOf: [0x56, 0x50, 0x38, 0x4C]) // "VP8L"
        let vp8lChunkSize = UInt32(vp8lPayload.count)
        withUnsafeBytes(of: vp8lChunkSize.littleEndian) { riff.append(contentsOf: $0) }
        riff.append(contentsOf: vp8lPayload)
        if paddingByteCount == 1 {
            riff.append(0)
        }
        return riff
    }

    // MARK: - Private RFC 9649 Prefix & Huffman Helpers

    private static func quantizeChannel(_ value: Int, step: Int) -> Int {
        if value == 0 || value == 255 { return value }
        let rounded = ((value + step / 2) / step) * step
        return max(0, min(255, rounded))
    }

    static func encodeLZ77PrefixValue(_ value: Int) -> (prefixCode: Int, extraBits: Int, extraValue: Int) {
        let v = max(0, value - 1)
        if v < 4 {
            return (v, 0, 0)
        }
        let msb = Int.bitWidth - 1 - v.leadingZeroBitCount
        let extraBits = msb - 1
        let secondBit = (v >> extraBits) & 1
        let prefixCode = 2 * extraBits + secondBit + 2
        let base = (2 + secondBit) << extraBits
        return (prefixCode, extraBits, v - base)
    }

    private static func reverseBits(_ code: Int, length: Int) -> Int {
        guard length > 0 else { return 0 }
        var v = code
        var r = 0
        for _ in 0 ..< length {
            r = (r << 1) | (v & 1)
            v >>= 1
        }
        return r
    }

    private static func buildCanonicalReversedCodes(lengths: [Int]) -> [Int] {
        let maxLen = lengths.max() ?? 0
        guard maxLen > 0 else {
            return [Int](repeating: 0, count: lengths.count)
        }
        var blCount = [Int](repeating: 0, count: maxLen + 1)
        for l in lengths where l > 0 {
            blCount[l] += 1
        }
        var nextCode = [Int](repeating: 0, count: maxLen + 1)
        var code = 0
        for bits in 1 ... maxLen {
            code = (code + blCount[bits - 1]) << 1
            nextCode[bits] = code
        }
        var codes = [Int](repeating: 0, count: lengths.count)
        for symbol in 0 ..< lengths.count {
            let len = lengths[symbol]
            if len > 0 {
                codes[symbol] = reverseBits(nextCode[len], length: len)
                nextCode[len] += 1
            }
        }
        return codes
    }

    private static func computeLengthLimitedCodeLengths(
        frequencies: [Int],
        maxBits: Int = 15
    ) -> [Int] {
        var adjustedFreqs = frequencies
        var active = adjustedFreqs.enumerated().filter { $0.element > 0 }
        if active.isEmpty {
            adjustedFreqs[0] = 1
            active = [(0, 1)]
        }
        if active.count == 1 {
            // 若进入 Normal Prefix Tree 分支，确保至少 2 个有效叶节点以满足完整二叉树 Kraft 恒等式 (0.5 + 0.5 == 1.0)
            let dummyIdx = (active[0].offset == 0) ? 1 : 0
            adjustedFreqs[dummyIdx] = 1
            active = adjustedFreqs.enumerated().filter { $0.element > 0 }
        }

        struct TreeNode {
            let weight: Int
            let symbol: Int
            let left: Int
            let right: Int
        }

        var shift = 0
        while true {
            let safeShift = min(shift, Int.bitWidth - 2)
            var nodes: [TreeNode] = active.map { idx, freq in
                TreeNode(weight: max(1, freq >> safeShift), symbol: idx, left: -1, right: -1)
            }
            var open = Array(0 ..< nodes.count)
            while open.count > 1 {
                open.sort { lhs, rhs in
                    if nodes[lhs].weight != nodes[rhs].weight {
                        return nodes[lhs].weight < nodes[rhs].weight
                    }
                    return lhs < rhs
                }
                let first = open.removeFirst()
                let second = open.removeFirst()
                let merged = TreeNode(
                    weight: nodes[first].weight + nodes[second].weight,
                    symbol: -1,
                    left: first,
                    right: second
                )
                nodes.append(merged)
                open.append(nodes.count - 1)
            }

            var depths = [Int](repeating: 0, count: adjustedFreqs.count)
            var maxDepth = 0
            func traverse(_ nodeIdx: Int, depth: Int) {
                let n = nodes[nodeIdx]
                if n.symbol >= 0 {
                    depths[n.symbol] = depth
                    if depth > maxDepth { maxDepth = depth }
                } else {
                    traverse(n.left, depth: depth + 1)
                    traverse(n.right, depth: depth + 1)
                }
            }
            traverse(open[0], depth: 0)
            if maxDepth <= maxBits {
                return depths
            }
            shift += 1
        }
    }

    private static func writePrefixCodeTree(
        _ bw: inout LSBFirstBitWriter,
        frequencies: [Int],
        alphabetSize: Int
    ) -> (lengths: [Int], codes: [Int]) {
        let activeSymbols = frequencies.enumerated().filter { $0.element > 0 }.map(\.offset)

        // 1. Simple Prefix Code (1 or 2 symbols within 0..<256)
        if activeSymbols.isEmpty {
            bw.write(1, bits: 1) // is_simple = 1
            bw.write(0, bits: 1) // num_symbols - 1 = 0
            bw.write(0, bits: 1) // is_first_8bits = 0
            bw.write(0, bits: 1) // symbol 0
            return ([Int](repeating: 0, count: alphabetSize), [Int](repeating: 0, count: alphabetSize))
        }
        if activeSymbols.count == 1 && activeSymbols[0] < 256 {
            let sym = activeSymbols[0]
            bw.write(1, bits: 1) // is_simple = 1
            bw.write(0, bits: 1) // 1 symbol (0 bits per occurrence in stream!)
            bw.write(1, bits: 1) // 8-bit symbol
            bw.write(sym, bits: 8)
            return ([Int](repeating: 0, count: alphabetSize), [Int](repeating: 0, count: alphabetSize))
        }
        if activeSymbols.count == 2 && activeSymbols[0] < 256 && activeSymbols[1] < 256 {
            let ordered = activeSymbols.sorted { lhs, rhs in
                if frequencies[lhs] != frequencies[rhs] {
                    return frequencies[lhs] > frequencies[rhs]
                }
                return lhs < rhs
            }
            bw.write(1, bits: 1) // is_simple = 1
            bw.write(1, bits: 1) // 2 symbols
            bw.write(1, bits: 1) // first is 8-bit
            bw.write(ordered[0], bits: 8)
            bw.write(ordered[1], bits: 8)
            var lengths = [Int](repeating: 0, count: alphabetSize)
            var codes = [Int](repeating: 0, count: alphabetSize)
            lengths[ordered[0]] = 1; codes[ordered[0]] = 0
            lengths[ordered[1]] = 1; codes[ordered[1]] = 1
            return (lengths, codes)
        }

        // 2. Normal Prefix Code (RFC 9649 §5.2.2)
        let lengths = computeLengthLimitedCodeLengths(frequencies: frequencies, maxBits: 15)
        let codes = buildCanonicalReversedCodes(lengths: lengths)

        bw.write(0, bits: 1) // is_simple = 0
        // 16 literal code-length meta-symbols (0...15), each assigned fixed length 4 -> exact Kraft sum 16 * 2^-4 = 1.0
        let codeLengthOrder = [17, 18, 0, 1, 2, 3, 4, 5, 16, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15]
        bw.write(19 - 4, bits: 4)
        var metaLengths = [Int](repeating: 0, count: 19)
        for s in 0 ... 15 {
            metaLengths[s] = 4
        }
        for sym in codeLengthOrder {
            bw.write(metaLengths[sym], bits: 3)
        }
        let metaCodes = buildCanonicalReversedCodes(lengths: metaLengths)

        bw.write(0, bits: 1) // use_max_symbol = 0 (emit all alphabetSize symbol lengths)
        for sym in 0 ..< alphabetSize {
            let len = lengths[sym]
            bw.write(metaCodes[len], bits: metaLengths[len])
        }
        return (lengths, codes)
    }
}
