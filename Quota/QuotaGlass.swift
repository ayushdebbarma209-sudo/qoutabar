import SwiftUI
import Combine
import ServiceManagement
import SQLite3

struct Limit: Identifiable, Sendable {
    var id: String { name }
    let name: String
    let left: Double
    let reset: Date
    var unlimited: Bool = false
}

struct ProviderSection: Identifiable, Sendable {
    let id: String
    let title: String
    var badge: String?
    var stamp: Date?
    var limits: [Limit] = []
    var note: String?
    var isAvailable = false
}

struct Agent: Identifiable, Sendable {
    let id: String
    let detail: String
    let kind: String
}

struct Snapshot: Sendable {
    var sections: [ProviderSection] = []
    var agents: [Agent] = []
    var updatedAt = Date()
}

// MARK: - Formatting & Process Helpers

func countdown(_ date: Date, _ now: Date) -> String {
    let minutes = Int(ceil(date.timeIntervalSince(now) / 60))
    if minutes <= 0 { return "Reset due" }
    if minutes >= 1440 { return "\(minutes / 1440)d \(minutes / 60 % 24)h" }
    if minutes >= 60 { return "\(minutes / 60)h \(minutes % 60)m" }
    return "\(minutes)m"
}

func formatTokens(_ count: Int64) -> String {
    if count >= 1_000_000 { return String(format: "%.1fM", Double(count) / 1_000_000) }
    if count >= 1_000 { return String(format: "%.1fK", Double(count) / 1_000) }
    return "\(count)"
}

func parseISO8601(_ value: String) -> Date? {
    let fractional = ISO8601DateFormatter()
    fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    if let date = fractional.date(from: value) { return date }

    let standard = ISO8601DateFormatter()
    standard.formatOptions = [.withInternetDateTime]
    if let date = standard.date(from: value) { return date }

    let day = DateFormatter()
    day.locale = Locale(identifier: "en_US_POSIX")
    day.timeZone = TimeZone(secondsFromGMT: 0)
    day.dateFormat = "yyyy-MM-dd"
    return day.date(from: value)
}

func iso8601String(_ date: Date) -> String {
    let formatter = ISO8601DateFormatter()
    formatter.formatOptions = [.withInternetDateTime]
    return formatter.string(from: date)
}

func findExecutable(named name: String, extraPaths: [String] = []) -> String? {
    let manager = FileManager.default
    let pathEntries = (ProcessInfo.processInfo.environment["PATH"] ?? "")
        .split(separator: ":")
        .map { String($0) + "/" + name }
    for candidate in extraPaths + pathEntries {
        if manager.isExecutableFile(atPath: candidate) {
            return candidate
        }
    }
    return nil
}

func runCommand(_ executable: String, arguments: [String], timeout: TimeInterval = 5.0) -> (status: Int32, stdout: Data, stderr: Data) {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: executable)
    process.arguments = arguments
    var env = ProcessInfo.processInfo.environment
    let basePath = env["PATH"] ?? "/usr/bin:/bin:/usr/sbin:/sbin"
    env["PATH"] = "/opt/homebrew/bin:/usr/local/bin:" + basePath
    process.environment = env

    let outPipe = Pipe()
    let errPipe = Pipe()
    process.standardOutput = outPipe
    process.standardError = errPipe

    do {
        try process.run()
    } catch {
        return (-1, Data(), Data(error.localizedDescription.utf8))
    }

    let semaphore = DispatchSemaphore(value: 0)
    process.terminationHandler = { _ in semaphore.signal() }

    if semaphore.wait(timeout: .now() + timeout) == .timedOut {
        process.terminate()
        _ = semaphore.wait(timeout: .now() + 0.5)
        return (-2, Data(), Data("Timed out".utf8))
    }

    let stdout = outPipe.fileHandleForReading.readDataToEndOfFile()
    let stderr = errPipe.fileHandleForReading.readDataToEndOfFile()
    return (process.terminationStatus, stdout, stderr)
}

// MARK: - Codex Provider

