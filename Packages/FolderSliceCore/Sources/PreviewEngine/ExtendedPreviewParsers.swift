import AppKit
@preconcurrency import AVFoundation
import CoreFoundation
import FileIndexEngine
import Foundation
import ImageIO
import StorageSettingsKit
import SwiftUI
import UniformTypeIdentifiers

// MARK: - 1. Smart Offline Text Encoding Detection (UTF-8 / UTF-16 / GB18030 / Big5 / Latin-1)

public struct DecodedTextSnippet: Sendable, Equatable {
    public let text: String
    public let encodingName: String
    public let isTruncated: Bool
    public let totalFileBytes: Int64

    public init(text: String, encodingName: String, isTruncated: Bool, totalFileBytes: Int64) {
        self.text = text
        self.encodingName = encodingName
        self.isTruncated = isTruncated
        self.totalFileBytes = totalFileBytes
    }
}

public enum TextEncodingDetector {
    /// 安全读取文本切片并自动识别编码（> 2MB 文件默认截取前 50KB 防内存抖动）。
    public static func readAndDecode(
        from url: URL,
        largeFileThresholdBytes: Int64 = 2_000_000,
        maxBytesForLargeFile: Int = 51_200,
        maxBytesForNormalFile: Int = 262_144
    ) -> DecodedTextSnippet {
        let totalSize = Int64((try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
        let cap = (totalSize > largeFileThresholdBytes) ? maxBytesForLargeFile : maxBytesForNormalFile

        guard let handle = try? FileHandle(forReadingFrom: url) else {
            return DecodedTextSnippet(
                text: L10n.tr("无法打开文本文件读取内容", "Unable to open text file for reading"),
                encodingName: "Unknown",
                isTruncated: false,
                totalFileBytes: totalSize
            )
        }
        defer { try? handle.close() }

        let data = (try? handle.read(upToCount: cap)) ?? Data()
        let truncated = totalSize > Int64(data.count) && data.count >= cap
        let (decoded, encName) = decodeData(data)
        return DecodedTextSnippet(
            text: decoded,
            encodingName: encName,
            isTruncated: truncated,
            totalFileBytes: max(totalSize, Int64(data.count))
        )
    }

    public static func decodeData(_ data: Data) -> (text: String, encodingName: String) {
        guard !data.isEmpty else { return ("", "UTF-8") }

        // 1. Check explicit BOMs
        if data.starts(with: [0xEF, 0xBB, 0xBF]),
           let utf8BOM = String(data: data.dropFirst(3), encoding: .utf8)
        {
            return (utf8BOM, "UTF-8")
        }
        if data.starts(with: [0xFF, 0xFE]),
           let utf16LE = String(data: data.dropFirst(2), encoding: .utf16LittleEndian)
        {
            return (utf16LE, "UTF-16LE")
        }
        if data.starts(with: [0xFE, 0xFF]),
           let utf16BE = String(data: data.dropFirst(2), encoding: .utf16BigEndian)
        {
            return (utf16BE, "UTF-16BE")
        }

        // 2. Standard UTF-8 (also strip incomplete trailing multibyte sequence if truncated mid-character)
        if let utf8 = String(data: data, encoding: .utf8) {
            return (utf8, "UTF-8")
        }
        if data.count > 4 {
            for trim in 1 ... 3 {
                if let trimmedUTF8 = String(data: data.dropLast(trim), encoding: .utf8) {
                    return (trimmedUTF8, "UTF-8")
                }
            }
        }

        // 3. GB18030 (superset of GBK / GB2312 — standard for Chinese non-UTF-8 .srt subtitles)
        let gb18030CF = CFStringEncodings.GB_18030_2000
        let gb18030NS = String.Encoding(
            rawValue: CFStringConvertEncodingToNSStringEncoding(CFStringEncoding(gb18030CF.rawValue))
        )
        if let gbText = String(data: data, encoding: gb18030NS) {
            return (gbText, "GB18030")
        }
        if data.count > 2, let gbTrimmed = String(data: data.dropLast(1), encoding: gb18030NS) {
            return (gbTrimmed, "GB18030")
        }

        // 4. Big5 & Shift-JIS & Windows-1252 & ISO-Latin-1 fallbacks
        let big5NS = String.Encoding(
            rawValue: CFStringConvertEncodingToNSStringEncoding(CFStringEncoding(CFStringEncodings.big5.rawValue))
        )
        if let big5 = String(data: data, encoding: big5NS) {
            return (big5, "Big5")
        }
        if let sjis = String(data: data, encoding: .shiftJIS) {
            return (sjis, "Shift-JIS")
        }
        if let cp1252 = String(data: data, encoding: .windowsCP1252) {
            return (cp1252, "Windows-1252")
        }
        if let latin1 = String(data: data, encoding: .isoLatin1) {
            return (latin1, "ISO-8859-1")
        }

        return (String(decoding: data, as: UTF8.self), "UTF-8 (Lossy)")
    }
}

// MARK: - 2. Markdown Structured Block Parser (Headings / Fenced Code / Pipe Tables / Quotes / Lists)

public enum MarkdownBlock: Sendable, Equatable, Identifiable {
    case heading(id: Int, level: Int, text: String)
    case codeBlock(id: Int, language: String?, code: String)
    case table(id: Int, headers: [String], rows: [[String]])
    case blockquote(id: Int, text: String)
    case listItem(id: Int, orderedIndex: Int?, checked: Bool?, text: String)
    case thematicBreak(id: Int)
    case paragraph(id: Int, text: String)

    public var id: Int {
        switch self {
        case .heading(let id, _, _),
             .codeBlock(let id, _, _),
             .table(let id, _, _),
             .blockquote(let id, _),
             .listItem(let id, _, _, _),
             .thematicBreak(let id),
             .paragraph(let id, _):
            return id
        }
    }
}

public enum MarkdownDocumentParser {
    public static func parse(_ rawMarkdown: String) -> [MarkdownBlock] {
        let normalized = rawMarkdown.replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        let lines = normalized.components(separatedBy: "\n")

        var blocks: [MarkdownBlock] = []
        var nextID = 1
        var index = 0
        var paragraphAccumulator: [String] = []

        func flushParagraph() {
            guard !paragraphAccumulator.isEmpty else { return }
            let joined = paragraphAccumulator.joined(separator: " ").trimmingCharacters(in: .whitespaces)
            paragraphAccumulator.removeAll()
            if !joined.isEmpty {
                blocks.append(.paragraph(id: nextID, text: joined))
                nextID += 1
            }
        }

        while index < lines.count {
            let line = lines[index]
            let trimmed = line.trimmingCharacters(in: .whitespaces)

            // 1. Blank line
            if trimmed.isEmpty {
                flushParagraph()
                index += 1
                continue
            }

            // 2. Fenced code block (``` or ~~~)
            if trimmed.hasPrefix("```") || trimmed.hasPrefix("~~~") {
                flushParagraph()
                let fence = String(trimmed.prefix(3))
                let langRaw = String(trimmed.dropFirst(3)).trimmingCharacters(in: .whitespaces)
                let lang = langRaw.isEmpty ? nil : langRaw
                index += 1
                var codeLines: [String] = []
                while index < lines.count {
                    let candidate = lines[index]
                    if candidate.trimmingCharacters(in: .whitespaces).hasPrefix(fence) {
                        index += 1
                        break
                    }
                    codeLines.append(candidate)
                    index += 1
                }
                blocks.append(.codeBlock(id: nextID, language: lang, code: codeLines.joined(separator: "\n")))
                nextID += 1
                continue
            }

            // 3. Pipe table (header row + separator row like | --- | :---: |)
            if trimmed.contains("|"),
               index + 1 < lines.count,
               isMarkdownTableSeparatorLine(lines[index + 1])
            {
                flushParagraph()
                let headers = splitPipeTableRow(trimmed)
                if !headers.isEmpty {
                    index += 2
                    var rows: [[String]] = []
                    while index < lines.count {
                        let rowTrimmed = lines[index].trimmingCharacters(in: .whitespaces)
                        guard !rowTrimmed.isEmpty && rowTrimmed.contains("|") else { break }
                        let cells = splitPipeTableRow(rowTrimmed)
                        let normalizedRow = (0 ..< headers.count).map { colIdx in
                            colIdx < cells.count ? cells[colIdx] : ""
                        }
                        rows.append(normalizedRow)
                        index += 1
                    }
                    blocks.append(.table(id: nextID, headers: headers, rows: rows))
                    nextID += 1
                    continue
                }
            }

            // 4. ATX Heading (# .. ######)
            if let (level, headingText) = parseATXHeading(trimmed) {
                flushParagraph()
                blocks.append(.heading(id: nextID, level: level, text: headingText))
                nextID += 1
                index += 1
                continue
            }

            // 5. Thematic break (--- / *** / ___)
            if isThematicBreak(trimmed) {
                flushParagraph()
                blocks.append(.thematicBreak(id: nextID))
                nextID += 1
                index += 1
                continue
            }

            // 6. Blockquote (> ...)
            if trimmed.hasPrefix(">") {
                flushParagraph()
                var quoteLines: [String] = []
                while index < lines.count {
                    let qt = lines[index].trimmingCharacters(in: .whitespaces)
                    guard qt.hasPrefix(">") else { break }
                    let stripped = String(qt.dropFirst()).trimmingCharacters(in: .whitespaces)
                    quoteLines.append(stripped)
                    index += 1
                }
                blocks.append(.blockquote(id: nextID, text: quoteLines.joined(separator: "\n")))
                nextID += 1
                continue
            }

            // 7. Unordered / Task / Ordered list item
            if let listParsed = parseListItem(trimmed) {
                flushParagraph()
                blocks.append(
                    .listItem(
                        id: nextID,
                        orderedIndex: listParsed.orderedIndex,
                        checked: listParsed.checked,
                        text: listParsed.text
                    )
                )
                nextID += 1
                index += 1
                continue
            }

            // 8. Standard paragraph line
            paragraphAccumulator.append(trimmed)
            index += 1
        }

        flushParagraph()
        return blocks
    }

    private static func parseATXHeading(_ trimmed: String) -> (Int, String)? {
        var hashes = 0
        for ch in trimmed {
            if ch == "#" {
                hashes += 1
            } else {
                break
            }
        }
        guard (1 ... 6).contains(hashes) else { return nil }
        let rest = String(trimmed.dropFirst(hashes))
        guard rest.first == " " || rest.first == "\t" else { return nil }
        let clean = rest.trimmingCharacters(in: .whitespaces)
        return clean.isEmpty ? nil : (hashes, clean)
    }

    private static func isThematicBreak(_ trimmed: String) -> Bool {
        guard trimmed.count >= 3 else { return false }
        let compact = trimmed.replacingOccurrences(of: " ", with: "")
        guard compact.count >= 3, let first = compact.first, (first == "-" || first == "*" || first == "_") else {
            return false
        }
        return compact.allSatisfy { $0 == first }
    }

    private static func isMarkdownTableSeparatorLine(_ rawLine: String) -> Bool {
        let trimmed = rawLine.trimmingCharacters(in: .whitespaces)
        guard trimmed.contains("|") && trimmed.contains("-") else { return false }
        let cells = splitPipeTableRow(trimmed)
        guard !cells.isEmpty else { return false }
        return cells.allSatisfy { cell in
            let c = cell.trimmingCharacters(in: .whitespaces)
            guard !c.isEmpty && c.contains("-") else { return false }
            return c.allSatisfy { $0 == "-" || $0 == ":" }
        }
    }

    private static func splitPipeTableRow(_ line: String) -> [String] {
        var working = line.trimmingCharacters(in: .whitespaces)
        if working.hasPrefix("|") { working.removeFirst() }
        if working.hasSuffix("|") { working.removeLast() }
        return working.split(separator: "|", omittingEmptySubsequences: false)
            .map { $0.trimmingCharacters(in: .whitespaces) }
    }

    private static func parseListItem(_ trimmed: String) -> (orderedIndex: Int?, checked: Bool?, text: String)? {
        for bullet in ["- ", "* ", "+ "] {
            if trimmed.hasPrefix(bullet) {
                let body = String(trimmed.dropFirst(bullet.count)).trimmingCharacters(in: .whitespaces)
                if body.lowercased().hasPrefix("[x] ") {
                    return (nil, true, String(body.dropFirst(4)))
                } else if body.hasPrefix("[ ] ") {
                    return (nil, false, String(body.dropFirst(4)))
                }
                return (nil, nil, body)
            }
        }
        if let dotIdx = trimmed.firstIndex(of: "."),
           dotIdx > trimmed.startIndex,
           let num = Int(trimmed[trimmed.startIndex ..< dotIdx])
        {
            let afterDot = trimmed[trimmed.index(after: dotIdx)...]
            if afterDot.first == " " || afterDot.first == "\t" {
                return (num, nil, afterDot.trimmingCharacters(in: .whitespaces))
            }
        }
        return nil
    }
}

// MARK: - 3. SRT & WebVTT Subtitle Timeline Parser

public struct SubtitleCue: Sendable, Equatable, Identifiable {
    public let id: Int
    public let sequenceNumber: Int
    public let startTimecode: String
    public let endTimecode: String
    public let startSeconds: Double
    public let endSeconds: Double
    public let text: String

    public init(
        id: Int,
        sequenceNumber: Int,
        startTimecode: String,
        endTimecode: String,
        startSeconds: Double,
        endSeconds: Double,
        text: String
    ) {
        self.id = id
        self.sequenceNumber = sequenceNumber
        self.startTimecode = startTimecode
        self.endTimecode = endTimecode
        self.startSeconds = startSeconds
        self.endSeconds = endSeconds
        self.text = text
    }
}

public enum SRTSubtitleParser {
    public static func parse(_ rawText: String) -> [SubtitleCue] {
        var cleaned = rawText
        if cleaned.hasPrefix("\u{FEFF}") {
            cleaned.removeFirst()
        }
        let normalized = cleaned
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")

        let lines = normalized.components(separatedBy: "\n")
        var cues: [SubtitleCue] = []
        var idx = 0
        var autoSeq = 1

        while idx < lines.count {
            let trimmed = lines[idx].trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty || trimmed.uppercased().hasPrefix("WEBVTT") || trimmed.hasPrefix("NOTE") {
                idx += 1
                continue
            }

            var explicitNumber: Int?
            var timingLineIndex = idx
            if let parsedNum = Int(trimmed),
               idx + 1 < lines.count,
               lines[idx + 1].contains("-->")
            {
                explicitNumber = parsedNum
                timingLineIndex = idx + 1
            } else if !trimmed.contains("-->"),
                      idx + 1 < lines.count,
                      lines[idx + 1].contains("-->")
            {
                timingLineIndex = idx + 1
            }

            let timingLine = lines[timingLineIndex].trimmingCharacters(in: .whitespaces)
            guard timingLine.contains("-->"),
                  let (startCode, endCode, startSec, endSec) = parseTimingLine(timingLine)
            else {
                idx += 1
                continue
            }

            idx = timingLineIndex + 1
            var bodyLines: [String] = []
            while idx < lines.count {
                let candidate = lines[idx]
                if candidate.trimmingCharacters(in: .whitespaces).isEmpty {
                    idx += 1
                    break
                }
                bodyLines.append(candidate.trimmingCharacters(in: .whitespaces))
                idx += 1
            }

            let cueText = bodyLines.joined(separator: "\n")
            let seq = explicitNumber ?? autoSeq
            cues.append(
                SubtitleCue(
                    id: autoSeq,
                    sequenceNumber: seq,
                    startTimecode: startCode,
                    endTimecode: endCode,
                    startSeconds: startSec,
                    endSeconds: endSec,
                    text: cueText
                )
            )
            autoSeq += 1
        }

        return cues
    }

    private static func parseTimingLine(_ line: String) -> (String, String, Double, Double)? {
        let parts = line.components(separatedBy: "-->")
        guard parts.count == 2 else { return nil }
        let startRaw = parts[0].trimmingCharacters(in: .whitespaces)
        // Strip optional WebVTT positioning settings after end timecode (e.g. "00:00:05.000 line:90%")
        let endTokens = parts[1].trimmingCharacters(in: .whitespaces).split(whereSeparator: \.isWhitespace)
        guard let endFirst = endTokens.first else { return nil }
        let endRaw = String(endFirst)

        guard let startSec = parseTimestampSeconds(startRaw),
              let endSec = parseTimestampSeconds(endRaw)
        else {
            return nil
        }
        return (startRaw, endRaw, startSec, endSec)
    }

    public static func parseTimestampSeconds(_ raw: String) -> Double? {
        let normalized = raw.replacingOccurrences(of: ",", with: ".")
        let components = normalized.split(separator: ":")
        switch components.count {
        case 3:
            guard let h = Double(components[0]),
                  let m = Double(components[1]),
                  let s = Double(components[2])
            else {
                return nil
            }
            return h * 3600.0 + m * 60.0 + s
        case 2:
            guard let m = Double(components[0]),
                  let s = Double(components[1])
            else {
                return nil
            }
            return m * 60.0 + s
        default:
            return nil
        }
    }

    public static func filterCues(_ cues: [SubtitleCue], matching keyword: String) -> [SubtitleCue] {
        let trimmed = keyword.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return cues }
        return cues.filter { cue in
            cue.text.localizedCaseInsensitiveContains(trimmed)
                || cue.startTimecode.localizedCaseInsensitiveContains(trimmed)
                || cue.endTimecode.localizedCaseInsensitiveContains(trimmed)
        }
    }

    /// 对字幕正文中的命中关键词做结构化富文本高亮（粗体 + 琥珀底色），零正则回溯开销。
    public static func highlightedSubtitleText(_ text: String, matching keyword: String) -> AttributedString {
        var attributed = AttributedString(text)
        let needle = keyword.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !needle.isEmpty, !text.isEmpty else { return attributed }

        var searchStart = text.startIndex
        while searchStart < text.endIndex,
              let foundRange = text.range(
                  of: needle,
                  options: [.caseInsensitive, .diacriticInsensitive],
                  range: searchStart ..< text.endIndex
              )
        {
            if let attrLower = AttributedString.Index(foundRange.lowerBound, within: attributed),
               let attrUpper = AttributedString.Index(foundRange.upperBound, within: attributed)
            {
                attributed[attrLower ..< attrUpper].backgroundColor = Color.yellow.opacity(0.38)
                attributed[attrLower ..< attrUpper].inlinePresentationIntent = .stronglyEmphasized
            }
            searchStart = foundRange.upperBound
        }
        return attributed
    }
}

// MARK: - 4. Standard MIDI File (SMF MThd/MTrk) Binary Parser

public struct MIDISequenceSummary: Sendable, Equatable {
    public let format: Int
    public let trackCount: Int
    public let ticksPerQuarterNote: Int
    public let tempoBPM: Double
    public let timeSignature: String
    public let noteEventCount: Int
    public let estimatedDurationSeconds: Double

