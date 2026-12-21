import Foundation

/// Hot-reloading personal ASR hotwords list backed by a JSON file.
public final class UserDictionary: @unchecked Sendable {
    public let url: URL
    private let onError: (@Sendable (String) -> Void)?
    private let lock = NSLock()

    private var lastModified: Date?
    private var enabled = false
    private var hotwords: [String] = []

    private struct DiskPayload: Decodable {
        let enabled: Bool?
        let hotwords: [String]?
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

            lock.withLock {
                lastModified = mtime
                enabled = isEnabled
                hotwords = cleanedHotwords
            }
            return true
        } catch {
            onError?("[dict] 读取热词文件失败 (\(url.path)): \(error.localizedDescription)")
            return false
        }
    }

    public func count() -> Int {
        lock.withLock { enabled ? hotwords.count : 0 }
    }

    public func hotwordsString() -> String {
        hotwordsList().joined(separator: ", ")
    }

    public func hotwordsList(limit: Int? = nil) -> [String] {
        _ = reload()
        return lock.withLock {
            guard enabled, !hotwords.isEmpty else { return [] }
            if let limit {
                return Array(hotwords.prefix(max(0, limit)))
            }
            return hotwords
        }
    }

    /// Creates a starter hotwords file if one does not already exist.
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
          ]
        }
        """
        try? template.write(to: url, atomically: true, encoding: .utf8)
    }
}