enum CodexReader {
    static func read() -> ProviderSection {
        let home = ProcessInfo.processInfo.environment["CODEX_HOME"].flatMap {
            $0.isEmpty ? nil : URL(fileURLWithPath: $0)
        } ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".codex")
        let sessions = home.appendingPathComponent("sessions")
        return readSessions(in: sessions)
    }

    static func readSessions(in root: URL) -> ProviderSection {
        let manager = FileManager.default
        let files = manager.enumerator(at: root, includingPropertiesForKeys: [.contentModificationDateKey])
        var candidates: [(URL, Date)] = []
        while let file = files?.nextObject() as? URL {
            guard file.pathExtension == "jsonl",
                  let date = try? file.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
            else { continue }
            candidates.append((file, date))
        }

        var latestStamp: Date?
        var allLimits: [Limit] = []
        var planBadge: String?
        let marker = Data("\"rate_limits\"".utf8)

        for (file, modified) in candidates.sorted(by: { $0.1 > $1.1 }).prefix(12) {
            if let stamp = latestStamp, modified < stamp { break }
            guard let handle = try? FileHandle(forReadingFrom: file) else { continue }
            defer { try? handle.close() }
            guard let size = try? handle.seekToEnd() else { continue }

            // Read backwards so large tool outputs cannot hide the last usage event.
            var end = size
            var fragment = Data()
            scan: while end > 0 {
                let count = min(end, 512 * 1024)
                end -= count
                guard (try? handle.seek(toOffset: end)) != nil,
                      var chunk = try? handle.read(upToCount: Int(count)) else { break }
                chunk.append(fragment)
                let lines = chunk.split(separator: 10, omittingEmptySubsequences: false)
                let partial = end > 0 ? 1 : 0
                fragment = lines[0].count <= 4_000_000 ? Data(lines[0]) : Data()
                for line in lines.dropFirst(partial).reversed() {
                    guard line.range(of: marker) != nil,
                          let event = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
                          let time = event["timestamp"] as? String,
                          let stamp = parseISO8601(time),
                          let payload = event["payload"] as? [String: Any],
                          let rates = payload["rate_limits"] as? [String: Any],
                          rates["limit_id"] as? String == "codex",
                          stamp > (latestStamp ?? .distantPast) else { continue }

                    let windows = ["primary", "secondary"].compactMap { key -> Limit? in
                        guard let window = rates[key] as? [String: Any],
                              let used = window["used_percent"] as? Double,
                              let end = window["resets_at"] as? Double,
                              let length = window["window_minutes"] as? Int else { return nil }
                        let base = length == 10080 ? "Weekly" : length % 60 == 0 ? "\(length / 60)-hour" : "\(length) min"
                        return Limit(
                            name: base,
                            left: min(100, max(0, 100 - used)),
                            reset: Date(timeIntervalSince1970: end)
                        )
                    }
                    guard !windows.isEmpty else { continue }

                    latestStamp = stamp
                    allLimits = windows.sorted { $0.reset > $1.reset }
                    planBadge = (rates["plan_type"] as? String).flatMap { $0.isEmpty ? nil : $0.capitalized }
                    break scan
                }
            }
        }

        let installed = manager.fileExists(atPath: root.deletingLastPathComponent().path)
            || manager.fileExists(atPath: "/Applications/ChatGPT.app")

        return ProviderSection(
            id: "codex",
            title: "Codex",
            badge: planBadge,
            stamp: latestStamp,
            limits: allLimits,
            note: allLimits.isEmpty ? "No recent local usage found" : nil,
            isAvailable: installed || !allLimits.isEmpty
        )
    }
}

// MARK: - GitHub Copilot Provider