    public init(
        format: Int,
        trackCount: Int,
        ticksPerQuarterNote: Int,
        tempoBPM: Double,
        timeSignature: String,
        noteEventCount: Int,
        estimatedDurationSeconds: Double
    ) {
        self.format = format
        self.trackCount = trackCount
        self.ticksPerQuarterNote = ticksPerQuarterNote
        self.tempoBPM = tempoBPM
        self.timeSignature = timeSignature
        self.noteEventCount = noteEventCount
        self.estimatedDurationSeconds = estimatedDurationSeconds
    }
}

public enum MIDIFileParser {
    public static func parse(at url: URL) -> MIDISequenceSummary? {
        guard let data = try? Data(contentsOf: url, options: [.mappedIfSafe]) else {
            return nil
        }
        return parse(data: data)
    }

    public static func parse(data: Data) -> MIDISequenceSummary? {
        let bytes = [UInt8](data)
        // Standard MIDI Header: "MThd" (4 bytes) + length (4 bytes, >= 6) + format (2) + ntrks (2) + division (2)
        guard bytes.count >= 14,
              bytes[0] == 0x4D, bytes[1] == 0x54, bytes[2] == 0x68, bytes[3] == 0x64
        else {
            return nil
        }

        let headerLen = Int(readUInt32BE(bytes, offset: 4))
        guard headerLen >= 6, 8 + headerLen <= bytes.count else { return nil }

        let format = Int(readUInt16BE(bytes, offset: 8))
        let declaredTracks = Int(readUInt16BE(bytes, offset: 10))
        let rawDivision = Int(readUInt16BE(bytes, offset: 12))
        let ticksPerQuarter = ((rawDivision & 0x8000) == 0 && rawDivision > 0) ? rawDivision : 480

        var cursor = 8 + headerLen
        var parsedTracks = 0
        var totalNotes = 0
        var maxTrackTicks: UInt64 = 0
        var sumTrackTicksForFormat2: UInt64 = 0
        var microsecondsPerQuarter: Double = 500_000.0 // Default 120.0 BPM
        var didFindTempo = false
        var timeSignature = "4/4"

        while cursor + 8 <= bytes.count {
            let isMTrk = (bytes[cursor] == 0x4D && bytes[cursor + 1] == 0x54 && bytes[cursor + 2] == 0x72 && bytes[cursor + 3] == 0x6B)
            let chunkLen = Int(readUInt32BE(bytes, offset: cursor + 4))
            cursor += 8
            guard chunkLen >= 0, cursor + chunkLen <= bytes.count else { break }

            if isMTrk {
                parsedTracks += 1
                let trackEnd = cursor + chunkLen
                var p = cursor
                var trackTicks: UInt64 = 0
                var runningStatus: UInt8 = 0

                while p < trackEnd {
                    guard let (delta, nextP) = readVariableLengthQuantity(bytes, from: p, limit: trackEnd) else {
                        break
                    }
                    trackTicks &+= delta
                    p = nextP
                    guard p < trackEnd else { break }

                    var status = bytes[p]
                    if (status & 0x80) != 0 {
                        p += 1
                        if status < 0xF0 {
                            runningStatus = status
                        }
                    } else {
                        status = runningStatus
                    }

                    guard (status & 0x80) != 0 else { break }

                    if status == 0xFF {
                        // Meta event: type (1 byte) + VLQ length + payload
                        guard p < trackEnd else { break }
                        let metaType = bytes[p]
                        p += 1
                        guard let (metaLen64, payloadStart) = readVariableLengthQuantity(bytes, from: p, limit: trackEnd) else {
                            break
                        }
                        let metaLen = Int(metaLen64)
                        guard payloadStart + metaLen <= trackEnd else { break }
                        if metaType == 0x51 && metaLen == 3 && !didFindTempo {
                            let us = (UInt32(bytes[payloadStart]) << 16)
                                | (UInt32(bytes[payloadStart + 1]) << 8)
                                | UInt32(bytes[payloadStart + 2])
                            if us > 0 {
                                microsecondsPerQuarter = Double(us)
                                didFindTempo = true
                            }
                        } else if metaType == 0x58 && metaLen >= 2 {
                            let num = Int(bytes[payloadStart])
                            let denPow = Int(bytes[payloadStart + 1])
                            let den = (0 ... 6).contains(denPow) ? (1 << denPow) : 4
                            timeSignature = "\(max(1, num))/\(den)"
                        }
                        p = payloadStart + metaLen
                    } else if status == 0xF0 || status == 0xF7 {
                        // SysEx event
                        guard let (sysexLen64, payloadStart) = readVariableLengthQuantity(bytes, from: p, limit: trackEnd) else {
                            break
                        }
                        let sysexLen = Int(sysexLen64)
                        guard payloadStart + sysexLen <= trackEnd else { break }
                        p = payloadStart + sysexLen
                    } else {
                        let highNibble = status & 0xF0
                        let dataByteCount = (highNibble == 0xC0 || highNibble == 0xD0) ? 1 : 2
                        guard p + dataByteCount <= trackEnd else { break }
                        if highNibble == 0x90 && dataByteCount == 2 {
                            let velocity = bytes[p + 1]
                            if velocity > 0 {
                                totalNotes += 1
                            }
                        }
                        p += dataByteCount
                    }
                }

                maxTrackTicks = max(maxTrackTicks, trackTicks)
                sumTrackTicksForFormat2 &+= trackTicks
            }

            cursor += chunkLen
        }

        let effectiveTicks = (format == 2) ? sumTrackTicksForFormat2 : maxTrackTicks
        let bpm = (60_000_000.0 / microsecondsPerQuarter * 10.0).rounded() / 10.0
        let durationSeconds = (Double(effectiveTicks) / Double(max(1, ticksPerQuarter))) * (microsecondsPerQuarter / 1_000_000.0)

        return MIDISequenceSummary(
            format: format,
            trackCount: max(declaredTracks, parsedTracks),
            ticksPerQuarterNote: ticksPerQuarter,
            tempoBPM: bpm,
            timeSignature: timeSignature,
            noteEventCount: totalNotes,
            estimatedDurationSeconds: max(0.0, durationSeconds)
        )
    }

