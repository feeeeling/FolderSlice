@preconcurrency import AVFoundation
import CoreGraphics
import CoreImage
import CoreMedia
import Foundation
import ImageIO
import os
import StorageSettingsKit
import UniformTypeIdentifiers
@preconcurrency import Vision

public enum ExportImageFormat: String, Sendable, Codable, CaseIterable {
    case jpeg
    case png
    case heic
    case webp

    public var fileExtension: String {
        switch self {
        case .jpeg: "jpg"
        case .png: "png"
        case .heic: "heic"
        case .webp: "webp"
        }
    }

    public var utTypeIdentifier: String {
        switch self {
        case .jpeg: UTType.jpeg.identifier
        case .png: UTType.png.identifier
        case .heic: UTType.heic.identifier
        case .webp: UTType.webP.identifier
        }
    }
}

public struct ImageTransformOptions: Sendable, Codable, Equatable {
    public var format: ExportImageFormat?
    public var quality: Double
    public var maxPixelDimension: Int?
    public var stripMetadata: Bool
    public var outputDirectory: URL?
    public var filenameSuffix: String?

    public init(
        format: ExportImageFormat? = nil,
        quality: Double = 0.82,
        maxPixelDimension: Int? = nil,
        stripMetadata: Bool = false,
        outputDirectory: URL? = nil,
        filenameSuffix: String? = nil
    ) {
        self.format = format
        self.quality = max(0.05, min(1.0, quality))
        self.maxPixelDimension = maxPixelDimension.map { max(32, $0) }
        self.stripMetadata = stripMetadata
        self.outputDirectory = outputDirectory
        self.filenameSuffix = filenameSuffix
    }
}

public enum MediaExportPreset: String, Sendable, Codable, CaseIterable {
    case audioM4A
    case videoHEVC720p
    case videoH2641080p
    case animatedGIF
}

public struct MediaMetadataSummary: Sendable, Codable, Equatable {
    public let fileName: String
    public let fileSizeBytes: Int64
    public let durationSeconds: Double
    public let pixelWidth: Int?
    public let pixelHeight: Int?
    public let nominalFrameRate: Double?
    public let videoCodec: String?
    public let audioCodec: String?
    public let audioSampleRateHz: Double?
    public let audioChannelCount: Int?
    public let estimatedBitrateBps: Double?

    public init(
        fileName: String,
        fileSizeBytes: Int64,
        durationSeconds: Double,
        pixelWidth: Int?,
        pixelHeight: Int?,
        nominalFrameRate: Double?,
        videoCodec: String?,
        audioCodec: String?,
        audioSampleRateHz: Double?,
        audioChannelCount: Int?,
        estimatedBitrateBps: Double?
    ) {
        self.fileName = fileName
        self.fileSizeBytes = fileSizeBytes
        self.durationSeconds = durationSeconds
        self.pixelWidth = pixelWidth
        self.pixelHeight = pixelHeight
        self.nominalFrameRate = nominalFrameRate
        self.videoCodec = videoCodec
        self.audioCodec = audioCodec
        self.audioSampleRateHz = audioSampleRateHz
        self.audioChannelCount = audioChannelCount
        self.estimatedBitrateBps = estimatedBitrateBps
    }

    public var formattedSummaryCard: String {
        var lines: [String] = []
        lines.append("\(L10n.tr("文件", "File")): \(fileName)")
        lines.append("\(L10n.tr("大小", "Size")): \(ByteCountFormatter.string(fromByteCount: fileSizeBytes, countStyle: .file))")
        lines.append(String(format: "%@: %.2f s", L10n.tr("时长", "Duration"), durationSeconds))

        if let w = pixelWidth, let h = pixelHeight {
            var videoLine = "\(L10n.tr("视频", "Video")): \(w)×\(h)"
            if let fps = nominalFrameRate, fps > 0 {
                videoLine += String(format: " @ %.2f fps", fps)
            }
            if let vc = videoCodec, !vc.isEmpty {
                videoLine += " (\(vc))"
            }
            lines.append(videoLine)
        }

        if let ac = audioCodec {
            var audioLine = "\(L10n.tr("音频", "Audio")): \(ac)"
            if let sr = audioSampleRateHz, sr > 0 {
                audioLine += String(format: " · %.1f kHz", sr / 1000.0)
            }
            if let ch = audioChannelCount, ch > 0 {
                audioLine += " · \(ch) ch"
            }
            lines.append(audioLine)
        }

        if let br = estimatedBitrateBps, br > 0 {
            if br >= 1_000_000 {
                lines.append(String(format: "%@: %.2f Mbps", L10n.tr("估算码率", "Bitrate"), br / 1_000_000.0))
            } else {
                lines.append(String(format: "%@: %.0f kbps", L10n.tr("估算码率", "Bitrate"), br / 1000.0))
            }
        }
        return lines.joined(separator: "\n")
    }
}

public enum CreatorToolTask: Sendable, Equatable {
    case compressImages(urls: [URL], format: ExportImageFormat, quality: Double)
    case transformImages(urls: [URL], options: ImageTransformOptions)
    case materializeImageData(
        imageData: Data,
        destinationDirectory: URL,
        baseFileName: String,
        format: ExportImageFormat,
        quality: Double
    )
    case recognizeTextOCR(imageURL: URL, languages: [String])
    case transcodeMedia(url: URL, preset: MediaExportPreset)
    case inspectMediaMetadata(url: URL)
}

public struct CreatorToolResult: Sendable, Equatable {
    public let producedURLs: [URL]
    public let extractedText: String?
    public let durationMilliseconds: Int
    public let mediaMetadata: MediaMetadataSummary?

    public init(
        producedURLs: [URL],
        extractedText: String?,
        durationMilliseconds: Int,
        mediaMetadata: MediaMetadataSummary? = nil
    ) {
        self.producedURLs = producedURLs
        self.extractedText = extractedText
        self.durationMilliseconds = durationMilliseconds
        self.mediaMetadata = mediaMetadata
    }
}