enum CopilotReader {
    static func read() -> ProviderSection {
        let home = FileManager.default.homeDirectoryForCurrentUser
        let installed = FileManager.default.fileExists(atPath: home.appendingPathComponent(".copilot").path)

        guard let gh = findExecutable(named: "gh", extraPaths: [
            "/opt/homebrew/bin/gh",
            "/usr/local/bin/gh",
            "/usr/bin/gh"
        ]) else {
            return ProviderSection(
                id: "copilot",
                title: "GitHub Copilot",
                note: "Install gh and run 'gh auth login' for live quota",
                isAvailable: installed
            )
        }

        let result = runCommand(gh, arguments: ["api", "/copilot_internal/user"], timeout: 10.0)
        guard result.status == 0, !result.stdout.isEmpty else {
            let errText = String(data: result.stderr, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let note: String
            if errText.localizedCaseInsensitiveContains("auth") || errText.localizedCaseInsensitiveContains("401") || errText.localizedCaseInsensitiveContains("login") {
                note = "Run 'gh auth login' to sync live quota"
            } else if result.status == -2 {
                note = "Copilot API request timed out"
            } else {
                note = "Unable to sync Copilot quota"
            }
            return ProviderSection(
                id: "copilot",
                title: "GitHub Copilot",
                note: note,
                isAvailable: installed
            )
        }

        return parse(data: result.stdout, installed: true)
    }

    static func parse(data: Data, installed: Bool = true) -> ProviderSection {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return ProviderSection(
                id: "copilot",
                title: "GitHub Copilot",
                note: "Unexpected response from Copilot API",
                isAvailable: installed
            )
        }

        let sku = (root["access_type_sku"] as? String) ?? ""
        let planRaw = (root["copilot_plan"] as? String) ?? ""
        let badge: String? = sku.contains("free") ? "Free" : (planRaw.isEmpty ? nil : planRaw.capitalized)

        let defaultReset = (root["quota_reset_date_utc"] as? String).flatMap(parseISO8601)
            ?? (root["quota_reset_date"] as? String).flatMap(parseISO8601)
            ?? Date().addingTimeInterval(86400 * 30)

        let snapshots = root["quota_snapshots"] as? [String: Any] ?? [:]
        let buckets: [(key: String, title: String)] = [
            ("chat", "Chat"),
            ("completions", "Completions"),
            ("premium_interactions", "Premium")
        ]

        var limits: [Limit] = []
        var latestStamp: Date?

        for (key, title) in buckets {
            guard let item = snapshots[key] as? [String: Any] else { continue }
            let hasQuota = item["has_quota"] as? Bool ?? false
            let unlimited = item["unlimited"] as? Bool ?? false
            let entitlement = (item["entitlement"] as? NSNumber)?.intValue ?? 0
            guard hasQuota || unlimited || entitlement > 0 else { continue }

            let remaining = (item["remaining"] as? NSNumber)?.intValue ?? 0
            let percent = (item["percent_remaining"] as? NSNumber)?.doubleValue ?? (unlimited ? 100.0 : 0.0)
            let reset = (item["quota_reset_at"] as? NSNumber).flatMap {
                $0.doubleValue > 0 ? Date(timeIntervalSince1970: $0.doubleValue) : nil
            } ?? defaultReset

            if let stampStr = item["timestamp_utc"] as? String, let stamp = parseISO8601(stampStr) {
                if latestStamp == nil || stamp > latestStamp! { latestStamp = stamp }
            }

            let label = unlimited
                ? "\(title) (Unlimited)"
                : (entitlement > 0 ? "\(title) (\(remaining)/\(entitlement))" : title)

            limits.append(Limit(
                name: label,
                left: unlimited ? 100 : min(100, max(0, percent)),
                reset: reset,
                unlimited: unlimited
            ))
        }

        return ProviderSection(
            id: "copilot",
            title: "GitHub Copilot",
            badge: badge,
            stamp: latestStamp ?? Date(),
            limits: limits,
            note: limits.isEmpty ? "No active quota buckets" : nil,
            isAvailable: installed || !limits.isEmpty
        )
    }
}

// MARK: - Claude Provider

enum ClaudeReader {
    static func read() -> ProviderSection {
        let fm = FileManager.default
        let supportDir = fm.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/Claude")
        let historyFile = supportDir.appendingPathComponent("plan-usage-history.json")
        let installed = fm.fileExists(atPath: "/Applications/Claude.app")
            || fm.fileExists(atPath: supportDir.path)
            || fm.fileExists(atPath: fm.homeDirectoryForCurrentUser.appendingPathComponent(".claude").path)

        guard let data = try? Data(contentsOf: historyFile) else {
            return ProviderSection(
                id: "claude",
                title: "Claude",
                note: installed ? "Open Claude usage menu to cache quota" : nil,
                isAvailable: installed
            )
        }

        return parse(data: data, installed: installed)
    }

