import Darwin
import Foundation

// MARK: MONOLITH — Local-first diagnostic logger shared across App, TelegramCore, and NSE.
// Strictly RFC 1918 / loopback LAN bridge (disabled by default; zero hardcoded LAN IPs).
public final class MonolithTelemetry {
    public static let shared = MonolithTelemetry()

    private static let enabledKey = "monolith.telemetry.enabled"
    private static let bridgeHostKey = "monolith.telemetry.bridgeHost"
    private static let maxRingBufferLines = 500
    private static let maxLogFileBytes = 512 * 1024
    private static let maxPendingNSEBytes = 128 * 1024
    private static let defaultPort = 8765

    private static let extensionSuffixes = [
        ".NotificationService",
        ".NotificationContent",
        ".Share",
        ".Widget",
        ".SiriIntents",
        ".BroadcastUpload",
    ]

    private let queue = DispatchQueue(label: "monolith.telemetry.queue", qos: .utility)
    private let defaultsLock = NSLock()
    private let baseAppBundleId: String
    private let appGroupName: String
    private let defaults: UserDefaults
    private let session: URLSession
    private let timeFormatter: DateFormatter

    private var processName: String = "App"
    private var ringBuffer: [String] = []
    private var pendingNetworkLines: [String] = []
    private var networkFlushScheduled = false

    private init() {
        let bundleId = Bundle.main.bundleIdentifier ?? "unknown"
        var derivedBase = bundleId
        for suffix in Self.extensionSuffixes {
            if derivedBase.hasSuffix(suffix) {
                derivedBase = String(derivedBase.dropLast(suffix.count))
                break
            }
        }
        self.baseAppBundleId = derivedBase
        self.appGroupName = "group.\(derivedBase)"
        self.defaults = UserDefaults(suiteName: self.appGroupName) ?? UserDefaults.standard

        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 1.5
        config.timeoutIntervalForResource = 2.0
        config.waitsForConnectivity = false
        self.session = URLSession(configuration: config)

        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "HH:mm:ss.SSS"
        self.timeFormatter = formatter
    }

    private func loadConfigOverrides() -> (enabled: Bool?, host: String?) {
        guard let dir = self.telemetryDirectoryURL() else {
            return (nil, nil)
        }
        let cfgURL = dir.appendingPathComponent("config.json")
        guard let data = try? Data(contentsOf: cfgURL),
              let obj = (try? JSONSerialization.jsonObject(with: data, options: [])) as? [String: Any] else {
            return (nil, nil)
        }
        return (obj["enabled"] as? Bool, obj["bridgeHost"] as? String)
    }

    private func saveConfigOverrides(enabled: Bool, host: String) {
        guard let dir = self.telemetryDirectoryURL() else {
            return
        }
        let cfgURL = dir.appendingPathComponent("config.json")
        let obj: [String: Any] = ["enabled": enabled, "bridgeHost": host]
        if let data = try? JSONSerialization.data(withJSONObject: obj, options: [.sortedKeys]) {
            try? data.write(to: cfgURL, options: .atomic)
        }
    }

    public var isEnabled: Bool {
        get {
            self.defaultsLock.lock()
            defer { self.defaultsLock.unlock() }
            if let fileVal = self.loadConfigOverrides().enabled {
                return fileVal
            }
            return self.defaults.bool(forKey: Self.enabledKey)
        }
        set {
            self.defaultsLock.lock()
            self.defaults.set(newValue, forKey: Self.enabledKey)
            let currentHost = self.loadConfigOverrides().host ?? self.defaults.string(forKey: Self.bridgeHostKey) ?? ""
            self.saveConfigOverrides(enabled: newValue, host: currentHost)
            self.defaultsLock.unlock()
        }
    }

    public var bridgeHost: String {
        get {
            self.defaultsLock.lock()
            defer { self.defaultsLock.unlock() }
            if let fileHost = self.loadConfigOverrides().host {
                return fileHost
            }
            return self.defaults.string(forKey: Self.bridgeHostKey) ?? ""
        }
        set {
            let trimmed = newValue.trimmingCharacters(in: .whitespacesAndNewlines)
            self.defaultsLock.lock()
            self.defaults.set(trimmed, forKey: Self.bridgeHostKey)
            let currentEnabled = self.loadConfigOverrides().enabled ?? self.defaults.bool(forKey: Self.enabledKey)
            self.saveConfigOverrides(enabled: currentEnabled, host: trimmed)
            self.defaultsLock.unlock()
        }
    }

    public func configure(processName: String) {
        self.queue.async {
            let changed = self.processName != processName
            self.processName = processName
            if changed {
                let line = self.formatLine(tag: "BOOT", "process=\(processName) base=\(self.baseAppBundleId) group=\(self.appGroupName)")
                self.recordLocked(line, writePendingForNSE: processName == "NSE")
            }
            if processName == "App" {
                self.flushPendingNSELogsLocked()
            }
        }
    }