public enum CreatorToolError: Error, Sendable, Equatable {
    case unsupportedInputFormat(URL)
    case exportSessionFailed(String)
    case ocrRecognitionEmpty
    case cancelled
}

public protocol CreatorToolsExecuting: Sendable {
    func execute(
        _ task: CreatorToolTask,
        progress: @Sendable (Double) -> Void
    ) async throws -> CreatorToolResult
}

private final class CancellableExportSessionBox: @unchecked Sendable {
    private let lock = OSAllocatedUnfairLock<AVAssetExportSession?>(uncheckedState: nil)

    init(_ session: AVAssetExportSession) {
        lock.withLockUnchecked { $0 = session }
    }

    var currentProgress: Double {
        lock.withLockUnchecked { Double($0?.progress ?? 0) }
    }

    func cancel() {
        lock.withLockUnchecked { $0?.cancelExport() }
    }

    func clear() {
        lock.withLockUnchecked { $0 = nil }
    }
}

/// Phase 3 F-21：100% 本地离线创作者工具执行器（零外发网络请求、按需懒加载、短期作用域自动释放缓冲池、支持取消与零覆盖安全落盘）。
public actor CreatorToolsExecutor: CreatorToolsExecuting {
    private let logger = Logger(subsystem: "com.folderslice.app", category: "CreatorToolsKit")
    private var activeExportBoxes: [UUID: CancellableExportSessionBox] = [:]

    public init() {}

    public func cancelAllActiveExports() {
        let boxes = Array(activeExportBoxes.values)
        activeExportBoxes.removeAll()
        for box in boxes {
            box.cancel()
        }
    }

    public func execute(
        _ task: CreatorToolTask,
        progress: @Sendable (Double) -> Void
    ) async throws -> CreatorToolResult {
        do {
            try Task.checkCancellation()
            let start = ContinuousClock.now
            progress(0.0)

            switch task {
            case .recognizeTextOCR(let imageURL, let languages):
                let text = try Self.performLocalOCR(imageURL: imageURL, languages: languages)
                try Task.checkCancellation()
                progress(1.0)
                return CreatorToolResult(
                    producedURLs: [],
                    extractedText: text,
                    durationMilliseconds: Self.elapsedMilliseconds(since: start)
                )

            case .compressImages(let urls, let format, let quality):
                let options = ImageTransformOptions(
                    format: format,
                    quality: quality,
                    maxPixelDimension: nil,
                    stripMetadata: false
                )
                let produced = try Self.performBatchImageTransform(
                    urls: urls,
                    options: options,
                    progress: progress
                )
                progress(1.0)
                return CreatorToolResult(
                    producedURLs: produced,
                    extractedText: nil,
                    durationMilliseconds: Self.elapsedMilliseconds(since: start)
                )

            case .transformImages(let urls, let options):
                let produced = try Self.performBatchImageTransform(
                    urls: urls,
                    options: options,
                    progress: progress
                )
                progress(1.0)
                return CreatorToolResult(
                    producedURLs: produced,
                    extractedText: nil,
                    durationMilliseconds: Self.elapsedMilliseconds(since: start)
                )

            case .materializeImageData(let imageData, let destinationDirectory, let baseFileName, let format, let quality):
                let outputURL = try autoreleasepool {
                    try Self.performMaterializeImageData(
                        imageData: imageData,
                        destinationDirectory: destinationDirectory,
                        baseFileName: baseFileName,
                        format: format,
                        quality: quality
                    )
                }
                progress(1.0)
                return CreatorToolResult(
                    producedURLs: [outputURL],
                    extractedText: nil,
                    durationMilliseconds: Self.elapsedMilliseconds(since: start)
                )

            case .inspectMediaMetadata(let url):
                let metadata = try await Self.extractMediaMetadata(from: url)
                try Task.checkCancellation()
                progress(1.0)
                return CreatorToolResult(
                    producedURLs: [],
                    extractedText: metadata.formattedSummaryCard,
                    durationMilliseconds: Self.elapsedMilliseconds(since: start),
                    mediaMetadata: metadata
                )

            case .transcodeMedia(let url, let preset):
                let outputURL = try await performMediaTranscode(
                    sourceURL: url,
                    preset: preset,
                    progress: progress
                )
                progress(1.0)
                return CreatorToolResult(
                    producedURLs: [outputURL],
                    extractedText: nil,
                    durationMilliseconds: Self.elapsedMilliseconds(since: start)
                )
            }
        } catch is CancellationError {
            throw CreatorToolError.cancelled
        } catch let toolErr as CreatorToolError {
            if Task.isCancelled {
                throw CreatorToolError.cancelled
            }
            throw toolErr
        } catch {
            if Task.isCancelled {
                throw CreatorToolError.cancelled
            }
            throw CreatorToolError.exportSessionFailed(error.localizedDescription)
        }
    }

    // MARK: - 1. Local Batch Image Compression & Format Conversion (ImageIO / CoreImage / VP8L WebP)

    private static func performBatchImageTransform(
        urls: [URL],
        options: ImageTransformOptions,
        progress: @Sendable (Double) -> Void
    ) throws -> [URL] {
        guard !urls.isEmpty else {
            throw CreatorToolError.exportSessionFailed("No input images provided")
        }

        var producedURLs: [URL] = []
        producedURLs.reserveCapacity(urls.count)
        let total = Double(urls.count)

        for (index, rawURL) in urls.enumerated() {
            try Task.checkCancellation()
            let sourceURL = rawURL.standardizedFileURL
            guard FileManager.default.fileExists(atPath: sourceURL.path) else {
                throw CreatorToolError.unsupportedInputFormat(sourceURL)
            }

            // 使用 autoreleasepool + kCGImageSourceShouldCache: false 严格限制单张高分辨率图片内存峰值，完成后立即回收
            let outputURL: URL = try autoreleasepool {
                try convertSingleImage(sourceURL: sourceURL, options: options)
            }
            producedURLs.append(outputURL)
            progress(min(0.99, Double(index + 1) / total))
        }

        return producedURLs
    }

    private static func convertSingleImage(
        sourceURL: URL,
        options: ImageTransformOptions
    ) throws -> URL {
        let sourceOpts: [CFString: Any] = [kCGImageSourceShouldCache: false]
        guard let imageSource = CGImageSourceCreateWithURL(sourceURL as CFURL, sourceOpts as CFDictionary),
              CGImageSourceGetCount(imageSource) > 0
        else {
            throw CreatorToolError.unsupportedInputFormat(sourceURL)
        }

        let rawProps = (CGImageSourceCopyPropertiesAtIndex(imageSource, 0, sourceOpts as CFDictionary) as? [CFString: Any]) ?? [:]
        let srcWidth = (rawProps[kCGImagePropertyPixelWidth] as? Int) ?? 0
        let srcHeight = (rawProps[kCGImagePropertyPixelHeight] as? Int) ?? 0
        let naturalMaxEdge = max(srcWidth, srcHeight)

        let resolvedFormat = options.format ?? inferPreferredFormat(for: sourceURL, sourceUTI: CGImageSourceGetType(imageSource) as String?)

        // 统一使用 CreateThumbnailWithTransform 将 EXIF 方向旋转烘焙进正向像素；
        // 若指定了 maxPixelDimension（且原图大于该上限），同步完成高质量等比降采样，绝不放大原本更小的图片
        let targetMaxEdge: Int? = if let cap = options.maxPixelDimension, naturalMaxEdge > cap {
            cap
        } else if naturalMaxEdge > 0 {
            naturalMaxEdge
        } else {
            options.maxPixelDimension
        }

        let cgImage: CGImage
        if let maxEdge = targetMaxEdge, maxEdge > 0 {
            let thumbOpts: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceShouldCacheImmediately: false,
                kCGImageSourceShouldCache: false,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: maxEdge,
            ]
            if let transformed = CGImageSourceCreateThumbnailAtIndex(imageSource, 0, thumbOpts as CFDictionary) {
                cgImage = transformed
            } else if let fallback = CGImageSourceCreateImageAtIndex(imageSource, 0, sourceOpts as CFDictionary) {
                cgImage = fallback
            } else {
                throw CreatorToolError.unsupportedInputFormat(sourceURL)
            }
        } else if let direct = CGImageSourceCreateImageAtIndex(imageSource, 0, sourceOpts as CFDictionary) {
            cgImage = direct
        } else {
            throw CreatorToolError.unsupportedInputFormat(sourceURL)
        }

        let parentDir = (options.outputDirectory ?? sourceURL.deletingLastPathComponent()).standardizedFileURL
        try FileManager.default.createDirectory(at: parentDir, withIntermediateDirectories: true)

        let defaultSuffix: String = if let custom = options.filenameSuffix, !custom.isEmpty {
            custom
        } else if options.stripMetadata {
            "_clean"
        } else if let maxDim = options.maxPixelDimension {
            "_\(maxDim)px"
        } else if resolvedFormat.fileExtension != sourceURL.pathExtension.lowercased() {
            ""
        } else {
            "_compressed"
        }

        let finalURL = makeNonConflictingOutputURL(
            for: sourceURL,
            in: parentDir,
            suffix: defaultSuffix,
            newExtension: resolvedFormat.fileExtension
        )
        let tempURL = parentDir.appendingPathComponent(".\(UUID().uuidString).part.\(resolvedFormat.fileExtension)")
        defer {
            try? FileManager.default.removeItem(at: tempURL)
        }

        switch resolvedFormat {
        case .webp:
            guard let webpData = WebPVP8LEncoder.encode(cgImage, quality: options.quality) else {
                throw CreatorToolError.exportSessionFailed("WebP VP8L encoding failed for \(sourceURL.lastPathComponent)")
            }
            try webpData.write(to: tempURL, options: .atomic)

        case .jpeg, .png, .heic:
            var destProps: [CFString: Any] = [:]
            if !options.stripMetadata {
                var preserved = rawProps
                // 方向已通过 CreateThumbnailWithTransform 烘焙为正向，重置方向标签为 1 防止双重旋转
                preserved[kCGImagePropertyOrientation] = 1
                if var tiff = preserved[kCGImagePropertyTIFFDictionary] as? [CFString: Any] {
                    tiff[kCGImagePropertyTIFFOrientation] = 1
                    preserved[kCGImagePropertyTIFFDictionary] = tiff
                }
                destProps = preserved
            } else {
                // 显式剥离 EXIF / GPS / TIFF / IPTC 拍摄设备与地理位置隐私字典，并禁止合并源元数据
                destProps = [
                    kCGImagePropertyOrientation: 1,
                    kCGImageDestinationMergeMetadata: false,
                ]
            }

            if resolvedFormat == .jpeg || resolvedFormat == .heic {
                destProps[kCGImageDestinationLossyCompressionQuality] = options.quality
            }

            // JPEG 不支持透明通道，若原图含透明像素则铺设白色背景合成，防止透明区域变黑
            let imageToWrite: CGImage = if resolvedFormat == .jpeg {
                flattenOntoWhiteIfTransparent(cgImage) ?? cgImage
            } else {
                cgImage
            }

            guard let destination = CGImageDestinationCreateWithURL(
                tempURL as CFURL,
                resolvedFormat.utTypeIdentifier as CFString,
                1,
                nil
            ) else {
                throw CreatorToolError.exportSessionFailed("ImageIO destination unavailable for \(resolvedFormat.rawValue)")
            }
            CGImageDestinationAddImage(destination, imageToWrite, destProps as CFDictionary)
            guard CGImageDestinationFinalize(destination) else {
                throw CreatorToolError.exportSessionFailed("Failed finalizing \(resolvedFormat.rawValue) image")
            }
        }

        try FileManager.default.moveItem(at: tempURL, to: finalURL)
        return finalURL
    }

    /// Phase 5 F-30：将剪贴板内存位图数据（PNG / TIFF / JPEG / HEIC / WebP 等）100% 离线编码并无冲突原子落盘为独立图片文件。
    private static func performMaterializeImageData(
        imageData: Data,
        destinationDirectory: URL,
        baseFileName: String,
        format: ExportImageFormat,
        quality: Double
    ) throws -> URL {
        try Task.checkCancellation()
        let standardizedDir = destinationDirectory.standardizedFileURL
        guard !imageData.isEmpty else {
            throw CreatorToolError.exportSessionFailed("Clipboard image data is empty")
        }

        let fileManager = FileManager()
        var isDir: ObjCBool = false
        guard fileManager.fileExists(atPath: standardizedDir.path, isDirectory: &isDir),
              isDir.boolValue,
              fileManager.isWritableFile(atPath: standardizedDir.path)
        else {
            throw CreatorToolError.exportSessionFailed("Destination directory is not writable: \(standardizedDir.lastPathComponent)")
        }

        let sourceOpts: [CFString: Any] = [kCGImageSourceShouldCache: false]
        guard let imageSource = CGImageSourceCreateWithData(imageData as CFData, sourceOpts as CFDictionary),
              CGImageSourceGetCount(imageSource) > 0
        else {
            throw CreatorToolError.unsupportedInputFormat(standardizedDir.appendingPathComponent(baseFileName))
        }

        let rawProps = (CGImageSourceCopyPropertiesAtIndex(imageSource, 0, sourceOpts as CFDictionary) as? [CFString: Any]) ?? [:]
        let srcWidth = (rawProps[kCGImagePropertyPixelWidth] as? Int) ?? 0
        let srcHeight = (rawProps[kCGImagePropertyPixelHeight] as? Int) ?? 0
        let naturalMaxEdge = max(srcWidth, srcHeight)

        let cgImage: CGImage
        if naturalMaxEdge > 0 {
            let thumbOpts: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceShouldCacheImmediately: false,
                kCGImageSourceShouldCache: false,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: naturalMaxEdge,
            ]
            if let oriented = CGImageSourceCreateThumbnailAtIndex(imageSource, 0, thumbOpts as CFDictionary) {
                cgImage = oriented
            } else if let fallback = CGImageSourceCreateImageAtIndex(imageSource, 0, sourceOpts as CFDictionary) {
                cgImage = fallback
            } else {
                throw CreatorToolError.unsupportedInputFormat(standardizedDir.appendingPathComponent(baseFileName))
            }
        } else if let direct = CGImageSourceCreateImageAtIndex(imageSource, 0, sourceOpts as CFDictionary) {
            cgImage = direct
        } else {
            throw CreatorToolError.unsupportedInputFormat(standardizedDir.appendingPathComponent(baseFileName))
        }

        let sanitizedStem = sanitizeScratchpadBaseFileName(baseFileName)
        let ext = format.fileExtension
        let finalURL = makeNonCollidingDirectFileURL(
            in: standardizedDir,
            baseStem: sanitizedStem,
            fileExtension: ext,
            fileManager: fileManager
        )
        let tempURL = standardizedDir.appendingPathComponent(".\(UUID().uuidString).part.\(ext)")
        defer {
            try? fileManager.removeItem(at: tempURL)
        }

        let clampedQuality = max(0.05, min(1.0, quality))
        switch format {
        case .webp:
            guard let webpData = WebPVP8LEncoder.encode(cgImage, quality: clampedQuality) else {
                throw CreatorToolError.exportSessionFailed("WebP VP8L encoding failed for clipboard image")
            }
            try webpData.write(to: tempURL, options: .atomic)

        case .jpeg, .png, .heic:
            var destProps: [CFString: Any] = [
                kCGImagePropertyOrientation: 1,
                kCGImageDestinationMergeMetadata: false,
            ]
            if format == .jpeg || format == .heic {
                destProps[kCGImageDestinationLossyCompressionQuality] = clampedQuality
            }
            let imageToWrite: CGImage = (format == .jpeg)
                ? (flattenOntoWhiteIfTransparent(cgImage) ?? cgImage)
                : cgImage
            guard let destination = CGImageDestinationCreateWithURL(
                tempURL as CFURL,
                format.utTypeIdentifier as CFString,
                1,
                nil
            ) else {
                throw CreatorToolError.exportSessionFailed("ImageIO destination unavailable for \(format.rawValue)")
            }
            CGImageDestinationAddImage(destination, imageToWrite, destProps as CFDictionary)
            guard CGImageDestinationFinalize(destination) else {
                throw CreatorToolError.exportSessionFailed("Failed finalizing clipboard \(format.rawValue) image")
            }
        }

        try Task.checkCancellation()
        try fileManager.moveItem(at: tempURL, to: finalURL)
        return finalURL.standardizedFileURL
    }

    private static func sanitizeScratchpadBaseFileName(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "/", with: "-")
            .replacingOccurrences(of: ":", with: "-")
        if trimmed.isEmpty || trimmed == "." || trimmed == ".." {
            return "Clipboard"
        }
        return trimmed
    }

    private static func makeNonCollidingDirectFileURL(
        in directory: URL,
        baseStem: String,
        fileExtension: String,
        fileManager: FileManager
    ) -> URL {
        let cleanExt = fileExtension.trimmingCharacters(in: CharacterSet(charactersIn: ".")).lowercased()
        let firstName = cleanExt.isEmpty ? baseStem : "\(baseStem).\(cleanExt)"
        let firstURL = directory.appendingPathComponent(firstName)
        if !fileManager.fileExists(atPath: firstURL.path) {
            return firstURL
        }
        var counter = 2
        while counter < 10_000 {
            let candidateName = cleanExt.isEmpty ? "\(baseStem) (\(counter))" : "\(baseStem) (\(counter)).\(cleanExt)"
            let candidateURL = directory.appendingPathComponent(candidateName)
            if !fileManager.fileExists(atPath: candidateURL.path) {
                return candidateURL
            }
            counter += 1
        }
        return directory.appendingPathComponent("\(baseStem)_\(UUID().uuidString.prefix(6)).\(cleanExt)")
    }

    private static func inferPreferredFormat(for url: URL, sourceUTI: String?) -> ExportImageFormat {
        let ext = url.pathExtension.lowercased()
        switch ext {
        case "png": return .png
        case "heic", "heif": return .heic
        case "webp": return .webp
        case "jpg", "jpeg": return .jpeg
        default:
            if let sourceUTI, let ut = UTType(sourceUTI) {
                if ut.conforms(to: .png) { return .png }
                if ut.conforms(to: .heic) { return .heic }
                if ut.conforms(to: .webP) { return .webp }
            }
            return .jpeg
        }
    }

    private static func flattenOntoWhiteIfTransparent(_ image: CGImage) -> CGImage? {
        let alpha = image.alphaInfo
        let hasAlpha = (alpha != .none && alpha != .noneSkipLast && alpha != .noneSkipFirst)
        guard hasAlpha else { return image }

        let w = image.width
        let h = image.height
        let cs = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(
            data: nil,
            width: w,
            height: h,
            bitsPerComponent: 8,
            bytesPerRow: w * 4,
            space: cs,
            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        ) else {
            return nil
        }
        ctx.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        return ctx.makeImage()
    }

    // MARK: - 2. Local Offline Vision Text OCR (VNRecognizeTextRequest)

    private static func performLocalOCR(imageURL: URL, languages: [String]) throws -> String {
        let standardized = imageURL.standardizedFileURL
        let sourceOpts: [CFString: Any] = [kCGImageSourceShouldCache: false]
        guard FileManager.default.fileExists(atPath: standardized.path),
              let imageSource = CGImageSourceCreateWithURL(standardized as CFURL, sourceOpts as CFDictionary),
              let cgImage = CGImageSourceCreateImageAtIndex(imageSource, 0, sourceOpts as CFDictionary)
        else {
            throw CreatorToolError.unsupportedInputFormat(imageURL)
        }

        return try autoreleasepool {
            let props = CGImageSourceCopyPropertiesAtIndex(imageSource, 0, sourceOpts as CFDictionary) as? [CFString: Any]
            let rawOrient = (props?[kCGImagePropertyOrientation] as? UInt32) ?? 1
            let cgOrientation = CGImagePropertyOrientation(rawValue: rawOrient) ?? .up

            let request = VNRecognizeTextRequest()
            request.recognitionLevel = .accurate
            request.usesLanguageCorrection = true
            if languages.isEmpty {
                request.automaticallyDetectsLanguage = true
                request.recognitionLanguages = ["zh-Hans", "zh-Hant", "en-US", "ja-JP", "ko-KR"]
            } else {
                request.recognitionLanguages = languages
            }

            let handler = VNImageRequestHandler(cgImage: cgImage, orientation: cgOrientation, options: [:])
            do {
                try handler.perform([request])
            } catch {
                throw CreatorToolError.exportSessionFailed("Vision OCR failed: \(error.localizedDescription)")
            }

            let observations = request.results ?? []
            // Vision 归一化坐标原点位于左下角：按 midY 从上到下排序，同一水平行内按 minX 从左到右排列
            let sorted = observations.sorted { lhs, rhs in
                let dy = abs(lhs.boundingBox.midY - rhs.boundingBox.midY)
                let avgHeight = max(0.012, (lhs.boundingBox.height + rhs.boundingBox.height) * 0.45)
                if dy <= avgHeight {
                    return lhs.boundingBox.minX < rhs.boundingBox.minX
                }
                return lhs.boundingBox.midY > rhs.boundingBox.midY
            }

            let lines = sorted
                .compactMap { $0.topCandidates(1).first?.string.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }

            guard !lines.isEmpty else {
                throw CreatorToolError.ocrRecognitionEmpty
            }
            return lines.joined(separator: "\n")
        }
    }

    // MARK: - 3. Local Offline Audio/Video Metadata & Transcoding (AVFoundation)

    public static func extractMediaMetadata(from rawURL: URL) async throws -> MediaMetadataSummary {
        let sourceURL = rawURL.standardizedFileURL
        guard FileManager.default.fileExists(atPath: sourceURL.path) else {
            throw CreatorToolError.unsupportedInputFormat(rawURL)
        }

        let asset = AVURLAsset(url: sourceURL, options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
        let tracks: [AVAssetTrack]
        let duration: CMTime
        do {
            (tracks, duration) = try await asset.load(.tracks, .duration)
        } catch {
            throw CreatorToolError.unsupportedInputFormat(rawURL)
        }

        let videoTracks = tracks.filter { $0.mediaType == .video }
        let audioTracks = tracks.filter { $0.mediaType == .audio }
        guard !videoTracks.isEmpty || !audioTracks.isEmpty else {
            throw CreatorToolError.unsupportedInputFormat(rawURL)
        }

        let fileSize = Int64((try? sourceURL.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
        let durationSec = duration.isNumeric ? max(0, CMTimeGetSeconds(duration)) : 0

        var pixelW: Int?
        var pixelH: Int?
        var fps: Double?
        var vCodec: String?
        var totalEstimatedRate: Double = 0

        if let vTrack = videoTracks.first {
            let (natSize, prefTransform, nomFPS, estRate, formats) = try await vTrack.load(
                .naturalSize,
                .preferredTransform,
                .nominalFrameRate,
                .estimatedDataRate,
                .formatDescriptions
            )
            let transformedSize = natSize.applying(prefTransform)
            pixelW = Int(abs(transformedSize.width).rounded())
            pixelH = Int(abs(transformedSize.height).rounded())
            if nomFPS > 0 {
                fps = Double(nomFPS)
            }
            if estRate > 0 {
                totalEstimatedRate += Double(estRate)
            }
            if let firstFmt = formats.first {
                vCodec = fourCCString(CMFormatDescriptionGetMediaSubType(firstFmt))
            }
        }

        var aCodec: String?
        var sampleRate: Double?
        var channels: Int?

        if let aTrack = audioTracks.first {
            let (estRate, formats) = try await aTrack.load(.estimatedDataRate, .formatDescriptions)
            if estRate > 0 {
                totalEstimatedRate += Double(estRate)
            }
            if let firstFmt = formats.first {
                aCodec = fourCCString(CMFormatDescriptionGetMediaSubType(firstFmt))
                if let asbdPtr = CMAudioFormatDescriptionGetStreamBasicDescription(firstFmt) {
                    sampleRate = asbdPtr.pointee.mSampleRate
                    channels = Int(asbdPtr.pointee.mChannelsPerFrame)
                }
            }
        }

        if totalEstimatedRate <= 0 && durationSec > 0.05 && fileSize > 0 {
            totalEstimatedRate = (Double(fileSize) * 8.0) / durationSec
        }

        return MediaMetadataSummary(
            fileName: sourceURL.lastPathComponent,
            fileSizeBytes: fileSize,
            durationSeconds: durationSec,
            pixelWidth: pixelW,
            pixelHeight: pixelH,
            nominalFrameRate: fps,
            videoCodec: vCodec,
            audioCodec: aCodec,
            audioSampleRateHz: sampleRate,
            audioChannelCount: channels,
            estimatedBitrateBps: totalEstimatedRate > 0 ? totalEstimatedRate : nil
        )
    }

    private func performMediaTranscode(
        sourceURL rawURL: URL,
        preset: MediaExportPreset,
        progress: @Sendable (Double) -> Void
    ) async throws -> URL {
        let sourceURL = rawURL.standardizedFileURL
        guard FileManager.default.fileExists(atPath: sourceURL.path) else {
            throw CreatorToolError.unsupportedInputFormat(rawURL)
        }

        let asset = AVURLAsset(url: sourceURL)
        let tracks: [AVAssetTrack]
        do {
            tracks = try await asset.load(.tracks)
        } catch {
            throw CreatorToolError.unsupportedInputFormat(rawURL)
        }

        let hasVideo = tracks.contains { $0.mediaType == .video }
        let hasAudio = tracks.contains { $0.mediaType == .audio }
        guard hasVideo || hasAudio else {
            throw CreatorToolError.unsupportedInputFormat(rawURL)
        }

        if preset == .animatedGIF {
            guard hasVideo else {
                throw CreatorToolError.exportSessionFailed("Source file does not contain a video track for GIF export")
            }
            return try await Self.exportVideoToAnimatedGIF(
                asset: asset,
                sourceURL: sourceURL,
                progress: progress
            )
        }

        let parentDir = sourceURL.deletingLastPathComponent()
        let candidatePresets: [String]
        let preferredFileTypes: [AVFileType]
        let outputSuffix: String

        switch preset {
        case .audioM4A:
            guard hasAudio else {
                throw CreatorToolError.exportSessionFailed("Source media has no audio track to extract")
            }
            candidatePresets = [AVAssetExportPresetAppleM4A]
            preferredFileTypes = [.m4a]
            outputSuffix = "_audio"

        case .videoHEVC720p:
            guard hasVideo else {
                throw CreatorToolError.exportSessionFailed("Source media has no video track to compress")
            }
            candidatePresets = [
                AVAssetExportPresetHEVC1920x1080,
                AVAssetExportPreset1280x720,
                AVAssetExportPresetHEVCHighestQuality,
                AVAssetExportPresetMediumQuality,
            ]
            preferredFileTypes = [.mp4, .mov]
            outputSuffix = "_720p"

        case .videoH2641080p:
            guard hasVideo else {
                throw CreatorToolError.exportSessionFailed("Source media has no video track to compress")
            }
            candidatePresets = [
                AVAssetExportPreset1920x1080,
                AVAssetExportPreset1280x720,
                AVAssetExportPresetHighestQuality,
            ]
            preferredFileTypes = [.mp4, .mov]
            outputSuffix = "_1080p"

        case .animatedGIF:
            fatalError("Handled above")
        }

        var selectedExport: (session: AVAssetExportSession, presetName: String, fileType: AVFileType)?
        outerLoop: for candidatePreset in candidatePresets {
            guard let candidateSession = AVAssetExportSession(asset: asset, presetName: candidatePreset) else {
                continue
            }
            for candidateType in preferredFileTypes {
                if await AVAssetExportSession.compatibility(
                    ofExportPreset: candidatePreset,
                    with: asset,
                    outputFileType: candidateType
                ) {
                    selectedExport = (candidateSession, candidatePreset, candidateType)
                    break outerLoop
                }
            }
        }

        guard let resolvedExport = selectedExport else {
            throw CreatorToolError.exportSessionFailed("No compatible AVAssetExportSession preset/container for \(sourceURL.lastPathComponent)")
        }
        let exportSession = resolvedExport.session
        let outputFileType = resolvedExport.fileType

        // macOS 无内置 AVAssetExportPresetHEVC1280x720 常量：当命中 HEVC 1080p/Highest 预设且源视频超过 720p 时，
        // 挂载等比偶数尺寸降采样 VideoComposition，确保 `.videoHEVC720p` 真实输出 <= 1280×720 的 720p HEVC 文件。
        if preset == .videoHEVC720p,
           (resolvedExport.presetName == AVAssetExportPresetHEVC1920x1080
               || resolvedExport.presetName == AVAssetExportPresetHEVCHighestQuality),
           let vTrack = tracks.first(where: { $0.mediaType == .video }),
           let downscaleComp = try? await make720pDownscaleVideoCompositionIfNeeded(for: asset, videoTrack: vTrack)
        {
            exportSession.videoComposition = downscaleComp
        }

        let outputExt: String = switch outputFileType {
        case .m4a: "m4a"
        case .mp4: "mp4"
        case .mov: "mov"
        default: UTType(outputFileType.rawValue)?.preferredFilenameExtension ?? "mp4"
        }

        let finalURL = Self.makeNonConflictingOutputURL(
            for: sourceURL,
            in: parentDir,
            suffix: outputSuffix,
            newExtension: outputExt
        )
        let tempURL = parentDir.appendingPathComponent(".\(UUID().uuidString).part.\(outputExt)")
        exportSession.outputURL = tempURL
        exportSession.outputFileType = outputFileType
        exportSession.shouldOptimizeForNetworkUse = true

        let exportID = UUID()
        let box = CancellableExportSessionBox(exportSession)
        activeExportBoxes[exportID] = box

        defer {
            box.clear()
            activeExportBoxes.removeValue(forKey: exportID)
            try? FileManager.default.removeItem(at: tempURL)
        }

        do {
            try await withoutActuallyEscaping(progress) { escapableProgress in
                let progressPoller = Task.detached(priority: .utility) {
                    while !Task.isCancelled {
                        try? await Task.sleep(for: .milliseconds(80))
                        if Task.isCancelled { break }
                        let p = box.currentProgress
                        if p > 0 {
                            escapableProgress(min(0.98, p))
                        }
                    }
                }
                do {
                    try await withTaskCancellationHandler {
                        try await Self.runExportSession(exportSession, box: box)
                    } onCancel: {
                        box.cancel()
                    }
                    progressPoller.cancel()
                    await progressPoller.value
                } catch {
                    progressPoller.cancel()
                    await progressPoller.value
                    throw error
                }
            }
        } catch is CancellationError {
            throw CreatorToolError.cancelled
        } catch let toolErr as CreatorToolError {
            if Task.isCancelled {
                throw CreatorToolError.cancelled
            }
            throw toolErr
        } catch {
            if Task.isCancelled {
                throw CreatorToolError.cancelled
            }
            throw CreatorToolError.exportSessionFailed(error.localizedDescription)
        }

        try Task.checkCancellation()
        guard FileManager.default.fileExists(atPath: tempURL.path) else {
            throw CreatorToolError.exportSessionFailed("Export finished without producing output file")
        }
        try FileManager.default.moveItem(at: tempURL, to: finalURL)
        logger.info("Completed offline media transcode (\(preset.rawValue, privacy: .public)) for \(sourceURL.lastPathComponent, privacy: .private)")
        return finalURL
    }

    private nonisolated static func runExportSession(
        _ session: AVAssetExportSession,
        box: CancellableExportSessionBox
    ) async throws {
        struct UncheckedSessionRef: @unchecked Sendable {
            let session: AVAssetExportSession
        }
        let ref = UncheckedSessionRef(session: session)
        _ = box
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            ref.session.exportAsynchronously {
                switch ref.session.status {
                case .completed:
                    continuation.resume(returning: ())
                case .cancelled:
                    continuation.resume(throwing: CreatorToolError.cancelled)
                case .failed:
                    let msg = ref.session.error?.localizedDescription ?? "AVAssetExportSession failed"
                    continuation.resume(throwing: CreatorToolError.exportSessionFailed(msg))
                default:
                    let msg = ref.session.error?.localizedDescription ?? "Unexpected export status \(ref.session.status.rawValue)"
                    continuation.resume(throwing: CreatorToolError.exportSessionFailed(msg))
                }
            }
        }
    }

    private func make720pDownscaleVideoCompositionIfNeeded(
        for asset: AVAsset,
        videoTrack: AVAssetTrack
    ) async throws -> AVVideoComposition? {
        let (natSize, prefTransform, nomFPS) = try await videoTrack.load(
            .naturalSize,
            .preferredTransform,
            .nominalFrameRate
        )
        let assetDuration = try await asset.load(.duration)
        let orientedRect = CGRect(origin: .zero, size: natSize).applying(prefTransform)
        let srcW = abs(orientedRect.width)
        let srcH = abs(orientedRect.height)
        guard srcW > 1, srcH > 1 else { return nil }

        let longEdge = max(srcW, srcH)
        let shortEdge = min(srcW, srcH)
        guard longEdge > 1280.5 || shortEdge > 720.5 else {
            return nil
        }

        let scale = min(1.0, min(1280.0 / longEdge, 720.0 / shortEdge))
        let targetW = max(2, Int((srcW * scale / 2.0).rounded()) * 2)
        let targetH = max(2, Int((srcH * scale / 2.0).rounded()) * 2)

        let normalizedTransform = prefTransform.concatenating(
            CGAffineTransform(translationX: -orientedRect.origin.x, y: -orientedRect.origin.y)
        )
        let scaledTransform = normalizedTransform.concatenating(
            CGAffineTransform(scaleX: CGFloat(targetW) / srcW, y: CGFloat(targetH) / srcH)
        )

        let fpsInt = max(15, min(60, Int((nomFPS > 0 ? Double(nomFPS) : 30.0).rounded())))
        let comp = AVMutableVideoComposition()
        comp.renderSize = CGSize(width: targetW, height: targetH)
        comp.frameDuration = CMTime(value: 1, timescale: CMTimeScale(fpsInt))

        let instruction = AVMutableVideoCompositionInstruction()
        instruction.timeRange = CMTimeRange(start: .zero, duration: assetDuration)
        let layerInstruction = AVMutableVideoCompositionLayerInstruction(assetTrack: videoTrack)
        layerInstruction.setTransform(scaledTransform, at: .zero)
        instruction.layerInstructions = [layerInstruction]
        comp.instructions = [instruction]
        return comp
    }

    private static func exportVideoToAnimatedGIF(
        asset: AVURLAsset,
        sourceURL: URL,
        progress: @Sendable (Double) -> Void
    ) async throws -> URL {
        let duration = try await asset.load(.duration)
        let totalSeconds = duration.isNumeric ? max(0.15, CMTimeGetSeconds(duration)) : 1.0
        // 轻量文档/IM 贴图保护：最多截取前 10 秒，帧率 8 fps（上限 80 帧），长边上限 480px，防止超长视频撑爆内存
        let clippedDuration = min(10.0, totalSeconds)
        let fps = 8.0
        let frameDelay = 1.0 / fps
        let frameCount = max(1, min(80, Int((clippedDuration * fps).rounded(.up))))

        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: 480, height: 480)
        let tolerance = CMTime(seconds: 0.05, preferredTimescale: 600)
        generator.requestedTimeToleranceBefore = tolerance
        generator.requestedTimeToleranceAfter = tolerance

        let parentDir = sourceURL.deletingLastPathComponent()
        let finalURL = makeNonConflictingOutputURL(
            for: sourceURL,
            in: parentDir,
            suffix: "_clip",
            newExtension: "gif"
        )
        let tempURL = parentDir.appendingPathComponent(".\(UUID().uuidString).part.gif")
        defer {
            generator.cancelAllCGImageGeneration()
            try? FileManager.default.removeItem(at: tempURL)
        }

        guard let destination = CGImageDestinationCreateWithURL(
            tempURL as CFURL,
            UTType.gif.identifier as CFString,
            frameCount,
            nil
        ) else {
            throw CreatorToolError.exportSessionFailed("Cannot create GIF image destination")
        }

        let gifFileProps: [CFString: Any] = [
            kCGImagePropertyGIFDictionary: [
                kCGImagePropertyGIFLoopCount: 0,
            ],
        ]
        CGImageDestinationSetProperties(destination, gifFileProps as CFDictionary)

        let frameProps: [CFString: Any] = [
            kCGImagePropertyGIFDictionary: [
                kCGImagePropertyGIFDelayTime: frameDelay,
                kCGImagePropertyGIFUnclampedDelayTime: frameDelay,
            ],
        ]

        var addedFrames = 0
        for idx in 0 ..< frameCount {
            try Task.checkCancellation()
            let sampleSec = min(max(0, totalSeconds - 0.02), Double(idx) * frameDelay)
            let sampleTime = CMTime(seconds: sampleSec, preferredTimescale: 600)
            if let cgImg = try? generator.copyCGImage(at: sampleTime, actualTime: nil) {
                autoreleasepool {
                    CGImageDestinationAddImage(destination, cgImg, frameProps as CFDictionary)
                }
                addedFrames += 1
            }
            progress(min(0.96, Double(idx + 1) / Double(frameCount)))
        }

        guard addedFrames > 0, CGImageDestinationFinalize(destination) else {
            throw CreatorToolError.exportSessionFailed("Failed to decode frames or finalize GIF")
        }

        try FileManager.default.moveItem(at: tempURL, to: finalURL)
        return finalURL
    }

    // MARK: - Safe Output Naming & Helpers

    public static func makeNonConflictingOutputURL(
        for sourceURL: URL,
        in directoryURL: URL,
        suffix: String,
        newExtension: String
    ) -> URL {
        let stem = sourceURL.deletingPathExtension().lastPathComponent
        let baseStem = stem.isEmpty ? "output" : stem
        let cleanExt = newExtension.trimmingCharacters(in: CharacterSet(charactersIn: ".")).lowercased()
        let fm = FileManager.default

        let candidate0Name = "\(baseStem)\(suffix).\(cleanExt)"
        let candidate0 = directoryURL.appendingPathComponent(candidate0Name)
        if candidate0.standardizedFileURL != sourceURL.standardizedFileURL && !fm.fileExists(atPath: candidate0.path) {
            return candidate0
        }

        // 若目标文件名与原文件完全同名（如 JPG 原地压缩）或已存在，自动追加递增序号，严禁静默覆盖已有文件！
        let effectiveSuffix = suffix.isEmpty ? "_converted" : suffix
        let candidate1 = directoryURL.appendingPathComponent("\(baseStem)\(effectiveSuffix).\(cleanExt)")
        if candidate1.standardizedFileURL != sourceURL.standardizedFileURL && !fm.fileExists(atPath: candidate1.path) {
            return candidate1
        }

        var counter = 2
        while counter < 10_000 {
            let numbered = directoryURL.appendingPathComponent("\(baseStem)\(effectiveSuffix) \(counter).\(cleanExt)")
            if !fm.fileExists(atPath: numbered.path) {
                return numbered
            }
            counter += 1
        }
        return directoryURL.appendingPathComponent("\(baseStem)\(effectiveSuffix)_\(UUID().uuidString.prefix(6)).\(cleanExt)")
    }

    private static func fourCCString(_ code: FourCharCode) -> String {
        let bytes: [UInt8] = [
            UInt8((code >> 24) & 0xFF),
            UInt8((code >> 16) & 0xFF),
            UInt8((code >> 8) & 0xFF),
            UInt8(code & 0xFF),
        ]
        let printable = bytes.map { (0x20 ... 0x7E).contains($0) ? Character(UnicodeScalar($0)) : "?" }
        return String(printable).trimmingCharacters(in: .whitespaces)
    }

    private static func elapsedMilliseconds(since start: ContinuousClock.Instant) -> Int {
        let duration = ContinuousClock.now - start
        let (seconds, attoseconds) = duration.components
        return Int(seconds * 1000) + Int(attoseconds / 1_000_000_000_000_000)
    }
}
