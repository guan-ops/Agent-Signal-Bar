import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

enum CostUsageJsonl {
    struct Line {
        let bytes: Data
        let wasTruncated: Bool
        let startOffset: Int64
        let endOffset: Int64
    }

    /// Keep only bounded routing fields. They can follow a large message.
    /// Never take counters or instructions from an oversized record.
    struct OversizedObject {
        private(set) var type: String?
        private(set) var timestamp: String?
        private var payload: [String: String] = [:]
        private var info: [String: String] = [:]
        private var settings: [String: String] = [:]
        var payloadType: String? { payload["type"] }
        var context: [String: Any] {
            var result: [String: Any] = payload
            if !info.isEmpty { result["info"] = info }
            if !settings.isEmpty { result["thread_settings"] = settings }
            return result
        }
        private var depth = 0
        private var quoted = false
        private var escaped = false
        private var inPayload = false
        private var nested: String?
        private var readingKey = true
        private var key: String?
        private var capturing = false
        private var field = Data()

        private var relevant: Bool {
            depth == 1 || (depth == 2 && inPayload) || (depth == 3 && nested != nil)
        }

        private var resolved: Bool {
            switch type {
            case nil, "turn_context", "thread_settings_applied": return false
            case "event_msg":
                switch payloadType {
                case nil, "task_started", "thread_settings_applied": return false
                case "token_count": return timestamp != nil
                default: return true
                }
            default: return true
            }
        }

        private var wanted: Bool {
            if depth == 1 { return key == "type" || key == "timestamp" }
            switch key {
            case "type", "model", "model_name", "id", "turn_id", "turnId", "thread_id", "service_tier": return true
            default: return false
            }
        }

        private mutating func store(_ value: String) {
            guard let key else { return }
            if depth == 1 {
                if key == "type" { type = value }
                if key == "timestamp" { timestamp = value }
            } else if depth == 2 { payload[key] = value }
            else if nested == "info" { info[key] = value }
            else if nested == "thread_settings" { settings[key] = value }
        }

        mutating func read(_ bytes: UnsafeBufferPointer<UInt8>) {
            guard !resolved else { return }
            for byte in bytes {
                if quoted {
                    if capturing && field.count <= 128 { field.append(byte) }
                    if escaped { escaped = false }
                    else if byte == 0x5c { escaped = true }
                    else if byte == 0x22 {
                        quoted = false
                        if capturing && field.count <= 128 {
                            let value = try? JSONDecoder().decode(String.self, from: field)
                            if readingKey { key = value }
                            else if let value { store(value) }
                            if resolved { return }
                        }
                    }
                    continue
                }
                switch byte {
                case 0x22:
                    quoted = true
                    capturing = relevant && (readingKey || wanted)
                    if capturing {
                        field.removeAll(keepingCapacity: true)
                        field.append(byte)
                    }
                case 0x7b, 0x5b:
                    if depth == 1 {
                        inPayload = byte == 0x7b && !readingKey && key == "payload"
                    } else if depth == 2 && inPayload {
                        nested = byte == 0x7b && !readingKey && (key == "info" || key == "thread_settings")
                            ? key : nil
                    }
                    depth += 1
                    if relevant {
                        readingKey = true
                        key = nil
                    }
                case 0x7d, 0x5d:
                    if depth == 3 { nested = nil }
                    if depth == 2 { inPayload = false }
                    depth -= 1
                case 0x3a where relevant:
                    readingKey = false
                case 0x2c where relevant:
                    readingKey = true
                    key = nil
                case 0x6e where relevant && !readingKey && key == "service_tier":
                    store("") // Explicit null resets a previous priority tier.
                default: break
                }
            }
        }
    }

    @discardableResult
    static func scan(
        fileURL: URL,
        offset: Int64 = 0,
        maxLineBytes: Int,
        prefixBytes: Int,
        stopBeforeLine: ((Line) -> Bool)? = nil,
        onLine: (Line) -> Void) throws
        -> Int64
    {
        try self.scan(
            fileURL: fileURL,
            offset: offset,
            maxLineBytes: maxLineBytes,
            prefixBytes: prefixBytes,
            checkCancellation: nil,
            stopBeforeLine: stopBeforeLine,
            onLine: onLine)
    }