    static func parse(data: Data, installed: Bool = true) -> ProviderSection {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let samples = root["samples"] as? [[String: Any]] else {
            return ProviderSection(
                id: "claude",
                title: "Claude",
                note: "Claude usage cache unreadable",
                isAvailable: installed
            )
        }

        let sorted = samples.sorted {
            (($0["t"] as? NSNumber)?.doubleValue ?? 0) > (($1["t"] as? NSNumber)?.doubleValue ?? 0)
        }

        var latestStamp: Date?
        var limits: [Limit] = []

        if let latest = sorted.first {
            if let ms = (latest["t"] as? NSNumber)?.doubleValue, ms > 0 {
                latestStamp = Date(timeIntervalSince1970: ms / 1000.0)
            }
            if let usage = latest["u"] as? [String: Any], !usage.isEmpty {
                let nameMap: [String: String] = [
                    "five_hour": "5-hour",
                    "seven_day": "Weekly",
                    "seven_day_sonnet": "Weekly (Sonnet)",
                    "seven_day_opus": "Weekly (Opus)",
                    "extra_usage": "Extra usage"
                ]
                let ordered = ["five_hour", "seven_day", "seven_day_sonnet", "seven_day_opus"]
                let keys = ordered.filter { usage[$0] != nil } + usage.keys.filter { !ordered.contains($0) }.sorted()

                for key in keys {
                    guard let entry = usage[key] as? [String: Any] else { continue }
                    let leftValue: Double?
                    if let remaining = (entry["percent_remaining"] as? NSNumber)?.doubleValue ?? (entry["remaining_percent"] as? NSNumber)?.doubleValue {
                        leftValue = remaining
                    } else if let utilization = (entry["utilization"] as? NSNumber)?.doubleValue {
                        leftValue = 100.0 - utilization
                    } else {
                        leftValue = nil
                    }
                    guard let left = leftValue else { continue }

                    let resetDate: Date
                    if let resetStr = entry["resets_at"] as? String, let parsed = parseISO8601(resetStr) {
                        resetDate = parsed
                    } else if let resetNum = (entry["resets_at"] as? NSNumber)?.doubleValue, resetNum > 0 {
                        resetDate = Date(timeIntervalSince1970: resetNum > 10_000_000_000 ? resetNum / 1000.0 : resetNum)
                    } else {
                        resetDate = Date().addingTimeInterval(key.contains("five") ? 18000 : 604800)
                    }

                    let title = nameMap[key] ?? key.replacingOccurrences(of: "_", with: " ").capitalized
                    limits.append(Limit(
                        name: title,
                        left: min(100, max(0, left)),
                        reset: resetDate
                    ))
                }
            }
        }

        return ProviderSection(
            id: "claude",
            title: "Claude",
            stamp: latestStamp,
            limits: limits,
            note: limits.isEmpty ? "Open Claude usage menu to sync quota" : nil,
            isAvailable: installed || !limits.isEmpty
        )
    }
}

// MARK: - Coding Agent Discovery

enum Discovery {
    static func sqliteMetrics(_ url: URL, query: String) -> (Int64, Int64)? {
        var db: OpaquePointer?
        guard sqlite3_open_v2(url.path, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK else {
            if db != nil { sqlite3_close(db) }
            return nil
        }
        defer { sqlite3_close(db) }

        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, query, -1, &statement, nil) == SQLITE_OK else { return nil }
        defer { sqlite3_finalize(statement) }

        guard sqlite3_step(statement) == SQLITE_ROW else { return nil }
        return (sqlite3_column_int64(statement, 0), sqlite3_column_int64(statement, 1))
    }