    private static func readUInt16BE(_ bytes: [UInt8], offset: Int) -> UInt16 {
        (UInt16(bytes[offset]) << 8) | UInt16(bytes[offset + 1])
    }

    private static func readUInt32BE(_ bytes: [UInt8], offset: Int) -> UInt32 {
        (UInt32(bytes[offset]) << 24)
            | (UInt32(bytes[offset + 1]) << 16)
            | (UInt32(bytes[offset + 2]) << 8)
            | UInt32(bytes[offset + 3])
    }

    private static func readVariableLengthQuantity(
        _ bytes: [UInt8],
        from start: Int,
        limit: Int
    ) -> (UInt64, Int)? {
        var value: UInt64 = 0
        var idx = start
        var count = 0
        while idx < limit && count < 4 {
            let b = bytes[idx]
            idx += 1
            count += 1
            value = (value << 7) | UInt64(b & 0x7F)
            if (b & 0x80) == 0 {
                return (value, idx)
            }
        }
        return nil
    }
}

// MARK: - 5. Camera RAW EXIF Metadata & Non-Blocking Embedded Preview Inspector

public struct RAWPhotoMetadata: Sendable, Equatable {
    public let cameraDisplayName: String?
    public let lensModel: String?
    public let apertureText: String?
    public let shutterSpeedText: String?
    public let isoText: String?
    public let focalLengthText: String?
    public let pixelWidth: Int?
    public let pixelHeight: Int?

