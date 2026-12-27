import Foundation

enum ClaudeProjectHeader {
    /// Ignore empty placeholders without normalizing a real, opaque ID.
    static func isBlankID(_ id: String) -> Bool { id.allSatisfy(\.isWhitespace) }

    static func sessionID(in object: [String: Any]) -> String? {
        func valid(_ value: Any?) -> String? {
            guard let id = value as? String, !isBlankID(id) else { return nil }
            return id
        }
        if let id = valid(object["sessionId"]) ?? valid(object["session_id"]) { return id }
        if let id = valid((object["metadata"] as? [String: Any])?["sessionId"]) { return id }
        let message = object["message"] as? [String: Any]
        return valid((message?["metadata"] as? [String: Any])?["sessionId"])
    }

    static func read(_ path: String, _ sessionID: String?) -> String? {
        read(path, sessionID, anySession: sessionID == nil)
    }

    /// An anonymous usage row belongs to its file group, never to a named session.
    static func readForUsage(_ path: String, _ sessionID: String?) -> String? {
        read(path, sessionID, anySession: false)
    }

    /// Bounded metadata read; never decode the project directory name into a speculative path.
    private static func read(_ path: String, _ sessionID: String?, anySession: Bool) -> String? {
        autoreleasepool {
            guard let handle = try? FileHandle(forReadingFrom: URL(fileURLWithPath: path)) else { return nil }
            defer { try? handle.close() }
            guard let data = try? handle.read(upToCount: 65_536) else { return nil }
            return data.withUnsafeBytes { (bytes: UnsafeRawBufferPointer) -> String? in
                var start = 0
                while start < bytes.count {
                    let end = bytes[start...].firstIndex(of: 10) ?? bytes.count
                    defer { start = end + 1 }
                    guard start < end,
                          let object = (try? JSONSerialization.jsonObject(with: Data(bytes[start..<end]))) as? [String: Any],
                          anySession || Self.sessionID(in: object) == sessionID,
                          let cwd = object["cwd"] as? String, cwd.hasPrefix("/"), !cwd.contains("\0") else { continue }
                    return URL(fileURLWithPath: cwd).standardizedFileURL.path
                }
                return nil
            }
        }
    }
}