    static func agents(home: URL, system: URL = URL(fileURLWithPath: "/")) -> [Agent] {
        let fm = FileManager.default
        let paths = [home.appendingPathComponent("Applications"), system.appendingPathComponent("Applications")]
        let bins = [
            home.appendingPathComponent(".local/bin"),
            home.appendingPathComponent(".opencode/bin"),
            home.appendingPathComponent(".omlx/bin"),
            system.appendingPathComponent("opt/homebrew/bin"),
            system.appendingPathComponent("usr/local/bin")
        ]

        let definitions: [(name: String, appName: String?, command: String, relative: String, kind: String)] = [
            ("Codex", "ChatGPT", "codex", ".codex/sessions", "cloud-quota"),
            ("GitHub Copilot", nil, "copilot", ".copilot/session-store.db", "cloud-quota"),
            ("Claude", "Claude", "claude", "Library/Application Support/Claude/plan-usage-history.json", "cloud-cache"),
            ("Antigravity", "Antigravity", "agy", ".gemini/antigravity/conversations", "in-app-quota"),
            ("OpenCode", nil, "opencode", ".local/share/opencode/opencode.db", "local-usage"),
            ("oMLX", "oMLX", "omlx", ".omlx/stats.json", "local-usage"),
            ("DeepSeek Harness", "DeepSeek Harness", "deepseek", "Library/Application Support/@deepseek-ai/dsh-desktop", "in-app-quota"),
            ("Gemini CLI", nil, "gemini", ".gemini/config/config.json", "cli"),
            ("Hermes", nil, "hermes", ".hermes", "cli"),
            ("Grok", "Grok", "grok", ".grok", "cloud-quota"),
            ("Ollama", "Ollama", "ollama", ".ollama", "local-usage"),
            ("LM Studio", "LM Studio", "lms", ".lmstudio", "local-usage"),
            ("Cursor", "Cursor", "cursor", "", "ide"),
            ("Windsurf", "Windsurf", "windsurf", "", "ide"),
            ("Aider", nil, "aider", "", "cli")
        ]

        return definitions.compactMap { name, appName, command, relative, kind in
            let file = home.appendingPathComponent(relative)
            let app = appName.flatMap { title in
                paths.map { $0.appendingPathComponent(title + ".app") }.first { fm.fileExists(atPath: $0.path) }
            }
            let cli = bins.contains { fm.isExecutableFile(atPath: $0.appendingPathComponent(command).path) }
            let dataExists = !relative.isEmpty && fm.fileExists(atPath: file.path)
            guard app != nil || cli || dataExists else { return nil }

            var detail = cli ? "CLI detected" : "Local data"
            if let app {
                detail = "Installed"
                if let version = Bundle(url: app)?.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String {
                    detail = "v" + version
                }
            }

            switch command {
            case "codex":
                if let count = try? fm.contentsOfDirectory(atPath: file.path).count, count > 0 {
                    detail = "Active · \(app != nil ? detail : "CLI")"
                }
            case "antigravity", "agy":
                if let entries = try? fm.contentsOfDirectory(atPath: file.path) {
                    let count = entries.filter { $0.hasSuffix(".db") || $0.hasSuffix(".pb") }.count
                    if count > 0 {
                        detail = "\(count) convos" + (detail.hasPrefix("v") ? " · \(detail)" : "")
                    }
                }
            case "grok":
                let sessions = file.appendingPathComponent("sessions")
                if let files = fm.enumerator(at: sessions, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]) {
                    var count = 0
                    while let entry = files.nextObject() as? URL {
                        if entry.lastPathComponent == "summary.json" { count += 1 }
                    }
                    detail = count == 1 ? "1 session" : "\(count) sessions"
                }
            case "opencode":
                if let (sessions, tokens) = sqliteMetrics(file, query: "SELECT count(*), COALESCE(sum(tokens_input + tokens_output + tokens_reasoning), 0) FROM session_v2") {
                    detail = "\(sessions) sess · \(formatTokens(tokens)) tok"
                } else if let (sessions, _) = sqliteMetrics(file, query: "SELECT count(*), 0 FROM session") {
                    detail = sessions == 1 ? "1 session" : "\(sessions) sessions"
                }
            case "copilot":
                if let (sessions, tokens) = sqliteMetrics(file, query: "SELECT (SELECT count(*) FROM sessions), COALESCE((SELECT sum(input_tokens + output_tokens) FROM assistant_usage_events), 0)") {
                    detail = tokens > 0 ? "\(sessions) sess · \(formatTokens(tokens)) tok" : "\(sessions) sessions"
                } else if let entries = try? fm.contentsOfDirectory(atPath: home.appendingPathComponent(".copilot/session-state").path) {
                    let count = entries.filter { UUID(uuidString: $0) != nil }.count
                    if count > 0 { detail = count == 1 ? "1 session" : "\(count) sessions" }
                }
            case "omlx":
                if let data = try? Data(contentsOf: file),
                   let stats = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                   let requests = (stats["total_requests"] as? NSNumber)?.intValue {
                    let prompt = (stats["total_prompt_tokens"] as? NSNumber)?.int64Value ?? 0
                    let completion = (stats["total_completion_tokens"] as? NSNumber)?.int64Value ?? 0
                    detail = prompt + completion > 0
                        ? "\(requests.formatted()) req · \(formatTokens(prompt + completion)) tok"
                        : "\(requests.formatted()) requests"
                }
            default:
                break
            }

            return Agent(id: name, detail: detail, kind: kind)
        }
    }

    static func scan(codex: ProviderSection = CodexReader.read(), cachedRemote: [String: ProviderSection] = [:], forceRemote: Bool = true) -> Snapshot {
        let now = Date()
        var sections: [ProviderSection] = []

        if codex.isAvailable { sections.append(codex) }

        let copilot: ProviderSection
        if !forceRemote, let cached = cachedRemote["copilot"], let stamp = cached.stamp, now.timeIntervalSince(stamp) < 300 {
            copilot = cached
        } else {
            copilot = CopilotReader.read()
        }
        if copilot.isAvailable { sections.append(copilot) }

        let claude = ClaudeReader.read()
        if claude.isAvailable { sections.append(claude) }

        let detected = agents(home: FileManager.default.homeDirectoryForCurrentUser)
        let snapshot = Snapshot(sections: sections, agents: detected, updatedAt: now)
        Export.writeCache(snapshot, at: now)
        return snapshot
    }
}