    public init(
        cameraDisplayName: String?,
        lensModel: String?,
        apertureText: String?,
        shutterSpeedText: String?,
        isoText: String?,
        focalLengthText: String?,
        pixelWidth: Int?,
        pixelHeight: Int?
    ) {
        self.cameraDisplayName = cameraDisplayName
        self.lensModel = lensModel
        self.apertureText = apertureText
        self.shutterSpeedText = shutterSpeedText
        self.isoText = isoText
        self.focalLengthText = focalLengthText
        self.pixelWidth = pixelWidth
        self.pixelHeight = pixelHeight
    }

    public var shootingSummaryBadges: [String] {
        var items: [String] = []
        if let pixelWidth, let pixelHeight, pixelWidth > 0, pixelHeight > 0 {
            items.append("\(pixelWidth)×\(pixelHeight)")
        }
        if let focalLengthText { items.append(focalLengthText) }
        if let apertureText { items.append(apertureText) }
        if let shutterSpeedText { items.append(shutterSpeedText) }
        if let isoText { items.append(isoText) }
        return items
    }
}

public enum RAWImageInspector {
    public static let supportedRAWExtensions: Set<String> = [
        "dng", "cr3", "cr2", "nef", "arw", "raf", "orf", "rw2", "pef", "srw", "3fr",
    ]

    public static func isCameraRAWFile(url: URL, contentTypeIdentifier: String) -> Bool {
        let ext = url.pathExtension.lowercased()
        if supportedRAWExtensions.contains(ext) {
            return true
        }
        if let utType = UTType(contentTypeIdentifier), utType.conforms(to: .rawImage) {
            return true
        }
        return false
    }