    @discardableResult
    static func scan(
        fileURL: URL,
        offset: Int64 = 0,
        maxLineBytes: Int,
        prefixBytes: Int,
        checkCancellation: (() throws -> Void)? = nil,
        stopBeforeOversizedObject: ((OversizedObject) -> Bool)? = nil,
        stopBeforeLine: ((Line) -> Bool)? = nil,
        onLine: (Line) -> Void) throws
        -> Int64
    {
        let handle = try FileHandle(forReadingFrom: fileURL)
        defer { try? handle.close() }

        let startOffset = max(0, offset)
        if startOffset > 0 {
            try handle.seek(toOffset: UInt64(startOffset))
        }

        var current = Data()
        current.reserveCapacity(4 * 1024)
        let limit = min(maxLineBytes, prefixBytes)
        var lineBytes = 0
        var truncated = false
        var oversized = OversizedObject()
        var bytesRead: Int64 = 0
        var lineStartOffset: Int64 = 0
        var stoppedOffset: Int64?

        func appendSegment(_ bytes: UnsafePointer<UInt8>, count: Int) {
            guard count > 0 else { return }
            lineBytes += count
            // CR belongs to the CRLF delimiter. If another byte arrives
            // before LF, the next segment will still mark the row oversized.
            let exceeds = lineBytes > limit && !(lineBytes - 1 == limit && bytes[count - 1] == 13)
            if stopBeforeOversizedObject != nil && exceeds {
                if !truncated {
                    current.withUnsafeBytes { oversized.read($0.bindMemory(to: UInt8.self)) }
                }
                oversized.read(UnsafeBufferPointer(start: bytes, count: count))
            }
            if current.count < prefixBytes {
                let appendCount = min(prefixBytes - current.count, count)
                if appendCount > 0 {
                    current.append(bytes, count: appendCount)
                }
            }
            if exceeds { truncated = true }
        }

        func flushLine(contentEndOffset: Int64) -> Bool {
            guard lineBytes > 0 else { return false }
            let line = Line(
                bytes: current,
                wasTruncated: truncated,
                startOffset: startOffset + lineStartOffset,
                endOffset: startOffset + contentEndOffset
            )
            if stopBeforeLine?(line) == true {
                stoppedOffset = startOffset + lineStartOffset
                return true
            }
            if truncated {
                if stopBeforeOversizedObject?(oversized) == true {
                    stoppedOffset = startOffset + lineStartOffset
                    return true
                }
                oversized = OversizedObject()
            }
            onLine(line)
            current.removeAll(keepingCapacity: true)
            lineBytes = 0
            truncated = false
            return false
        }

        while true {
            try checkCancellation?()
            let reachedEOF = try autoreleasepool {
                let chunk = try handle.read(upToCount: 256 * 1024) ?? Data()
                if chunk.isEmpty {
                    if truncated { _ = stopBeforeOversizedObject?(oversized) }
                    // Some existing Codex fixtures/files contain a complete
                    // final JSON object without a trailing newline. Consume it
                    // only when it is demonstrably complete; otherwise retain
                    // the line-start cursor for a later writer append.
                    if lineBytes > 0,
                       !truncated,
                       (try? JSONSerialization.jsonObject(with: current)) != nil {
                        _ = flushLine(contentEndOffset: bytesRead)
                    }
                    return true
                }

                try checkCancellation?()
                let chunkStartOffset = bytesRead
                bytesRead += Int64(chunk.count)
                chunk.withUnsafeBytes { rawBuffer in
                    guard let base = rawBuffer.bindMemory(to: UInt8.self).baseAddress else { return }
                    var segmentStart = 0
                    while segmentStart < rawBuffer.count {
                        // Skip payload bytes with the system's vectorized search,
                        // including bytes beyond the retained line prefix.
                        #if canImport(Darwin) || canImport(Glibc)
                        guard let newline = memchr(
                            base.advanced(by: segmentStart), 0x0A,
                            rawBuffer.count - segmentStart) else { break }
                        let index = base.distance(to: newline.assumingMemoryBound(to: UInt8.self))
                        #else
                        var index = segmentStart
                        while index < rawBuffer.count, base[index] != 0x0A { index += 1 }
                        guard index < rawBuffer.count else { break }
                        #endif
                        appendSegment(base.advanced(by: segmentStart), count: index - segmentStart)
                        if flushLine(contentEndOffset: chunkStartOffset + Int64(index)) {
                            return
                        }
                        lineStartOffset = chunkStartOffset + Int64(index + 1)
                        segmentStart = index + 1
                    }
                    if stoppedOffset == nil, segmentStart < rawBuffer.count {
                        appendSegment(base.advanced(by: segmentStart), count: rawBuffer.count - segmentStart)
                    }
                }
                return stoppedOffset != nil
            }
            if reachedEOF { break }
            try checkCancellation?()
        }

        if let stoppedOffset {
            return stoppedOffset
        }
        // JSONL writers commonly append a record in more than one write. Keep
        // the cursor at the beginning of an unterminated line so the next scan
        // re-reads the complete record instead of starting in its middle.
        if lineBytes > 0 {
            return startOffset + lineStartOffset
        }
        return startOffset + bytesRead
    }
}
