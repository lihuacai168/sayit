import Foundation

/// Hot-reloading personal text replacement rules and ASR hotwords backed by a JSON file.
public final class UserDictionary: @unchecked Sendable {
    public let url: URL
    private let onError: (@Sendable (String) -> Void)?
    private let lock = NSLock()

    private var lastModified: Date?
    private var enabled = false
    private var regex: NSRegularExpression?
    private var lookup: [String: String] = [:]
    private var hotwords: [String] = []

    private struct DiskPayload: Decodable {
        let enabled: Bool?
        let hotwords: [String]?
        let replacements: [String: String]?
    }

    public init(url: URL, onError: (@Sendable (String) -> Void)? = nil) {
        self.url = url
        self.onError = onError
        _ = reload(force: true)
    }

    @discardableResult
    public func reload(force: Bool = false) -> Bool {
        do {
            guard FileManager.default.fileExists(atPath: url.path) else {
                lock.withLock {
                    lastModified = nil
                    regex = nil
                    lookup = [:]
                    hotwords = []
                    enabled = false
                }
                return false
            }

            let attrs = try FileManager.default.attributesOfItem(atPath: url.path)
            let mtime = attrs[.modificationDate] as? Date
            let unchanged = lock.withLock { !force && mtime != nil && mtime == lastModified }
            if unchanged { return false }

            let data = try Data(contentsOf: url)
            let decoded = try JSONDecoder().decode(DiskPayload.self, from: data)
            let isEnabled = decoded.enabled ?? true
            let cleanedHotwords = (decoded.hotwords ?? [])
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }

            var cleanedReplacements: [String: String] = [:]
            var lowerLookup: [String: String] = [:]
            for (k, v) in decoded.replacements ?? [:] {
                guard !k.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { continue }
                cleanedReplacements[k] = v
                lowerLookup[k.lowercased()] = v
            }

            var compiled: NSRegularExpression?
            if !cleanedReplacements.isEmpty {
                let sortedKeys = cleanedReplacements.keys.sorted { $0.count > $1.count }
                let pattern = sortedKeys.map { NSRegularExpression.escapedPattern(for: $0) }.joined(separator: "|")
                compiled = try NSRegularExpression(pattern: pattern, options: [.caseInsensitive])
            }

            lock.withLock {
                lastModified = mtime
                enabled = isEnabled
                lookup = lowerLookup
                regex = compiled
                hotwords = cleanedHotwords
            }
            return true
        } catch {
            onError?("[dict] 读取词典失败 (\(url.path)): \(error.localizedDescription)")
            return false
        }
    }

    public func apply(to text: String) -> String {
        _ = reload()
        let (isEnabled, compiled, map) = lock.withLock { (enabled, regex, lookup) }
        guard isEnabled, let compiled else { return text }

        let nsText = text as NSString
        let matches = compiled.matches(in: text, range: NSRange(location: 0, length: nsText.length))
        guard !matches.isEmpty else { return text }

        var result = text
        for match in matches.reversed() {
            guard let range = Range(match.range, in: result) else { continue }
            let matched = String(result[range])
            if let replacement = map[matched.lowercased()] {
                result.replaceSubrange(range, with: replacement)
            }
        }
        return result
    }

    public func count() -> Int {
        lock.withLock { enabled ? lookup.count : 0 }
    }

    public func hotwordsString() -> String {
        _ = reload()
        return lock.withLock {
            guard enabled, !hotwords.isEmpty else { return "" }
            return hotwords.joined(separator: ", ")
        }
    }

    /// Creates a starter dictionary file if one does not already exist.
    public static func ensureDefaultFile(at url: URL) {
        guard !FileManager.default.fileExists(atPath: url.path) else { return }
        let dir = url.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let template = """
        {
          "enabled": false,
          "hotwords": [
            "Gemini",
            "Claude",
            "Swift",
            "MLX"
          ],
          "replacements": {
            "sense voice": "SenseVoice"
          }
        }
        """
        try? template.write(to: url, atomically: true, encoding: .utf8)
    }
}