    public static func extractMetadata(at url: URL) -> RAWPhotoMetadata {
        let opts: [CFString: Any] = [kCGImageSourceShouldCache: false]
        guard let source = CGImageSourceCreateWithURL(url as CFURL, opts as CFDictionary),
              let props = CGImageSourceCopyPropertiesAtIndex(source, 0, opts as CFDictionary) as? [CFString: Any]
        else {
            return RAWPhotoMetadata(
                cameraDisplayName: nil,
                lensModel: nil,
                apertureText: nil,
                shutterSpeedText: nil,
                isoText: nil,
                focalLengthText: nil,
                pixelWidth: nil,
                pixelHeight: nil
            )
        }

        let width = props[kCGImagePropertyPixelWidth] as? Int
        let height = props[kCGImagePropertyPixelHeight] as? Int
        let tiff = props[kCGImagePropertyTIFFDictionary] as? [CFString: Any]
        let exif = props[kCGImagePropertyExifDictionary] as? [CFString: Any]

        let make = (tiff?[kCGImagePropertyTIFFMake] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let model = (tiff?[kCGImagePropertyTIFFModel] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let cameraName: String? = switch (make, model) {
        case (let mk?, let md?) where !mk.isEmpty && !md.isEmpty:
            md.lowercased().hasPrefix(mk.lowercased()) ? md : "\(mk) \(md)"
        case (_, let md?) where !md.isEmpty:
            md
        case (let mk?, _) where !mk.isEmpty:
            mk
        default:
            nil
        }

        let lens = (exif?[kCGImagePropertyExifLensModel] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)

        var apertureText: String?
        if let fNumber = (exif?[kCGImagePropertyExifFNumber] as? NSNumber)?.doubleValue, fNumber > 0 {
            apertureText = String(format: "f/%.1f", fNumber)
        }

        var shutterText: String?
        if let exposure = (exif?[kCGImagePropertyExifExposureTime] as? NSNumber)?.doubleValue, exposure > 0 {
            if exposure >= 1.0 {
                shutterText = String(format: "%.1fs", exposure)
            } else {
                let reciprocal = Int((1.0 / exposure).rounded())
                shutterText = "1/\(max(1, reciprocal))s"
            }
        }

        var isoText: String?
        if let isoArray = exif?[kCGImagePropertyExifISOSpeedRatings] as? [NSNumber],
           let firstISO = isoArray.first?.intValue,
           firstISO > 0
        {
            isoText = "ISO \(firstISO)"
        }

        var focalText: String?
        if let focal = (exif?[kCGImagePropertyExifFocalLength] as? NSNumber)?.doubleValue, focal > 0 {
            focalText = "\(Int(focal.rounded()))mm"
        }

        return RAWPhotoMetadata(
            cameraDisplayName: cameraName,
            lensModel: (lens?.isEmpty == false) ? lens : nil,
            apertureText: apertureText,
            shutterSpeedText: shutterText,
            isoText: isoText,
            focalLengthText: focalText,
            pixelWidth: width,
            pixelHeight: height
        )
    }

    public static func decodeDownsampledRAWPreview(
        at url: URL,
        preferEmbeddedOnly: Bool,
        maxPixelDimension: Int = 1600
    ) -> CGImage? {
        let srcOpts: [CFString: Any] = [kCGImageSourceShouldCache: false]
        guard let src = CGImageSourceCreateWithURL(url as CFURL, srcOpts as CFDictionary) else {
            return nil
        }
        let thumbOpts: [CFString: Any] = [
            preferEmbeddedOnly ? kCGImageSourceCreateThumbnailFromImageIfAbsent : kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: max(256, maxPixelDimension),
        ]
        return CGImageSourceCreateThumbnailAtIndex(src, 0, thumbOpts as CFDictionary)
    }
}

// MARK: - 6. macOS Package Bundle Read-Only Inspector (.fcpbundle / .app / .xcodeproj)

public struct PackageContentEntry: Sendable, Equatable, Identifiable {
    public let id: String
    public let relativePath: String
    public let isDirectory: Bool
    public let fileSizeBytes: Int64

    public init(id: String, relativePath: String, isDirectory: Bool, fileSizeBytes: Int64) {
        self.id = id
        self.relativePath = relativePath
        self.isDirectory = isDirectory
        self.fileSizeBytes = fileSizeBytes
    }
}

public struct PackageBundleSummary: Sendable, Equatable {
    public let packageName: String
    public let packageKindLabel: String
    public let bundleIdentifier: String?
    public let shortVersion: String?
    public let buildVersion: String?
    public let minimumSystemVersion: String?
    public let executableName: String?
    public let totalSizeBytes: Int64
    public let scannedFileCount: Int
    public let isSizeCapped: Bool
    public let modifiedAt: Date
    public let readOnlyEntries: [PackageContentEntry]

    public init(
        packageName: String,
        packageKindLabel: String,
        bundleIdentifier: String?,
        shortVersion: String?,
        buildVersion: String?,
        minimumSystemVersion: String?,
        executableName: String?,
        totalSizeBytes: Int64,
        scannedFileCount: Int,
        isSizeCapped: Bool,
        modifiedAt: Date,
        readOnlyEntries: [PackageContentEntry]
    ) {
        self.packageName = packageName
        self.packageKindLabel = packageKindLabel
        self.bundleIdentifier = bundleIdentifier
        self.shortVersion = shortVersion
        self.buildVersion = buildVersion
        self.minimumSystemVersion = minimumSystemVersion
        self.executableName = executableName
        self.totalSizeBytes = totalSizeBytes
        self.scannedFileCount = scannedFileCount
        self.isSizeCapped = isSizeCapped
        self.modifiedAt = modifiedAt
        self.readOnlyEntries = readOnlyEntries
    }
}

public enum PackageBundleInspector {
    public static func inspect(
        at packageURL: URL,
        maxScannedFiles: Int = 2_000,
        maxListedReadOnlyEntries: Int = 36
    ) -> PackageBundleSummary {
        let standardized = packageURL.standardizedFileURL
        let ext = standardized.pathExtension.lowercased()
        let kindLabel = classifyPackageKind(extensionLower: ext)
        let modDate = (try? standardized.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? Date()

        let bundle = Bundle(url: standardized)
        let infoDict: [String: Any]? = bundle?.infoDictionary
            ?? loadPlistDictionary(at: standardized.appendingPathComponent("Contents/Info.plist"))
            ?? loadPlistDictionary(at: standardized.appendingPathComponent("Info.plist"))

        let bundleID = (bundle?.bundleIdentifier) ?? (infoDict?["CFBundleIdentifier"] as? String)
        let shortVer = infoDict?["CFBundleShortVersionString"] as? String
        let buildVer = infoDict?["CFBundleVersion"] as? String
        let minOS = infoDict?["LSMinimumSystemVersion"] as? String
        let executable = infoDict?["CFBundleExecutable"] as? String

        let fm = FileManager.default
        var totalBytes: Int64 = 0
        var fileCount = 0
        var capped = false
        var shallowEntries: [PackageContentEntry] = []

        if let topItems = try? fm.contentsOfDirectory(
            at: standardized,
            includingPropertiesForKeys: [.isDirectoryKey, .fileSizeKey],
            options: [.skipsHiddenFiles]
        ) {
            let sortedTop = topItems.sorted {
                $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending
            }
            for topURL in sortedTop {
                let vals = try? topURL.resourceValues(forKeys: [.isDirectoryKey, .fileSizeKey])
                let isDir = vals?.isDirectory ?? false
                let size = Int64(vals?.fileSize ?? 0)
                if shallowEntries.count < maxListedReadOnlyEntries {
                    shallowEntries.append(
                        PackageContentEntry(
                            id: topURL.path,
                            relativePath: topURL.lastPathComponent + (isDir ? "/" : ""),
                            isDirectory: isDir,
                            fileSizeBytes: size
                        )
                    )
                }
                if isDir, shallowEntries.count < maxListedReadOnlyEntries,
                   let secondLevel = try? fm.contentsOfDirectory(
                       at: topURL,
                       includingPropertiesForKeys: [.isDirectoryKey, .fileSizeKey],
                       options: [.skipsHiddenFiles]
                   )
                {
                    let sortedSecond = secondLevel.sorted {
                        $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending
                    }
                    for subURL in sortedSecond.prefix(8) where shallowEntries.count < maxListedReadOnlyEntries {
                        let subVals = try? subURL.resourceValues(forKeys: [.isDirectoryKey, .fileSizeKey])
                        let subDir = subVals?.isDirectory ?? false
                        shallowEntries.append(
                            PackageContentEntry(
                                id: subURL.path,
                                relativePath: "\(topURL.lastPathComponent)/\(subURL.lastPathComponent)" + (subDir ? "/" : ""),
                                isDirectory: subDir,
                                fileSizeBytes: Int64(subVals?.fileSize ?? 0)
                            )
                        )
                    }
                }
            }
        }

        if let enumerator = fm.enumerator(
            at: standardized,
            includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey],
            options: []
        ) {
            while let item = enumerator.nextObject() as? URL {
                fileCount += 1
                if let vals = try? item.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
                   vals.isRegularFile == true
                {
                    totalBytes += Int64(vals.fileSize ?? 0)
                }
                if fileCount >= maxScannedFiles {
                    capped = true
                    break
                }
            }
        }

        return PackageBundleSummary(
            packageName: standardized.lastPathComponent,
            packageKindLabel: kindLabel,
            bundleIdentifier: bundleID,
            shortVersion: shortVer,
            buildVersion: buildVer,
            minimumSystemVersion: minOS,
            executableName: executable,
            totalSizeBytes: totalBytes,
            scannedFileCount: fileCount,
            isSizeCapped: capped,
            modifiedAt: modDate,
            readOnlyEntries: shallowEntries
        )
    }

    private static func classifyPackageKind(extensionLower ext: String) -> String {
        switch ext {
        case "fcpbundle": L10n.tr("Final Cut Pro 资源库包", "Final Cut Pro Library Bundle")
        case "app": L10n.tr("macOS 应用程序包", "macOS Application Bundle")
        case "xcodeproj": L10n.tr("Xcode 工程包", "Xcode Project Package")
        case "xcworkspace": L10n.tr("Xcode 工作区包", "Xcode Workspace Package")
        case "playground": L10n.tr("Swift Playground 包", "Swift Playground Package")
        case "framework", "xcframework": L10n.tr("原生框架包", "Native Framework Bundle")
        case "photoslibrary": L10n.tr("照片图库包", "Photos Library Package")
        default: L10n.tr("macOS 原子封装包", "macOS Package Bundle")
        }
    }

    private static func loadPlistDictionary(at plistURL: URL) -> [String: Any]? {
        guard let data = try? Data(contentsOf: plistURL),
              let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any]
        else {
            return nil
        }
        return plist
    }
}

// MARK: - 7. iCloud Placeholder Filename Helper

public enum ICloudPlaceholderNaming {
    public static func displayLogicalFileName(for rawName: String) -> String {
        if rawName.hasPrefix(".") && rawName.lowercased().hasSuffix(".icloud") && rawName.count > 8 {
            return String(rawName.dropFirst().dropLast(".icloud".count))
        }
        return rawName
    }
}

// MARK: - 8. Phase 2 Rich Non-Activating Preview SwiftUI Views

struct MarkdownRichPreviewCard: View {
    let fileURL: URL
    let snippet: DecodedTextSnippet
    let blocks: [MarkdownBlock]