// MARK: - JSON Export for Coding Agents & MCP

enum Export {
    struct LimitPayload: Codable {
        let name: String
        let leftPercent: Double
        let resetAt: String
        let resetsIn: String
        let unlimited: Bool
    }

    struct ProviderPayload: Codable {
        let id: String
        let title: String
        let badge: String?
        let recordedAt: String?
        let limits: [LimitPayload]
        let note: String?
    }

    struct AgentPayload: Codable {
        let name: String
        let detail: String
        let kind: String
    }

    struct SnapshotPayload: Codable {
        let generatedAt: String
        let menuPercent: String
        let providers: [ProviderPayload]
        let agents: [AgentPayload]
    }

    static func encode(_ snapshot: Snapshot, at now: Date = Date()) -> Data? {
        let codexLimits = snapshot.sections.first(where: { $0.id == "codex" })?.limits ?? []
        let payload = SnapshotPayload(
            generatedAt: iso8601String(now),
            menuPercent: Usage.label(codexLimits, at: now),
            providers: snapshot.sections.map { section in
                ProviderPayload(
                    id: section.id,
                    title: section.title,
                    badge: section.badge,
                    recordedAt: section.stamp.map(iso8601String),
                    limits: section.limits.map { limit in
                        LimitPayload(
                            name: limit.name,
                            leftPercent: (limit.left * 10).rounded() / 10,
                            resetAt: iso8601String(limit.reset),
                            resetsIn: limit.unlimited ? "Unlimited" : countdown(limit.reset, now),
                            unlimited: limit.unlimited
                        )
                    },
                    note: section.note
                )
            },
            agents: snapshot.agents.map {
                AgentPayload(name: $0.id, detail: $0.detail, kind: $0.kind)
            }
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return try? encoder.encode(payload)
    }

    static func writeCache(_ snapshot: Snapshot, at now: Date = Date()) {
        guard let data = encode(snapshot, at: now) else { return }
        let fm = FileManager.default
        let dir = fm.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/QuotaGlass")
        try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        let file = dir.appendingPathComponent("snapshot.json")
        try? data.write(to: file, options: .atomic)
    }
}

// MARK: - Observable State & App Entry Point

@MainActor
final class Usage: ObservableObject {
    @Published var snapshot = Snapshot()
    @Published var now = Date()
    @Published var busy = false
    private var cachedRemote: [String: ProviderSection] = [:]
    private var timer: AnyCancellable?

    init() {
        refresh(forceRemote: true)
        timer = Timer.publish(every: 60, on: .main, in: .common).autoconnect()
            .sink { [weak self] _ in self?.refresh(forceRemote: false) }
    }

    func refresh(forceRemote: Bool = false) {
        now = Date()
        guard !busy else { return }
        busy = true
        let remoteCache = cachedRemote
        Task {
            let codex = await Task.detached(priority: .utility) { CodexReader.read() }.value
            if codex.isAvailable {
                snapshot.sections.removeAll { $0.id == "codex" }
                snapshot.sections.insert(codex, at: 0)
            }
            let result = await Task.detached(priority: .utility) {
                Discovery.scan(codex: codex, cachedRemote: remoteCache, forceRemote: forceRemote)
            }.value
            snapshot = result
            for section in result.sections where section.id == "copilot" {
                cachedRemote[section.id] = section
            }
            busy = false
        }
    }

