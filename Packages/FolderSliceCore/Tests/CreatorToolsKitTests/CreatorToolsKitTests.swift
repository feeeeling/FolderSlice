import AppKit
@preconcurrency import AVFoundation
import CoreGraphics
import CoreMedia
import CreatorToolsKit
import Foundation
import ImageIO
import os
import Testing
import UniformTypeIdentifiers

@Suite("CreatorToolsKit Local Offline Execution Tests", .serialized)
struct CreatorToolsKitTests {
    @Test("Invalid OCR & Media inputs throw unsupportedInputFormat cleanly offline")
    func invalidInputsThrowCleanError() async {
        let executor = CreatorToolsExecutor()
        let missingURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("non_existent_\(UUID().uuidString).png")

        await #expect(throws: CreatorToolError.unsupportedInputFormat(missingURL)) {
            _ = try await executor.execute(
                .recognizeTextOCR(imageURL: missingURL, languages: ["en-US"]),
                progress: { _ in }
            )
        }

        await #expect(throws: CreatorToolError.unsupportedInputFormat(missingURL)) {
            _ = try await executor.execute(
                .transcodeMedia(url: missingURL, preset: .audioM4A),
                progress: { _ in }
            )
        }
    }

    @Test("Phase 3 F-21: Batch image conversion (WebP VP8L, JPEG, PNG, HEIC), max-1920px downscaling, EXIF/GPS privacy stripping, and zero-overwrite naming")
    func batchImageCompressionWebPResizeAndMetadataStripping() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("CreatorToolsImageTest_\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let largeSourceJPG = tempDir.appendingPathComponent("photo_gps_2400.jpg")
        let smallTransparentPNG = tempDir.appendingPathComponent("icon_alpha.png")
        try Self.writeSyntheticJPEGWithGPSMetadata(to: largeSourceJPG, width: 2400, height: 1600)
        try Self.writeSyntheticGradientPNG(to: smallTransparentPNG, width: 320, height: 200, withAlpha: true)

        // Pre-verify source actually contains GPS & Exif dictionaries
        let origProps = try #require(Self.readImageProperties(at: largeSourceJPG))
        #expect(origProps[kCGImagePropertyGPSDictionary as String] != nil)
        #expect(origProps[kCGImagePropertyExifDictionary as String] != nil)

        let executor = CreatorToolsExecutor()
        let progressLock = OSAllocatedUnfairLock<[Double]>(initialState: [])

        // 1. Batch convert 2 images to RFC 9649 VP8L WebP (80% quality) completely offline
        let webpResult = try await executor.execute(
            .compressImages(urls: [largeSourceJPG, smallTransparentPNG], format: .webp, quality: 0.80),
            progress: { p in progressLock.withLock { $0.append(p) } }
        )
        #expect(webpResult.producedURLs.count == 2)
        #expect(progressLock.withLock { $0.last } == 1.0)

        for webpURL in webpResult.producedURLs {
            #expect(webpURL.pathExtension == "webp")
            #expect(FileManager.default.fileExists(atPath: webpURL.path))
            let imgSrc = try #require(CGImageSourceCreateWithURL(webpURL as CFURL, nil))
            #expect((CGImageSourceGetType(imgSrc) as String?) == UTType.webP.identifier)
            let decoded = try #require(CGImageSourceCreateImageAtIndex(imgSrc, 0, nil))
            #expect(decoded.width > 0 && decoded.height > 0)
        }

        // 2. Re-running WebP export in the same folder NEVER overwrites existing .webp; creates numbered sibling!
        let secondWebPResult = try await executor.execute(
            .compressImages(urls: [smallTransparentPNG], format: .webp, quality: 1.0),
            progress: { _ in }
        )
        let secondWebPURL = try #require(secondWebPResult.producedURLs.first)
        #expect(secondWebPURL != webpResult.producedURLs[1])
        #expect(FileManager.default.fileExists(atPath: webpResult.producedURLs[1].path))
        #expect(FileManager.default.fileExists(atPath: secondWebPURL.path))

        // 3. Convert to HEIC & PNG
        let heicResult = try await executor.execute(
            .compressImages(urls: [smallTransparentPNG], format: .heic, quality: 0.82),
            progress: { _ in }
        )
        let heicURL = try #require(heicResult.producedURLs.first)
        #expect(heicURL.pathExtension == "heic")
        #expect(CGImageSourceCreateWithURL(heicURL as CFURL, nil) != nil)

        // 4. Downscale 2400x1600 -> max 1920px long edge (1920x1280), while 320x200 stays 320x200 (never upscaled!)
        let resizedResult = try await executor.execute(
            .transformImages(
                urls: [largeSourceJPG, smallTransparentPNG],
                options: ImageTransformOptions(format: .jpeg, quality: 0.82, maxPixelDimension: 1920)
            ),
            progress: { _ in }
        )
        #expect(resizedResult.producedURLs.count == 2)
        let resizedLargeSrc = try #require(CGImageSourceCreateWithURL(resizedResult.producedURLs[0] as CFURL, nil))
        let resizedLargeImg = try #require(CGImageSourceCreateImageAtIndex(resizedLargeSrc, 0, nil))
        #expect(resizedLargeImg.width == 1920 && resizedLargeImg.height == 1280)

        let resizedSmallSrc = try #require(CGImageSourceCreateWithURL(resizedResult.producedURLs[1] as CFURL, nil))
        let resizedSmallImg = try #require(CGImageSourceCreateImageAtIndex(resizedSmallSrc, 0, nil))
        #expect(resizedSmallImg.width == 320 && resizedSmallImg.height == 200)

        // 5. Strip EXIF & GPS privacy metadata without overwriting original photo
        let strippedResult = try await executor.execute(
            .transformImages(
                urls: [largeSourceJPG],
                options: ImageTransformOptions(format: .jpeg, quality: 0.90, stripMetadata: true)
            ),
            progress: { _ in }
        )
        let strippedURL = try #require(strippedResult.producedURLs.first)
        #expect(strippedURL != largeSourceJPG)
        let strippedProps = try #require(Self.readImageProperties(at: strippedURL))
        #expect(strippedProps[kCGImagePropertyGPSDictionary as String] == nil)
        let strippedExif = strippedProps[kCGImagePropertyExifDictionary as String] as? [String: Any]
        #expect(strippedExif?[kCGImagePropertyExifUserComment as String] == nil)

        // 6. WebPVP8LEncoder boundary cases: 1x1 minimal image and solid-color RLE image round-trip via ImageIO
        let oneByOnePNG = tempDir.appendingPathComponent("tiny_1x1.png")
        let solidPNG = tempDir.appendingPathComponent("solid_rle.png")
        try Self.writeSyntheticGradientPNG(to: oneByOnePNG, width: 1, height: 1, withAlpha: true)
        try Self.writeSolidBlankPNG(to: solidPNG)
        let boundaryWebP = try await executor.execute(
            .compressImages(urls: [oneByOnePNG, solidPNG], format: .webp, quality: 0.85),
            progress: { _ in }
        )
        #expect(boundaryWebP.producedURLs.count == 2)
        let tinyDecodedSrc = try #require(CGImageSourceCreateWithURL(boundaryWebP.producedURLs[0] as CFURL, nil))
        let tinyDecoded = try #require(CGImageSourceCreateImageAtIndex(tinyDecodedSrc, 0, nil))
        #expect(tinyDecoded.width == 1 && tinyDecoded.height == 1)
    }

    @Test("Phase 3 F-21: 100% Local Offline Vision OCR extracts rendered text and rejects blank images")
    func localOfflineVisionOCRExtraction() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("CreatorToolsOCRTest_\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let bannerPNG = tempDir.appendingPathComponent("ocr_sample.png")
        let blankPNG = tempDir.appendingPathComponent("blank.png")
        try await Self.writeRenderedTextPNG(text: "FOLDER SLICE 2026\nOFFLINE CREATOR", to: bannerPNG)
        try Self.writeSolidBlankPNG(to: blankPNG)

        let executor = CreatorToolsExecutor()
        let ocrResult = try await executor.execute(
            .recognizeTextOCR(imageURL: bannerPNG, languages: ["en-US"]),
            progress: { _ in }
        )
        let text = try #require(ocrResult.extractedText).uppercased()
        #expect(text.contains("FOLDER"))
        #expect(text.contains("2026"))
        #expect(text.contains("OFFLINE"))

        await #expect(throws: CreatorToolError.ocrRecognitionEmpty) {
            _ = try await executor.execute(
                .recognizeTextOCR(imageURL: blankPNG, languages: ["en-US"]),
                progress: { _ in }
            )
        }
    }

    @Test("Phase 3 F-21: Local AVFoundation codec metadata inspection, .m4a audio extraction, animated .gif export, video compression, and cancellation cleanup")
    func localAVFoundationTranscodeMetadataAndCancellation() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("CreatorToolsMediaTest_\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let sampleMovieURL = tempDir.appendingPathComponent("synthetic_clip.mov")
        try await Self.writeSyntheticAudioVideoMOV(to: sampleMovieURL, width: 640, height: 360, frameCount: 12, fps: 20)

        let executor = CreatorToolsExecutor()

        // 1. Inspect technical codec metadata
        let metaRes = try await executor.execute(.inspectMediaMetadata(url: sampleMovieURL), progress: { _ in })
        let meta = try #require(metaRes.mediaMetadata)
        #expect(meta.pixelWidth == 640)
        #expect(meta.pixelHeight == 360)
        #expect(meta.audioChannelCount == 2)
        #expect(meta.durationSeconds > 0.3)
        #expect(metaRes.extractedText?.contains("640×360") == true)

        // 2. Extract pure audio (.m4a)
        let audioRes = try await executor.execute(.transcodeMedia(url: sampleMovieURL, preset: .audioM4A), progress: { _ in })
        let m4aURL = try #require(audioRes.producedURLs.first)
        #expect(m4aURL.pathExtension == "m4a")
        let m4aAsset = AVURLAsset(url: m4aURL)
        let m4aTracks = try await m4aAsset.load(.tracks)
        #expect(m4aTracks.contains { $0.mediaType == .audio })
        #expect(!m4aTracks.contains { $0.mediaType == .video })

        // 3. Export lightweight animated GIF (.gif)
        let gifRes = try await executor.execute(.transcodeMedia(url: sampleMovieURL, preset: .animatedGIF), progress: { _ in })
        let gifURL = try #require(gifRes.producedURLs.first)
        #expect(gifURL.pathExtension == "gif")
        let gifSrc = try #require(CGImageSourceCreateWithURL(gifURL as CFURL, nil))
        #expect((CGImageSourceGetType(gifSrc) as String?) == UTType.gif.identifier)
        #expect(CGImageSourceGetCount(gifSrc) >= 2)

        // 4. Compress video (HEVC / 720p & H.264 / 1080p)
        let videoRes = try await executor.execute(.transcodeMedia(url: sampleMovieURL, preset: .videoHEVC720p), progress: { _ in })
        let compressedVideoURL = try #require(videoRes.producedURLs.first)
        #expect(FileManager.default.fileExists(atPath: compressedVideoURL.path))
        #expect(compressedVideoURL != sampleMovieURL)

        let h264Res = try await executor.execute(.transcodeMedia(url: sampleMovieURL, preset: .videoH2641080p), progress: { _ in })
        let h264VideoURL = try #require(h264Res.producedURLs.first)
        #expect(FileManager.default.fileExists(atPath: h264VideoURL.path))
        #expect(h264VideoURL != sampleMovieURL)

        // 4b. Attempting video compression on audio-only .m4a throws clean error
        await #expect(throws: CreatorToolError.self) {
            _ = try await executor.execute(.transcodeMedia(url: m4aURL, preset: .videoHEVC720p), progress: { _ in })
        }

        // 5. Pre-cancelled Task immediately aborts and leaves zero temporary `.part.` files
        let cancelledTask = Task {
            try await executor.execute(.transcodeMedia(url: sampleMovieURL, preset: .videoH2641080p), progress: { _ in })
        }
        cancelledTask.cancel()
        do {
            _ = try await cancelledTask.value
        } catch {
            // Expected CancellationError or CreatorToolError.cancelled
        }

        let allFiles = try FileManager.default.contentsOfDirectory(atPath: tempDir.path)
        #expect(!allFiles.contains { $0.contains(".part.") })

        // 6. Regression: .videoHEVC720p genuinely downscales a 1920x1080 source down to 1280x720 (never capped at 1080p)
        let hd1080MovieURL = tempDir.appendingPathComponent("synthetic_1080p.mov")
        try await Self.writeSyntheticAudioVideoMOV(to: hd1080MovieURL, width: 1920, height: 1080, frameCount: 4, fps: 10)
        let downscaled720Res = try await executor.execute(
            .transcodeMedia(url: hd1080MovieURL, preset: .videoHEVC720p),
            progress: { _ in }
        )
        let downscaled720URL = try #require(downscaled720Res.producedURLs.first)
        let downscaledMetaRes = try await executor.execute(.inspectMediaMetadata(url: downscaled720URL), progress: { _ in })
        let downscaledMeta = try #require(downscaledMetaRes.mediaMetadata)
        #expect(downscaledMeta.pixelWidth == 1280)
        #expect(downscaledMeta.pixelHeight == 720)
    }

    @Test("Phase 5 F-30: materializeImageData encodes in-memory TIFF/PNG bytes to PNG, WebP (VP8L), and white-flattened JPEG without overwriting collisions or allowing path traversal")
    func phase5MaterializeClipboardImageDataOffline() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("CreatorToolsScratchpadTest_\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        // Build an in-memory TIFF image with alpha transparency (matching macOS ⌘⌃⇧4 NSPasteboardTypeTIFF screenshots)
        let srcPNG = tempDir.appendingPathComponent("seed_alpha.png")
        try Self.writeSyntheticGradientPNG(to: srcPNG, width: 240, height: 160, withAlpha: true)
        let nsImage = try #require(NSImage(contentsOf: srcPNG))
        let tiffData = try #require(nsImage.tiffRepresentation)
        try FileManager.default.removeItem(at: srcPNG)

        let executor = CreatorToolsExecutor()

        // 1. Materialize TIFF bytes -> PNG, then repeat with same stem -> generates "Shot (2).png" without overwriting
        let png1 = try await executor.execute(
            .materializeImageData(imageData: tiffData, destinationDirectory: tempDir, baseFileName: "Shot", format: .png, quality: 1.0),
            progress: { _ in }
        )
        let png2 = try await executor.execute(
            .materializeImageData(imageData: tiffData, destinationDirectory: tempDir, baseFileName: "Shot", format: .png, quality: 1.0),
            progress: { _ in }
        )
        #expect(png1.producedURLs.first?.lastPathComponent == "Shot.png")
        #expect(png2.producedURLs.first?.lastPathComponent == "Shot (2).png")

        // 2. Materialize TIFF bytes -> RFC 9649 VP8L WebP & JPEG (with path-traversal characters sanitized!)
        let webpRes = try await executor.execute(
            .materializeImageData(imageData: tiffData, destinationDirectory: tempDir, baseFileName: "../Escape:Attempt", format: .webp, quality: 0.85),
            progress: { _ in }
        )
        let webpURL = try #require(webpRes.producedURLs.first)
        #expect(webpURL.deletingLastPathComponent().standardizedFileURL == tempDir.standardizedFileURL)
        #expect(webpURL.pathExtension == "webp")
        let decodedWebP = try #require(CGImageSourceCreateWithURL(webpURL as CFURL, nil))
        #expect((CGImageSourceGetType(decodedWebP) as String?) == UTType.webP.identifier)

        let jpgRes = try await executor.execute(
            .materializeImageData(imageData: tiffData, destinationDirectory: tempDir, baseFileName: "Flattened", format: .jpeg, quality: 0.88),
            progress: { _ in }
        )
        let jpgURL = try #require(jpgRes.producedURLs.first)
        #expect(jpgURL.pathExtension == "jpg")
        #expect(CGImageSourceCreateWithURL(jpgURL as CFURL, nil) != nil)

        // 3. Empty data & non-image garbage bytes fail cleanly without leaving `.part.` files
        await #expect(throws: CreatorToolError.self) {
            _ = try await executor.execute(
                .materializeImageData(imageData: Data(), destinationDirectory: tempDir, baseFileName: "Empty", format: .png, quality: 1.0),
                progress: { _ in }
            )
        }
        await #expect(throws: CreatorToolError.self) {
            _ = try await executor.execute(
                .materializeImageData(imageData: Data("not_an_image".utf8), destinationDirectory: tempDir, baseFileName: "Bad", format: .png, quality: 1.0),
                progress: { _ in }
            )
        }
        let remainingFiles = try FileManager.default.contentsOfDirectory(atPath: tempDir.path)
        #expect(!remainingFiles.contains { $0.contains(".part.") })
    }

    // MARK: - Synthetic Local Test Fixtures (Zero External Assets Required)

    private static func readImageProperties(at url: URL) -> [String: Any]? {
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        return CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [String: Any]
    }

    private static func writeSyntheticJPEGWithGPSMetadata(to url: URL, width: Int, height: Int) throws {
        let cs = CGColorSpace(name: CGColorSpace.sRGB)!
        let ctx = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: cs,
            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        )!
        ctx.setFillColor(CGColor(red: 0.18, green: 0.44, blue: 0.82, alpha: 1.0))
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        ctx.setFillColor(CGColor(red: 0.95, green: 0.62, blue: 0.15, alpha: 1.0))
        ctx.fill(CGRect(x: width / 4, y: height / 4, width: width / 2, height: height / 2))

        let cgImg = ctx.makeImage()!
        let dest = CGImageDestinationCreateWithURL(url as CFURL, UTType.jpeg.identifier as CFString, 1, nil)!
        let metadata: [CFString: Any] = [
            kCGImageDestinationLossyCompressionQuality: 0.92,
            kCGImagePropertyGPSDictionary: [
                kCGImagePropertyGPSLatitude: 31.2304,
                kCGImagePropertyGPSLatitudeRef: "N",
                kCGImagePropertyGPSLongitude: 121.4737,
                kCGImagePropertyGPSLongitudeRef: "E",
            ],
            kCGImagePropertyExifDictionary: [
                kCGImagePropertyExifUserComment: "SensitiveLocationShot",
            ],
        ]
        CGImageDestinationAddImage(dest, cgImg, metadata as CFDictionary)
        #expect(CGImageDestinationFinalize(dest))
    }

    private static func writeSyntheticGradientPNG(to url: URL, width: Int, height: Int, withAlpha: Bool) throws {
        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        for y in 0 ..< height {
            for x in 0 ..< width {
                let idx = (y * width + x) * 4
                let a: UInt8 = withAlpha ? UInt8(128 + ((x + y) % 128)) : 255
                let r = UInt8((x * 255 / max(1, width - 1)))
                let g = UInt8((y * 255 / max(1, height - 1)))
                let b = UInt8(((x + y) * 3) & 0xFF)
                // Premultiply for CGImageAlphaInfo.premultipliedLast
                pixels[idx] = UInt8((Int(r) * Int(a)) / 255)
                pixels[idx + 1] = UInt8((Int(g) * Int(a)) / 255)
                pixels[idx + 2] = UInt8((Int(b) * Int(a)) / 255)
                pixels[idx + 3] = a
            }
        }
        let cs = CGColorSpace(name: CGColorSpace.sRGB)!
        let cgImg: CGImage = pixels.withUnsafeMutableBytes { ptr in
            let ctx = CGContext(
                data: ptr.baseAddress,
                width: width,
                height: height,
                bitsPerComponent: 8,
                bytesPerRow: width * 4,
                space: cs,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            )!
            return ctx.makeImage()!
        }
        let dest = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil)!
        CGImageDestinationAddImage(dest, cgImg, nil)
        #expect(CGImageDestinationFinalize(dest))
    }

    @MainActor
    private static func writeRenderedTextPNG(text: String, to url: URL) throws {
        let size = NSSize(width: 720, height: 220)
        let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: Int(size.width),
            pixelsHigh: Int(size.height),
            bitsPerSample: 8,
            samplesPerPixel: 4,
            hasAlpha: true,
            isPlanar: false,
            colorSpaceName: .deviceRGB,
            bytesPerRow: 0,
            bitsPerPixel: 0
        )!
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        NSColor.white.setFill()
        NSBezierPath(rect: NSRect(origin: .zero, size: size)).fill()

        let paragraph = NSMutableParagraphStyle()
        paragraph.alignment = .center
        paragraph.lineSpacing = 10
        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.boldSystemFont(ofSize: 44),
            .foregroundColor: NSColor.black,
            .paragraphStyle: paragraph,
        ]
        (text as NSString).draw(in: NSRect(x: 24, y: 36, width: size.width - 48, height: size.height - 72), withAttributes: attrs)
        NSGraphicsContext.restoreGraphicsState()

        let pngData = try #require(rep.representation(using: .png, properties: [:]))
        try pngData.write(to: url, options: .atomic)
    }

    private static func writeSolidBlankPNG(to url: URL) throws {
        let cs = CGColorSpace(name: CGColorSpace.sRGB)!
        let ctx = CGContext(
            data: nil,
            width: 200,
            height: 120,
            bitsPerComponent: 8,
            bytesPerRow: 200 * 4,
            space: cs,
            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        )!
        ctx.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: 200, height: 120))
        let dest = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil)!
        CGImageDestinationAddImage(dest, ctx.makeImage()!, nil)
        #expect(CGImageDestinationFinalize(dest))
    }

    private static func writeSyntheticAudioVideoMOV(
        to url: URL,
        width: Int,
        height: Int,
        frameCount: Int,
        fps: Int32
    ) async throws {
        let writer = try AVAssetWriter(outputURL: url, fileType: .mov)

        let videoSettings: [String: Any] = [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: width,
            AVVideoHeightKey: height,
        ]
        let videoInput = AVAssetWriterInput(mediaType: .video, outputSettings: videoSettings)
        videoInput.expectsMediaDataInRealTime = false
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(
            assetWriterInput: videoInput,
            sourcePixelBufferAttributes: [
                kCVPixelBufferPixelFormatTypeKey as String: Int(kCVPixelFormatType_32ARGB),
                kCVPixelBufferWidthKey as String: width,
                kCVPixelBufferHeightKey as String: height,
            ]
        )

        let sampleRate = 44_100.0
        let audioSettings: [String: Any] = [
            AVFormatIDKey: kAudioFormatMPEG4AAC,
            AVSampleRateKey: sampleRate,
            AVNumberOfChannelsKey: 2,
            AVEncoderBitRateKey: 128_000,
        ]
        let audioInput = AVAssetWriterInput(mediaType: .audio, outputSettings: audioSettings)
        audioInput.expectsMediaDataInRealTime = false

        writer.add(videoInput)
        writer.add(audioInput)
        #expect(writer.startWriting())
        writer.startSession(atSourceTime: .zero)

        for frameIdx in 0 ..< frameCount {
            while !videoInput.isReadyForMoreMediaData {
                try await Task.sleep(for: .milliseconds(5))
            }
            var pixelBufferOut: CVPixelBuffer?
            CVPixelBufferCreate(
                kCFAllocatorDefault,
                width,
                height,
                kCVPixelFormatType_32ARGB,
                nil,
                &pixelBufferOut
            )
            let pb = try #require(pixelBufferOut)
            CVPixelBufferLockBaseAddress(pb, [])
            if let base = CVPixelBufferGetBaseAddress(pb) {
                let bytesPerRow = CVPixelBufferGetBytesPerRow(pb)
                let ptr = base.assumingMemoryBound(to: UInt8.self)
                for y in 0 ..< height {
                    for x in 0 ..< width {
                        let off = y * bytesPerRow + x * 4
                        ptr[off] = 255
                        ptr[off + 1] = UInt8((x + frameIdx * 20) & 0xFF)
                        ptr[off + 2] = UInt8((y + frameIdx * 12) & 0xFF)
                        ptr[off + 3] = 180
                    }
                }
            }
            CVPixelBufferUnlockBaseAddress(pb, [])
            let pts = CMTime(value: CMTimeValue(frameIdx), timescale: fps)
            #expect(adaptor.append(pb, withPresentationTime: pts))
        }
        videoInput.markAsFinished()

        // Append 0.6s of stereo 440Hz sine wave PCM buffer for AAC encoding
        let totalAudioFrames = Int(sampleRate * Double(frameCount) / Double(fps))
        var asbd = AudioStreamBasicDescription(
            mSampleRate: sampleRate,
            mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kLinearPCMFormatFlagIsSignedInteger | kLinearPCMFormatFlagIsPacked,
            mBytesPerPacket: 4,
            mFramesPerPacket: 1,
            mBytesPerFrame: 4,
            mChannelsPerFrame: 2,
            mBitsPerChannel: 16,
            mReserved: 0
        )
        var formatDesc: CMAudioFormatDescription?
        CMAudioFormatDescriptionCreate(
            allocator: kCFAllocatorDefault,
            asbd: &asbd,
            layoutSize: 0,
            layout: nil,
            magicCookieSize: 0,
            magicCookie: nil,
            extensions: nil,
            formatDescriptionOut: &formatDesc
        )
        let audioFmt = try #require(formatDesc)

        var pcmSamples = [Int16](repeating: 0, count: totalAudioFrames * 2)
        for i in 0 ..< totalAudioFrames {
            let v = Int16(sin(2.0 * .pi * 440.0 * Double(i) / sampleRate) * 12_000.0)
            pcmSamples[i * 2] = v
            pcmSamples[i * 2 + 1] = v
        }

        let dataByteSize = pcmSamples.count * MemoryLayout<Int16>.size
        var blockBuffer: CMBlockBuffer?
        CMBlockBufferCreateWithMemoryBlock(
            allocator: kCFAllocatorDefault,
            memoryBlock: nil,
            blockLength: dataByteSize,
            blockAllocator: kCFAllocatorDefault,
            customBlockSource: nil,
            offsetToData: 0,
            dataLength: dataByteSize,
            flags: 0,
            blockBufferOut: &blockBuffer
        )
        let bb = try #require(blockBuffer)
        pcmSamples.withUnsafeBytes { rawBuf in
            _ = CMBlockBufferReplaceDataBytes(
                with: rawBuf.baseAddress!,
                blockBuffer: bb,
                offsetIntoDestination: 0,
                dataLength: dataByteSize
            )
        }

        var sampleBuffer: CMSampleBuffer?
        CMAudioSampleBufferCreateReadyWithPacketDescriptions(
            allocator: kCFAllocatorDefault,
            dataBuffer: bb,
            formatDescription: audioFmt,
            sampleCount: totalAudioFrames,
            presentationTimeStamp: .zero,
            packetDescriptions: nil,
            sampleBufferOut: &sampleBuffer
        )
        while !audioInput.isReadyForMoreMediaData {
            try await Task.sleep(for: .milliseconds(5))
        }
        if let sb = sampleBuffer {
            _ = audioInput.append(sb)
        }
        audioInput.markAsFinished()

        struct UncheckedWriterBox: @unchecked Sendable {
            let writer: AVAssetWriter
        }
        let writerBox = UncheckedWriterBox(writer: writer)
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            writerBox.writer.finishWriting {
                cont.resume()
            }
        }
        #expect(writer.status == .completed)
    }
}