    var body: some View {
        VStack(spacing: 0) {
            if snippet.isTruncated {
                let totalSizeStr = ByteCountFormatter.string(fromByteCount: snippet.totalFileBytes, countStyle: .file)
                HStack(spacing: 6) {
                    Image(systemName: "doc.text.magnifyingglass")
                        .font(.system(size: 11))
                        .foregroundStyle(.orange)
                    Text(
                        L10n.tr(
                            "大体积文档 (\(totalSizeStr)) · 已安全截取前 50KB 预览",
                            "Large document (\(totalSizeStr)) · Safely previewing first 50KB"
                        )
                    )
                        .font(.system(size: 10.5))
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button(L10n.tr("打开完整文件", "Open Full File")) {
                        NSWorkspace.shared.open(fileURL)
                    }
                    .controlSize(.mini)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 5)
                .background(Color.orange.opacity(0.12))
            }

            ScrollView {
                LazyVStack(alignment: .leading, spacing: 9) {
                    ForEach(blocks) { block in
                        renderBlock(block)
                    }
                }
                .padding(14)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    @ViewBuilder
    private func renderBlock(_ block: MarkdownBlock) -> some View {
        switch block {
        case .heading(_, let level, let text):
            VStack(alignment: .leading, spacing: 3) {
                inlineMarkdownText(text)
                    .font(.system(size: headingFontSize(for: level), weight: .bold))
                    .foregroundStyle(.primary)
                if level <= 2 {
                    Divider().opacity(0.45)
                }
            }
            .padding(.top, level <= 2 ? 4 : 1)

        case .codeBlock(_, let language, let code):
            VStack(alignment: .leading, spacing: 4) {
                if let language, !language.isEmpty {
                    HStack {
                        Text(language.uppercased())
                            .font(.system(size: 9.5, weight: .semibold, design: .monospaced))
                            .foregroundStyle(.secondary)
                        Spacer()
                    }
                }
                ScrollView(.horizontal, showsIndicators: false) {
                    Text(code)
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(.primary)
                        .textSelection(.enabled)
                }
            }
            .padding(9)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 7, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .strokeBorder(Color.secondary.opacity(0.22), lineWidth: 0.8)
            )

        case .table(_, let headers, let rows):
            ScrollView(.horizontal, showsIndicators: true) {
                VStack(alignment: .leading, spacing: 0) {
                    HStack(spacing: 0) {
                        ForEach(Array(headers.enumerated()), id: \.offset) { _, header in
                            Text(header)
                                .font(.system(size: 11, weight: .semibold))
                                .padding(.horizontal, 8)
                                .padding(.vertical, 5)
                                .frame(minWidth: 84, alignment: .leading)
                        }
                    }
                    .background(Color.accentColor.opacity(0.14))

                    ForEach(Array(rows.enumerated()), id: \.offset) { rowIdx, row in
                        Divider().opacity(0.35)
                        HStack(spacing: 0) {
                            ForEach(Array(row.enumerated()), id: \.offset) { _, cell in
                                inlineMarkdownText(cell)
                                    .font(.system(size: 11))
                                    .padding(.horizontal, 8)
                                    .padding(.vertical, 4.5)
                                    .frame(minWidth: 84, alignment: .leading)
                            }
                        }
                        .background(rowIdx.isMultiple(of: 2) ? Color.clear : Color.secondary.opacity(0.05))
                    }
                }
                .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .strokeBorder(Color.secondary.opacity(0.25), lineWidth: 0.8)
                )
            }

        case .blockquote(_, let text):
            HStack(alignment: .top, spacing: 8) {
                RoundedRectangle(cornerRadius: 1.5)
                    .fill(Color.accentColor.opacity(0.75))
                    .frame(width: 3)
                inlineMarkdownText(text)
                    .font(.system(size: 11.5))
                    .foregroundStyle(.secondary)
            }
            .padding(.vertical, 2)

        case .listItem(_, let orderedIndex, let checked, let text):
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                if let checked {
                    Image(systemName: checked ? "checkmark.square.fill" : "square")
                        .font(.system(size: 11))
                        .foregroundStyle(checked ? Color.accentColor : .secondary)
                } else if let orderedIndex {
                    Text("\(orderedIndex).")
                        .font(.system(size: 11.5, weight: .semibold, design: .monospaced))
                        .foregroundStyle(.secondary)
                } else {
                    Text("•")
                        .font(.system(size: 12, weight: .bold))
                        .foregroundStyle(.secondary)
                }
                inlineMarkdownText(text)
                    .font(.system(size: 12))
            }
            .padding(.leading, 4)

        case .thematicBreak:
            Divider().padding(.vertical, 3)

        case .paragraph(_, let text):
            inlineMarkdownText(text)
                .font(.system(size: 12))
                .lineSpacing(2.5)
        }
    }

    private func headingFontSize(for level: Int) -> CGFloat {
        switch level {
        case 1: 17
        case 2: 15
        case 3: 13.5
        case 4: 12.5
        default: 12
        }
    }

    private func inlineMarkdownText(_ raw: String) -> Text {
        let opts = AttributedString.MarkdownParsingOptions(interpretedSyntax: .inlineOnlyPreservingWhitespace)
        if let attr = try? AttributedString(markdown: raw, options: opts) {
            return Text(attr)
        }
        return Text(raw)
    }
}

struct SubtitleTimelinePreviewCard: View {
    let cues: [SubtitleCue]
    let encodingName: String
    var initialFilterKeyword: String = ""
    var allowInteractiveSearch: Bool = true
    @State private var filterKeyword: String = ""