    nonisolated static func label(_ limits: [Limit], at now: Date) -> String {
        if let week = limits.first(where: { $0.name == "Weekly" && $0.reset > now }) {
            return "\(Int(week.left.rounded()))%"
        }
        return "–"
    }
}

@main
struct Quota: App {
    @StateObject private var usage = Usage()

    init() {
        if CommandLine.arguments.contains("--json") {
            let now = Date()
            let snapshot = Discovery.scan(forceRemote: true)
            if let data = Export.encode(snapshot, at: now),
               let text = String(data: data, encoding: .utf8) {
                print(text)
                exit(0)
            }
            exit(1)
        }
        if CommandLine.arguments.contains("--check") {
            let now = Date()
            let snapshot = Discovery.scan(forceRemote: true)
            let codexLimits = snapshot.sections.first(where: { $0.id == "codex" })?.limits ?? []
            for agent in snapshot.agents { print(agent.id, agent.detail) }
            print("Menu:", Usage.label(codexLimits, at: now))
            for section in snapshot.sections {
                let tag = section.badge.map { " [\($0)]" } ?? ""
                print("\(section.title)\(tag):")
                for limit in section.limits {
                    print(" ", limit.name, "\(Int(limit.left.rounded()))%", countdown(limit.reset, now))
                }
                if let note = section.note, section.limits.isEmpty {
                    print("  note:", note)
                }
            }
            let hasAny = snapshot.sections.contains { !$0.limits.isEmpty }
            exit(hasAny ? 0 : 1)
        }
    }

    var body: some Scene {
        MenuBarExtra {
            Panel(usage: usage)
        } label: {
            let limits = usage.snapshot.sections.first { $0.id == "codex" }?.limits ?? []
            let gauge = Image(systemName: "gauge.with.dots.needle.67percent")
            Text("\(gauge) \(Usage.label(limits, at: usage.now))").monospacedDigit()
                .help("Quota Bar N · Weekly Codex allowance remaining")
        }.menuBarExtraStyle(.window)
    }
}

// MARK: - Liquid Glass Views

private struct ClearWindow: NSViewRepresentable {
    final class Backdrop: NSView {
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            window?.isOpaque = false
            window?.backgroundColor = .clear
        }
    }

    func makeNSView(context: Context) -> Backdrop { Backdrop() }
    func updateNSView(_ view: Backdrop, context: Context) {}
}

struct Panel: View {
    @ObservedObject var usage: Usage
    @State private var expandedSectionIDs: Set<String> = ["codex", "copilot"]
    @State private var showAgents = false
    @State private var login = SMAppService.mainApp.status == .enabled
    @State private var message = ""

    var body: some View {
        let agents = usage.snapshot.agents
        VStack(spacing: 10) {
            HStack {
                Text("Quota Bar N").font(.subheadline.weight(.semibold))
                Spacer()
                Button { usage.refresh(forceRemote: true) } label: { Image(systemName: "arrow.clockwise") }
                    .disabled(usage.busy).help("Refresh all coding agents")
                Menu {
                    Toggle("Open at login", isOn: Binding(get: { login }, set: changeLogin))
                    Divider()
                    Button("Quit Quota Bar N") {
                        NSApp.terminate(nil)
                    }
                    .keyboardShortcut("q", modifiers: .command)
                } label: {
                    Image(systemName: "gearshape")
                }.menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
            }
            .buttonStyle(.plain).foregroundStyle(.secondary)

            if usage.snapshot.sections.isEmpty {
                Text(usage.busy ? "Scanning…" : "No quota readings available")
                    .font(.callout).foregroundStyle(.secondary)
            } else {
                ViewThatFits(in: .vertical) {
                    quotaRows.fixedSize(horizontal: false, vertical: true)
                    ScrollView { quotaRows }.frame(height: 300)
                }
                .frame(maxHeight: 300)
            }

            if !agents.isEmpty {
                Divider()
                DisclosureGroup(isExpanded: $showAgents) {
                    ScrollView {
                        VStack(spacing: 0) {
                            ForEach(agents) { agent in
                                HStack {
                                    Text(agent.id)
                                    Spacer()
                                    Text(agent.detail).foregroundStyle(.secondary)
                                }.lineLimit(1).frame(height: 24)
                            }
                        }
                    }.frame(height: CGFloat(min(agents.count, 7)) * 24)
                } label: {
                    Text("Connected agents · \(agents.count)").foregroundStyle(.secondary)
                }.font(.callout)
            }
            if !message.isEmpty {
                Text(message).font(.caption).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(14).frame(width: 320)
        .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 21, style: .continuous))
        .background(ClearWindow())
        .onAppear { showAgents = false; usage.refresh(forceRemote: false) }
    }