    public func log(tag: String, _ message: String) {
        self.queue.async {
            let line = self.formatLine(tag: tag, message)
            self.recordLocked(line, writePendingForNSE: self.processName == "NSE")
        }
    }

    public func flushPendingNSELogs() {
        self.queue.async {
            self.flushPendingNSELogsLocked()
        }
    }

    public func recentLines(limit: Int = 200) -> [String] {
        return self.queue.sync {
            if self.ringBuffer.count <= limit {
                return self.ringBuffer
            }
            return Array(self.ringBuffer.suffix(limit))
        }
    }

    public func logBootEnvironment(bundleId: String, apiId: Int32, isAppStoreBuild: Bool) {
        self.queue.async {
            let appGroupUrl = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: self.appGroupName)
            let appGroupOk = appGroupUrl != nil
            let groupPath = appGroupUrl?.lastPathComponent ?? "nil"

            var provAps = "none"
            var provAppId = "none"
            var provTeam = "none"
            var provGroups = "none"
            var provFiltering = "none"
            var hasEmbedded = false

            if let provPath = Bundle.main.path(forResource: "embedded", ofType: "mobileprovision"),
               let rawData = try? Data(contentsOf: URL(fileURLWithPath: provPath)),
               let xmlData = Self.extractPlistXML(from: rawData),
               let plist = (try? PropertyListSerialization.propertyList(from: xmlData, options: [], format: nil)) as? [String: Any],
               let entitlements = plist["Entitlements"] as? [String: Any] {
                hasEmbedded = true
                if let aps = entitlements["aps-environment"] as? String {
                    provAps = aps
                }
                if let appId = entitlements["application-identifier"] as? String {
                    provAppId = appId
                }
                if let team = entitlements["com.apple.developer.team-identifier"] as? String {
                    provTeam = team
                }
                if let groups = entitlements["com.apple.security.application-groups"] as? [String] {
                    provGroups = groups.joined(separator: ",")
                }
                if let filtering = entitlements["com.apple.developer.usernotifications.filtering"] as? Bool {
                    provFiltering = filtering ? "true" : "false"
                }
            }

            let line = self.formatLine(
                tag: "BOOT",
                "bundle=\(bundleId) apiId=\(apiId) appStore=\(isAppStoreBuild) appGroupOk=\(appGroupOk) groupDir=\(groupPath) embeddedProv=\(hasEmbedded) provAps=\(provAps) provAppId=\(provAppId) provTeam=\(provTeam) provGroups=[\(provGroups)] provFiltering=\(provFiltering)"
            )
            self.recordLocked(line, writePendingForNSE: false)
        }
    }

    private func formatLine(tag: String, _ message: String) -> String {
        let ts = self.timeFormatter.string(from: Date())
        let cleanMsg = message.replacingOccurrences(of: "\n", with: " ")
        return "[\(ts)] [\(self.processName)] [\(tag)] \(cleanMsg)"
    }

    private func recordLocked(_ line: String, writePendingForNSE: Bool) {
        self.ringBuffer.append(line)
        if self.ringBuffer.count > Self.maxRingBufferLines {
            self.ringBuffer.removeFirst(self.ringBuffer.count - Self.maxRingBufferLines)
        }

        if let dir = self.telemetryDirectoryURL() {
            let liveFile = dir.appendingPathComponent("monolith_live.log")
            self.appendLine(line, to: liveFile, maxBytes: Self.maxLogFileBytes)
            if writePendingForNSE {
                let nseFile = dir.appendingPathComponent("nse_pending.log")
                self.appendLine(line, to: nseFile, maxBytes: Self.maxPendingNSEBytes)
            }
        }

        if self.isEnabled, let url = self.validatedLogEndpointURL() {
            self.pendingNetworkLines.append(line)
            if self.pendingNetworkLines.count > Self.maxRingBufferLines {
                self.pendingNetworkLines.removeFirst(self.pendingNetworkLines.count - Self.maxRingBufferLines)
            }
            if writePendingForNSE {
                self.flushNetworkLocked(to: url)
            } else if !self.networkFlushScheduled {
                self.networkFlushScheduled = true
                self.queue.asyncAfter(deadline: .now() + 0.35) {
                    self.networkFlushScheduled = false
                    if self.isEnabled, let flushURL = self.validatedLogEndpointURL() {
                        self.flushNetworkLocked(to: flushURL)
                    } else {
                        self.pendingNetworkLines.removeAll()
                    }
                }
            }
        }
    }

    private func flushPendingNSELogsLocked() {
        guard let dir = self.telemetryDirectoryURL() else {
            return
        }
        let nseFile = dir.appendingPathComponent("nse_pending.log")
        guard let data = try? Data(contentsOf: nseFile),
              !data.isEmpty,
              let text = String(data: data, encoding: .utf8) else {
            return
        }
        try? FileManager.default.removeItem(at: nseFile)

        let lines = text.split(separator: "\n").map(String.init).filter { !$0.isEmpty }
        guard !lines.isEmpty else {
            return
        }
        for line in lines {
            self.ringBuffer.append(line)
        }
        if self.ringBuffer.count > Self.maxRingBufferLines {
            self.ringBuffer.removeFirst(self.ringBuffer.count - Self.maxRingBufferLines)
        }
        if self.isEnabled, let url = self.validatedLogEndpointURL() {
            self.postBody(lines.joined(separator: "\n") + "\n", to: url)
        }
    }

    private func flushNetworkLocked(to url: URL) {
        guard !self.pendingNetworkLines.isEmpty else {
            return
        }
        let payload = self.pendingNetworkLines.joined(separator: "\n") + "\n"
        self.pendingNetworkLines.removeAll()
        self.postBody(payload, to: url)
    }

    private func postBody(_ body: String, to url: URL) {
        guard let data = body.data(using: .utf8) else {
            return
        }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("text/plain; charset=utf-8", forHTTPHeaderField: "Content-Type")
        request.httpBody = data
        let task = self.session.dataTask(with: request) { _, _, _ in }
        task.resume()
    }

    private func telemetryDirectoryURL() -> URL? {
        guard let groupURL = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: self.appGroupName) else {
            return nil
        }
        let dir = groupURL.appendingPathComponent("monolith-telemetry", isDirectory: true)
        if !FileManager.default.fileExists(atPath: dir.path) {
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true, attributes: nil)
        }
        return dir
    }

    private func appendLine(_ line: String, to fileURL: URL, maxBytes: Int) {
        guard let data = (line + "\n").data(using: .utf8) else {
            return
        }
        let fm = FileManager.default
        if fm.fileExists(atPath: fileURL.path) {
            if let attrs = try? fm.attributesOfItem(atPath: fileURL.path),
               let size = attrs[.size] as? Int,
               size > maxBytes,
               let existing = try? Data(contentsOf: fileURL) {
                let keepCount = maxBytes / 2
                let tail = existing.suffix(keepCount)
                try? (Data(tail) + data).write(to: fileURL, options: .atomic)
                return
            }
            if let handle = try? FileHandle(forWritingTo: fileURL) {
                handle.seekToEndOfFile()
                handle.write(data)
                try? handle.close()
                return
            }
        }
        try? data.write(to: fileURL, options: .atomic)
    }

    private func validatedLogEndpointURL() -> URL? {
        let raw = self.bridgeHost
        guard !raw.isEmpty else {
            return nil
        }
        var hostPart = raw
        if hostPart.lowercased().hasPrefix("http://") {
            hostPart = String(hostPart.dropFirst("http://".count))
        }
        if hostPart.lowercased().hasPrefix("https://") {
            return nil
        }
        if let slash = hostPart.firstIndex(of: "/") {
            hostPart = String(hostPart[..<slash])
        }
        let components = hostPart.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false)
        guard let hostSub = components.first, !hostSub.isEmpty else {
            return nil
        }
        let host = String(hostSub)
        var port = Self.defaultPort
        if components.count == 2 {
            guard let parsedPort = Int(components[1]), (1...65535).contains(parsedPort) else {
                return nil
            }
            port = parsedPort
        }
        guard Self.isAllowedLANHost(host) else {
            return nil
        }
        return URL(string: "http://\(host):\(port)/log")
    }

    private static func isAllowedLANHost(_ host: String) -> Bool {
        let lower = host.lowercased()
        if lower == "localhost" || lower == "127.0.0.1" {
            return true
        }
        var addr = in_addr()
        guard lower.withCString({ inet_pton(AF_INET, $0, &addr) }) == 1 else {
            return false
        }
        let ip = UInt32(bigEndian: addr.s_addr)
        let b0 = (ip >> 24) & 0xFF
        let b1 = (ip >> 16) & 0xFF
        if b0 == 10 {
            return true
        }
        if b0 == 192 && b1 == 168 {
            return true
        }
        if b0 == 172 && (16...31).contains(b1) {
            return true
        }
        return false
    }

    private static func extractPlistXML(from data: Data) -> Data? {
        let startMarker = Data("<?xml".utf8)
        let endMarker = Data("</plist>".utf8)
        guard let startRange = data.range(of: startMarker),
              let endRange = data.range(of: endMarker, in: startRange.lowerBound..<data.endIndex) else {
            return nil
        }
        return data.subdata(in: startRange.lowerBound..<endRange.upperBound)
    }
}