    private var filteredCues: [SubtitleCue] {
        SRTSubtitleParser.filterCues(cues, matching: filterKeyword)
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Image(systemName: "captions.bubble.fill")
                    .font(.system(size: 12))
                    .foregroundStyle(Color.accentColor)
                Text(L10n.tr("共 \(cues.count) 条 · \(encodingName)", "\(cues.count) cues · \(encodingName)"))
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                Spacer(minLength: 4)
                if allowInteractiveSearch {
                    HStack(spacing: 4) {
                        Image(systemName: "magnifyingglass")
                            .font(.system(size: 10))
                            .foregroundStyle(.secondary)
                        TextField(L10n.tr("搜词高亮/过滤…", "Filter / highlight…"), text: $filterKeyword)
                            .textFieldStyle(.plain)
                            .font(.system(size: 11))
                            .frame(minWidth: 96, maxWidth: 150)
                        if !filterKeyword.isEmpty {
                            Button {
                                filterKeyword = ""
                            } label: {
                                Image(systemName: "xmark.circle.fill")
                                    .font(.system(size: 10))
                                    .foregroundStyle(.secondary)
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel(L10n.tr("清除字幕过滤关键词", "Clear subtitle filter"))
                        }
                    }
                    .padding(.horizontal, 7)
                    .padding(.vertical, 3)
                    .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                } else if !filterKeyword.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    Text(
                        L10n.tr(
                            "高亮：\(filterKeyword) (\(filteredCues.count))",
                            "Match: \(filterKeyword) (\(filteredCues.count))"
                        )
                    )
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(Color.accentColor)
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 7)
            .background(Color.secondary.opacity(0.07))

            Divider().opacity(0.4)

            if filteredCues.isEmpty {
                VStack(spacing: 6) {
                    Image(systemName: "text.magnifyingglass")
                        .font(.system(size: 22))
                        .foregroundStyle(.tertiary)
                    Text(
                        cues.isEmpty
                            ? L10n.tr("未解析到有效字幕时间轴条目", "No valid subtitle timeline cues found")
                            : L10n.tr("无匹配「\(filterKeyword)」的台词", "No subtitle lines match “\(filterKeyword)”")
                    )
                        .font(.system(size: 11.5))
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 6) {
                        ForEach(filteredCues) { cue in
                            VStack(alignment: .leading, spacing: 3) {
                                HStack(spacing: 6) {
                                    Text("#\(cue.sequenceNumber)")
                                        .font(.system(size: 10, weight: .bold, design: .monospaced))
                                        .foregroundStyle(Color.accentColor)
                                        .padding(.horizontal, 5)
                                        .padding(.vertical, 1.5)
                                        .background(Color.accentColor.opacity(0.14), in: RoundedRectangle(cornerRadius: 4))

                                    Text("\(cue.startTimecode) → \(cue.endTimecode)")
                                        .font(.system(size: 10.5, design: .monospaced))
                                        .foregroundStyle(.secondary)
                                    Spacer()
                                }
                                Text(SRTSubtitleParser.highlightedSubtitleText(cue.text, matching: filterKeyword))
                                    .font(.system(size: 12))
                                    .foregroundStyle(.primary)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                            }
                            .padding(.horizontal, 10)
                            .padding(.vertical, 7)
                            .background(Color.secondary.opacity(0.06), in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                        }
                    }
                    .padding(10)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .onAppear {
            if filterKeyword.isEmpty && !initialFilterKeyword.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                filterKeyword = initialFilterKeyword
            }
        }
        .onChange(of: initialFilterKeyword) { _, newKeyword in
            filterKeyword = newKeyword
        }
    }
}

struct MIDIPreviewCard: View {
    let fileName: String
    let summary: MIDISequenceSummary?
    let isPlayingInitial: Bool
    let onTogglePlayback: () -> Bool

    @State private var isPlaying: Bool = false

    var body: some View {
        VStack(spacing: 14) {
            Image(systemName: "pianokeys.inverse")
                .font(.system(size: 36))
                .foregroundStyle(Color.accentColor)

            Text(fileName)
                .font(.system(size: 13.5, weight: .semibold))
                .lineLimit(1)

            if let summary {
                HStack(spacing: 8) {
                    midiMetricPill(title: L10n.tr("速度", "Tempo"), value: "\(String(format: "%.1f", summary.tempoBPM)) BPM")
                    midiMetricPill(title: L10n.tr("拍号", "Meter"), value: summary.timeSignature)
                    midiMetricPill(
                        title: L10n.tr("音轨", "Tracks"),
                        value: L10n.tr("\(summary.trackCount) 轨", "\(summary.trackCount)")
                    )
                    midiMetricPill(title: L10n.tr("音符", "Notes"), value: "\(summary.noteEventCount)")
                }

                Text(
                    String(
                        format: L10n.tr(
                            "SMF 格式 %d · 分辨率 %d TPQN · 预计时长 %.1f 秒",
                            "SMF Format %d · %d TPQN · Est. Duration %.1fs"
                        ),
                        summary.format,
                        summary.ticksPerQuarterNote,
                        summary.estimatedDurationSeconds
                    )
                )
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(.secondary)
            } else {
                Text(L10n.tr("无法解析标准 MIDI 头部信息", "Unable to parse standard MIDI header"))
                    .font(.system(size: 11.5))
                    .foregroundStyle(.secondary)
            }

            Button {
                isPlaying = onTogglePlayback()
            } label: {
                Label(
                    isPlaying
                        ? L10n.tr("停止 MIDI 合成试听", "Stop MIDI Playback")
                        : L10n.tr("使用系统 DLS 音源试听", "Play with System DLS Synth"),
                    systemImage: isPlaying ? "stop.fill" : "play.fill"
                )
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.regular)
        }
        .padding(18)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .onAppear {
            isPlaying = isPlayingInitial
        }
    }

    private func midiMetricPill(title: String, value: String) -> some View {
        VStack(spacing: 2) {
            Text(title)
                .font(.system(size: 9.5))
                .foregroundStyle(.secondary)
            Text(value)
                .font(.system(size: 11.5, weight: .semibold, design: .monospaced))
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(Color.secondary.opacity(0.10), in: RoundedRectangle(cornerRadius: 7, style: .continuous))
    }
}

struct RAWImagePreviewCard: View {
    let fileURL: URL
    let metadata: RAWPhotoMetadata
    @State private var previewImage: NSImage?
    @State private var isRefiningFullPreview: Bool = true