    private var quotaRows: some View {
        VStack(spacing: 8) {
            ForEach(usage.snapshot.sections) { section in
                ProviderRow(
                    section: section,
                    now: usage.now,
                    expanded: expandedSectionIDs.contains(section.id),
                    toggle: {
                        withAnimation(.easeInOut(duration: 0.16)) {
                            if expandedSectionIDs.contains(section.id) {
                                expandedSectionIDs.remove(section.id)
                            } else {
                                expandedSectionIDs.insert(section.id)
                            }
                        }
                    }
                )
            }
        }
    }

    func changeLogin(_ enabled: Bool) {
        do {
            if enabled { try SMAppService.mainApp.register() }
            else { try SMAppService.mainApp.unregister() }
            message = SMAppService.mainApp.status == .requiresApproval ? "Approve Quota Bar N in Login Items." : ""
        } catch { message = error.localizedDescription }
        login = SMAppService.mainApp.status == .enabled
    }
}

struct ProviderRow: View {
    let section: ProviderSection
    let now: Date
    let expanded: Bool
    let toggle: () -> Void

    private var summaryLimit: Limit? {
        section.limits.first(where: { $0.name == "Weekly" }) ?? section.limits.first
    }

    var body: some View {
        VStack(spacing: 6) {
            Button(action: toggle) {
                HStack(spacing: 8) {
                    Text(section.title).font(.headline).lineLimit(1)
                    if let badge = section.badge {
                        Text(badge)
                            .font(.caption2.weight(.medium))
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1)
                            .background(.primary.opacity(0.08), in: Capsule())
                            .foregroundStyle(.secondary)
                    }
                    Meter(limit: summaryLimit, now: now)
                    Image(systemName: "chevron.right").font(.caption2.bold())
                        .foregroundStyle(.secondary).rotationEffect(.degrees(expanded ? 90 : 0))
                }.padding(.vertical, 3).contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            if expanded {
                VStack(spacing: 7) {
                    if section.limits.isEmpty {
                        Text(section.note ?? "No current reading")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    } else {
                        ForEach(section.limits) { limit in
                            HStack {
                                Text(limit.name).lineLimit(1).truncationMode(.middle)
                                Spacer()
                                if limit.unlimited {
                                    Text("Unlimited").fontWeight(.semibold).foregroundStyle(.mint)
                                } else if limit.reset > now {
                                    Text("\(Int(limit.left.rounded()))%")
                                        .fontWeight(.semibold).fixedSize()
                                    Text(countdown(limit.reset, now))
                                        .frame(width: 72, alignment: .trailing)
                                        .foregroundStyle(.secondary)
                                        .help(limit.reset.formatted())
                                } else {
                                    Text("Reset due").foregroundStyle(.secondary)
                                }
                            }.font(.callout).monospacedDigit()
                        }
                    }
                    if let stamp = section.stamp {
                        Text("Recorded " + stamp.formatted(.relative(presentation: .named)))
                            .font(.caption2).foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
                .padding(10)
                .background(.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 12))
            }
        }
    }
}

struct Meter: View {
    let limit: Limit?
    let now: Date

    var body: some View {
        if let limit, limit.unlimited || limit.reset > now {
            let tint: Color = limit.unlimited ? .mint : limit.left <= 10 ? .red : limit.left <= 30 ? .orange : .mint
            ProgressView(value: limit.unlimited ? 100 : limit.left, total: 100).tint(tint).controlSize(.small)
            Text(limit.unlimited ? "∞" : "\(Int(limit.left.rounded()))%").fontWeight(.semibold).monospacedDigit()
        } else {
            Spacer()
            Text("–").font(.callout).foregroundStyle(.secondary)
        }
    }
}