    var body: some View {
        VStack(spacing: 0) {
            ZStack {
                if let previewImage {
                    Image(nsImage: previewImage)
                        .resizable()
                        .aspectRatio(contentMode: .fit)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .padding(8)
                } else {
                    VStack(spacing: 8) {
                        ProgressView()
                            .controlSize(.small)
                        Text(L10n.tr("正在异步解码相机 RAW 预览…", "Decoding Camera RAW preview asynchronously…"))
                            .font(.system(size: 11.5))
                            .foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                }

                if isRefiningFullPreview && previewImage != nil {
                    VStack {
                        HStack {
                            Spacer()
                            HStack(spacing: 4) {
                                ProgressView().controlSize(.mini)
                                Text(L10n.tr("高清补全中", "Refining HD"))
                                    .font(.system(size: 9.5))
                            }
                            .padding(.horizontal, 7)
                            .padding(.vertical, 3)
                            .background(.ultraThinMaterial, in: Capsule())
                            .padding(8)
                        }
                        Spacer()
                    }
                }
            }

            Divider().opacity(0.4)

            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    Image(systemName: "camera.aperture")
                        .font(.system(size: 11))
                        .foregroundStyle(Color.accentColor)
                    Text(
                        metadata.cameraDisplayName
                            ?? L10n.tr("相机 RAW 原始图像 (\(fileURL.pathExtension.uppercased()))", "Camera RAW Image (\(fileURL.pathExtension.uppercased()))")
                    )
                        .font(.system(size: 11.5, weight: .semibold))
                        .lineLimit(1)
                    if let lens = metadata.lensModel {
                        Text("· \(lens)")
                            .font(.system(size: 10.5))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                    Spacer()
                }

                if !metadata.shootingSummaryBadges.isEmpty {
                    HStack(spacing: 5) {
                        ForEach(metadata.shootingSummaryBadges, id: \.self) { badge in
                            Text(badge)
                                .font(.system(size: 10, weight: .medium, design: .monospaced))
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(Color.secondary.opacity(0.14), in: RoundedRectangle(cornerRadius: 4))
                        }
                    }
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(Color.secondary.opacity(0.06))
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .task(id: fileURL) {
            isRefiningFullPreview = true
            let url = fileURL
            // Stage 1: Instant embedded JPEG preview
            let embeddedCG = await Task.detached(priority: .userInitiated) {
                RAWImageInspector.decodeDownsampledRAWPreview(at: url, preferEmbeddedOnly: true, maxPixelDimension: 1200)
            }.value
            if Task.isCancelled { return }
            if let embeddedCG {
                previewImage = NSImage(cgImage: embeddedCG, size: NSSize(width: embeddedCG.width, height: embeddedCG.height))
            }
            // Stage 2: High-res downsampled RAW decode (bounded <= 1800px to respect < 250MB peak memory budget)
            let refinedCG = await Task.detached(priority: .utility) {
                RAWImageInspector.decodeDownsampledRAWPreview(at: url, preferEmbeddedOnly: false, maxPixelDimension: 1800)
            }.value
            if Task.isCancelled { return }
            if let refinedCG {
                previewImage = NSImage(cgImage: refinedCG, size: NSSize(width: refinedCG.width, height: refinedCG.height))
            }
            isRefiningFullPreview = false
        }
    }
}

struct PackageBundlePreviewCard: View {
    let summary: PackageBundleSummary
    let allowInteractiveReadOnlyInspect: Bool
    @State private var showReadOnlyContents: Bool = false

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                Image(systemName: "shippingbox.fill")
                    .font(.system(size: 28))
                    .foregroundStyle(.purple)

                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text(summary.packageName)
                            .font(.system(size: 13, weight: .semibold))
                            .lineLimit(1)
                        Text(summary.packageKindLabel)
                            .font(.system(size: 9.5, weight: .semibold))
                            .foregroundStyle(.purple)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 1.5)
                            .background(Color.purple.opacity(0.14), in: Capsule())
                    }

                    let sizeLabel = ByteCountFormatter.string(fromByteCount: summary.totalSizeBytes, countStyle: .file)
                    let prefix = summary.isSizeCapped ? "≥ " : ""
                    Text(
                        L10n.tr(
                            "体积：\(prefix)\(sizeLabel)（已扫描 \(summary.scannedFileCount) 项） · 受保护原子包，防止误展开破坏工程/签名",
                            "Size: \(prefix)\(sizeLabel) (\(summary.scannedFileCount) items scanned) · Protected bundle (read-only guard)"
                        )
                    )
                        .font(.system(size: 10.5))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Spacer()
            }
            .padding(.horizontal, 12)
            .padding(.top, 10)

            VStack(alignment: .leading, spacing: 4) {
                if let bundleID = summary.bundleIdentifier {
                    metadataRow("Bundle ID", bundleID)
                }
                if let ver = summary.shortVersion {
                    let buildSuffix = summary.buildVersion.map { " (\($0))" } ?? ""
                    metadataRow(L10n.tr("版本号", "Version"), "\(ver)\(buildSuffix)")
                }
                if let minOS = summary.minimumSystemVersion {
                    metadataRow(L10n.tr("最低系统要求", "Min macOS"), "macOS \(minOS)+")
                }
                if let exec = summary.executableName {
                    metadataRow(L10n.tr("主可执行文件", "Executable"), exec)
                }
            }
            .padding(.horizontal, 12)

            if allowInteractiveReadOnlyInspect && !summary.readOnlyEntries.isEmpty {
                Divider().opacity(0.4)
                HStack {
                    Toggle(
                        L10n.tr("只读检视包内部目录结构（禁止增删改移）", "Read-Only Inspect Package Contents (Mutations Disabled)"),
                        isOn: $showReadOnlyContents
                    )
                        .toggleStyle(.switch)
                        .controlSize(.mini)
                        .font(.system(size: 11, weight: .medium))
                    Spacer()
                }
                .padding(.horizontal, 12)

                if showReadOnlyContents {
                    ScrollView {
                        VStack(alignment: .leading, spacing: 3) {
                            ForEach(summary.readOnlyEntries) { entry in
                                HStack(spacing: 6) {
                                    Image(systemName: entry.isDirectory ? "folder" : "doc.text")
                                        .font(.system(size: 10.5))
                                        .foregroundStyle(entry.isDirectory ? .purple : .secondary)
                                        .frame(width: 14)
                                    Text(entry.relativePath)
                                        .font(.system(size: 11, design: .monospaced))
                                        .lineLimit(1)
                                    Spacer()
                                    if !entry.isDirectory {
                                        Text(ByteCountFormatter.string(fromByteCount: entry.fileSizeBytes, countStyle: .file))
                                            .font(.system(size: 9.5, design: .monospaced))
                                            .foregroundStyle(.tertiary)
                                    }
                                }
                                .padding(.horizontal, 10)
                                .padding(.vertical, 2)
                            }
                        }
                        .padding(.vertical, 4)
                    }
                    .background(Color.secondary.opacity(0.05))
                } else {
                    Spacer(minLength: 4)
                }
            } else {
                Spacer(minLength: 4)
            }
        }
        .padding(.bottom, 8)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    private func metadataRow(_ key: String, _ value: String) -> some View {
        HStack(spacing: 6) {
            Text("\(key)：")
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .frame(width: 84, alignment: .leading)
            Text(value)
                .font(.system(size: 11, design: .monospaced))
                .lineLimit(1)
        }
    }
}

struct ICloudPlaceholderPreviewCard: View {
    let node: FileNode
    let onDownloadRequested: ((URL) -> Void)?
    @State private var didRequestDownload: Bool = false

    var body: some View {
        let logicalName = ICloudPlaceholderNaming.displayLogicalFileName(for: node.name)
        let sizeStr = ByteCountFormatter.string(fromByteCount: node.fileSize, countStyle: .file)

        VStack(spacing: 12) {
            Image(systemName: didRequestDownload ? "arrow.down.circle.dotted" : "icloud.and.arrow.down")
                .font(.system(size: 34))
                .foregroundStyle(.blue)

            Text(logicalName)
                .font(.system(size: 13, weight: .semibold))
                .lineLimit(1)

            Text(
                L10n.tr(
                    "iCloud 云端占位文件（尚未下载至本机） · 大小 \(sizeStr)\n为避免静默消耗数 GB 流量，悬停与快速预览不会后台自动拉取原文件；拖出至外部应用时将通过 NSFilePromiseProvider 按需异步下载。",
                    "iCloud Placeholder (Not Downloaded Locally) · Size \(sizeStr)\nHover and Quick Preview never trigger silent background downloads; dragging out materializes on demand via NSFilePromiseProvider."
                )
            )
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 18)

            if didRequestDownload {
                Label(
                    L10n.tr("已向 iCloud Drive 请求按需下载…", "Requested on-demand download from iCloud Drive…"),
                    systemImage: "checkmark.circle.fill"
                )
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(.blue)
            } else {
                Button {
                    didRequestDownload = true
                    if let onDownloadRequested {
                        onDownloadRequested(node.url)
                    } else {
                        try? FileManager.default.startDownloadingUbiquitousItem(at: node.url)
                    }
                } label: {
                    Label(
                        L10n.tr("立即从 iCloud 下载到本地", "Download Now from iCloud"),
                        systemImage: "icloud.and.arrow.down.fill"
                    )
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}
