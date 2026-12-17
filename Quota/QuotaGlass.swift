import SwiftUI
import Combine
import ServiceManagement

// Keep the original day counts for previously saved schedules.
enum Schedule: Int, Codable, CaseIterable, Sendable {
    case once = 0, fiveHours = 5, daily = 1, weekly = 7, monthly = 30

    var label: String {
        switch self {
        case .once: return "Once"
        case .fiveHours: return "Every 5 hours"
        case .daily: return "Every 24 hours"
        case .weekly: return "Every 7 days"
        case .monthly: return "Monthly"
        }
    }

    func next(from start: Date, after now: Date) -> Date {
        switch self {
        case .once: return start
        case .monthly:
            let calendar = Calendar.current
            var months = max(1, calendar.dateComponents([.month], from: start, to: now).month ?? 1)
            while let date = calendar.date(byAdding: .month, value: months, to: start) {
                if date > now { return date }
                months += 1
            }
            return start
        case .fiveHours, .daily, .weekly:
            let seconds: Double = self == .fiveHours ? 18000 : self == .daily ? 86400 : 604800
            let cycles = floor(now.timeIntervalSince(start) / seconds) + 1
            return start.addingTimeInterval(cycles * seconds)
        }
    }
}

struct Limit: Codable, Identifiable, Sendable {
    var id = UUID()
    var name = ""
    var left = 100.0
    var reset = Date().addingTimeInterval(604800)
    var period = Schedule.weekly
    var monthlyAnchor: Date?
    var unlimited = false

    enum CodingKeys: String, CodingKey {
        case id, name, left, reset, period, monthlyAnchor, unlimited
    }

    init(
        id: UUID = UUID(),
        name: String = "",
        left: Double = 100.0,
        reset: Date = Date().addingTimeInterval(604800),
        period: Schedule = .weekly,
        monthlyAnchor: Date? = nil,
        unlimited: Bool = false
    ) {
        self.id = id
        self.name = name
        self.left = left
        self.reset = reset
        self.period = period
        self.monthlyAnchor = monthlyAnchor
        self.unlimited = unlimited
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
        name = try container.decodeIfPresent(String.self, forKey: .name) ?? ""
        left = try container.decodeIfPresent(Double.self, forKey: .left) ?? 100.0
        reset = try container.decodeIfPresent(Date.self, forKey: .reset) ?? Date().addingTimeInterval(604800)
        period = try container.decodeIfPresent(Schedule.self, forKey: .period) ?? .weekly
        monthlyAnchor = try container.decodeIfPresent(Date.self, forKey: .monthlyAnchor)
        unlimited = try container.decodeIfPresent(Bool.self, forKey: .unlimited) ?? false
    }

    func current(_ now: Date) -> Limit {
        guard period != .once, reset <= now else { return self }
        var next = self
        let anchor = period == .monthly ? monthlyAnchor ?? reset : reset
        next.reset = period.next(from: anchor, after: now)
        next.left = 100
        return next
    }
}

struct MetricRow: Identifiable, Sendable {
    let id: String
    let label: String
    let value: String
}

struct ProviderSection: Identifiable, Sendable {
    let id: String
    let title: String
    var badge: String?
    var stamp: Date?
    var limits: [Limit] = []
    var metrics: [MetricRow] = []
    var note: String?
    var isAvailable = false
}

struct Snapshot: Sendable {
    var sections: [ProviderSection] = []
    var manualOnlyApps: [String] = []
    var updatedAt = Date()
}

func countdown(_ date: Date, _ now: Date) -> String {
    let minutes = Int(ceil(date.timeIntervalSince(now) / 60))
    if minutes <= 0 { return "Reset due" }
    if minutes >= 1440 { return "\(minutes / 1440)d \(minutes / 60 % 24)h" }
    if minutes >= 60 { return "\(minutes / 60)h \(minutes % 60)m" }
    return "\(minutes)m"
}

func formatTokens(_ count: Int) -> String {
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
        var limitsByID: [String: (stamp: Date, limits: [Limit], badge: String?, metrics: [MetricRow])] = [:]
        let marker = Data("\"rate_limits\"".utf8)

        for (file, modified) in candidates.sorted(by: { $0.1 > $1.1 }).prefix(12) {
            if let stamp = latestStamp, modified < stamp, limitsByID["codex"] != nil { break }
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
                          let limitID = rates["limit_id"] as? String else { continue }

                    if let existing = limitsByID[limitID], stamp <= existing.stamp { continue }

                    let limitName = (rates["limit_name"] as? String).flatMap { $0.isEmpty ? nil : $0 }
                    let prefix = limitID == "codex" ? "" : "\(limitName ?? limitID) "
                    let windows = ["primary", "secondary"].compactMap { key -> Limit? in
                        guard let window = rates[key] as? [String: Any],
                              let used = window["used_percent"] as? Double,
                              let end = window["resets_at"] as? Double,
                              let length = window["window_minutes"] as? Int else { return nil }
                        let base = length == 10080 ? "Weekly" : length % 60 == 0 ? "\(length / 60)-hour" : "\(length) min"
                        return Limit(
                            name: prefix + base,
                            left: min(100, max(0, 100 - used)),
                            reset: Date(timeIntervalSince1970: end),
                            period: .once
                        )
                    }
                    guard !windows.isEmpty else { continue }

                    let plan = (rates["plan_type"] as? String).flatMap { $0.isEmpty ? nil : $0.capitalized }
                    var metrics: [MetricRow] = []
                    if let credits = rates["credits"] as? [String: Any] {
                        let unlimited = credits["unlimited"] as? Bool ?? false
                        let hasCredits = credits["has_credits"] as? Bool ?? false
                        let balance = credits["balance"] as? String ?? "0"
                        if unlimited {
                            metrics.append(MetricRow(id: "\(limitID)-credits", label: "Credits", value: "Unlimited"))
                        } else if hasCredits, balance != "0" {
                            metrics.append(MetricRow(id: "\(limitID)-credits", label: "Credits", value: balance))
                        }
                    }

                    limitsByID[limitID] = (stamp, windows, plan, metrics)
                    if latestStamp == nil || stamp > latestStamp! { latestStamp = stamp }
                    if limitID == "codex" { break scan }
                }
            }
        }

        let orderedKeys = limitsByID.keys.sorted { ($0 == "codex" ? 0 : 1, $0) < ($1 == "codex" ? 0 : 1, $1) }
        let allLimits = orderedKeys.flatMap { limitsByID[$0]?.limits ?? [] }
        let allMetrics = orderedKeys.flatMap { limitsByID[$0]?.metrics ?? [] }
        let badge = orderedKeys.compactMap { limitsByID[$0]?.badge }.first
        let installed = manager.fileExists(atPath: root.deletingLastPathComponent().path) || manager.fileExists(atPath: "/Applications/ChatGPT.app")

        return ProviderSection(
            id: "codex",
            title: "Codex",
            badge: badge,
            stamp: latestStamp,
            limits: allLimits,
            metrics: allMetrics,
            note: allLimits.isEmpty ? "No recent local usage found in ~/.codex/sessions." : nil,
            isAvailable: installed || !allLimits.isEmpty
        )
    }
}

@MainActor
final class Usage: ObservableObject {
    @Published var snapshot = Snapshot()
    @Published var now = Date()
    @Published var busy = false
    private var timer: AnyCancellable?

    init() {
        refresh()
        timer = Timer.publish(every: 60, on: .main, in: .common).autoconnect()
            .sink { [weak self] _ in self?.refresh() }
    }

    func refresh() {
        now = Date()
        guard !busy else { return }
        busy = true
        Task {
            let section = await Task.detached(priority: .utility) { CodexReader.read() }.value
            snapshot = Snapshot(sections: [section], manualOnlyApps: [], updatedAt: now)
            busy = false
        }
    }

    static func label(_ limits: [Limit], at now: Date) -> String {
        let active = limits.filter { $0.reset > now }
        if let session = active.first(where: { $0.name == "5-hour" }) {
            return "\(Int(session.left.rounded()))%"
        }
        if let week = active.first(where: { $0.name == "Weekly" }) {
            return "W \(Int(week.left.rounded()))%"
        }
        return "–"
    }
}

@main
struct Quota: App {
    @StateObject private var usage = Usage()

    init() {
        if CommandLine.arguments.contains("--check") {
            let limits = CodexReader.read().limits
            print("Menu:", Usage.label(limits, at: Date()))
            for limit in limits { print(limit.name, limit.left, countdown(limit.reset, Date())) }
            exit(limits.isEmpty ? 1 : 0)
        }
        let defaults = UserDefaults.standard
        if !defaults.bool(forKey: "checkedOriginalLimits") {
            if defaults.data(forKey: "limits") == nil,
               let data = defaults.persistentDomain(forName: "local.ayush.Quota")?["limits"] as? Data,
               (try? JSONDecoder().decode([Limit].self, from: data)) != nil {
                defaults.set(data, forKey: "limits")
            }
            defaults.set(true, forKey: "checkedOriginalLimits")
        }
    }

    var body: some Scene {
        MenuBarExtra {
            Panel(usage: usage)
        } label: {
            Image(systemName: "gauge.with.dots.needle.67percent")
            Text(Usage.label(usage.snapshot.sections.first?.limits ?? [], at: usage.now))
                .monospacedDigit()
        }.menuBarExtraStyle(.window)
    }
}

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

private extension View {
    func insetSurface() -> some View {
        let shape = RoundedRectangle(cornerRadius: 16, style: .continuous)
        return padding(13)
            .background(.primary.opacity(0.045), in: shape)
            .overlay(shape.strokeBorder(.white.opacity(0.16), lineWidth: 0.7))
    }
}

struct Panel: View {
    @AppStorage("limits") var saved = Data()
    @ObservedObject var usage: Usage
    var snapshot: Snapshot { usage.snapshot }
    var busy: Bool { usage.busy }
    var now: Date { usage.now }
    @State private var editing: Limit?
    @State private var login = SMAppService.mainApp.status == .enabled
    @State private var message = ""
    var limits: [Limit] {
        let items = (try? JSONDecoder().decode([Limit].self, from: saved)) ?? []
        return items.map { $0.current(now) }.sorted { $0.reset < $1.reset }
    }

    func store(_ items: [Limit]) {
        do {
            saved = try JSONEncoder().encode(items)
            editing = nil
        } catch { message = error.localizedDescription }
    }

    var body: some View {
        VStack(spacing: 12) {
            HStack {
                Image(systemName: "gauge.with.dots.needle.67percent").font(.title2).foregroundStyle(.teal)
                Text(editing == nil ? "Quota" : "Subscription limit").font(.title2.bold())
                Spacer()
                if editing == nil {
                    Button { usage.refresh() } label: { Image(systemName: "arrow.clockwise") }
                        .buttonStyle(.glass).buttonBorderShape(.circle)
                        .disabled(busy).help("Refresh Codex")
                    Button { editing = Limit() } label: { Label("Add limit", systemImage: "plus") }
                        .buttonStyle(.glassProminent).tint(.teal)
                }
            }
            if let item = editing {
                Editor(
                    item: item,
                    exists: limits.contains { $0.id == item.id },
                    cancel: { editing = nil },
                    save: { change in store(limits.filter { $0.id != item.id } + [change]) },
                    delete: { store(limits.filter { $0.id != item.id }) }
                )
            } else {
                VStack(spacing: 10) {
                        if snapshot.sections.isEmpty {
                            Text(busy ? "Reading app quotas…" : "No local or connected app quotas found.")
                                .foregroundStyle(.secondary)
                                .padding(12)
                        }
                        ForEach(snapshot.sections) { section in
                            ProviderCard(section: section, now: now, busy: busy)
                        }
                        if limits.isEmpty {
                            VStack(spacing: 6) {
                                Button("Add a subscription to track manually") { editing = Limit() }
                                    .buttonStyle(.link)
                                if !snapshot.manualOnlyApps.isEmpty {
                                    Text("No public quota API: \(snapshot.manualOnlyApps.joined(separator: ", "))")
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                }
                            }.padding(.vertical, 4)
                        } else {
                            VStack(spacing: 4) {
                                HStack {
                                    Text("Manual limits").font(.headline)
                                    Spacer()
                                    Text("Resets in").font(.caption).foregroundStyle(.secondary)
                                }
                                ScrollView {
                                ForEach(limits) { item in
                                    Button { editing = item } label: {
                                        HStack {
                                            Meter(limit: item, now: now, automatic: false)
                                            Image(systemName: "chevron.right").foregroundStyle(.tertiary)
                                        }.frame(height: 52).contentShape(Rectangle())
                                    }.buttonStyle(.plain)
                                    .contextMenu {
                                        Button("Edit limit") { editing = item }
                                        ForEach([100, 75, 50, 25, 0], id: \.self) { percentage in
                                            Button("Set to \(percentage)% left") {
                                                var updated = item
                                                updated.left = Double(percentage)
                                                store(limits.map { $0.id == item.id ? updated : $0 })
                                            }
                                        }
                                    }
                                }
                                }.frame(height: CGFloat(min(limits.count, 4)) * 60)
                            }.insetSurface()
                        }
                    }
                Divider()
                HStack {
                    Toggle("Open at login", isOn: Binding(get: { login }, set: changeLogin)).toggleStyle(.switch).fixedSize()
                    Spacer()
                    Button("Quit Quota") { NSApp.terminate(nil) }.buttonStyle(.glass).keyboardShortcut("q")
                }.controlSize(.small)
            }
            if !message.isEmpty {
                Text(message).font(.caption).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(18).frame(width: 420)
        .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 26, style: .continuous))
        .background(ClearWindow())
        .onAppear { usage.refresh() }

    }

    func changeLogin(_ enabled: Bool) {
        do {
            if enabled { try SMAppService.mainApp.register() }
            else { try SMAppService.mainApp.unregister() }
            message = SMAppService.mainApp.status == .requiresApproval ? "Approve Quota in System Settings → Login Items." : ""
        } catch { message = error.localizedDescription }
        login = SMAppService.mainApp.status == .enabled
    }
}

struct ProviderCard: View {
    let section: ProviderSection
    let now: Date
    let busy: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack(spacing: 6) {
                Text(section.title).font(.headline)
                if let badge = section.badge {
                    Text(badge)
                        .font(.caption2.weight(.medium))
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(.quaternary, in: Capsule())
                        .foregroundStyle(.secondary)
                }
                Spacer()
                if let stamp = section.stamp {
                    Text(stamp.formatted(.relative(presentation: .named)))
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            ForEach(section.limits) { limit in
                Meter(limit: limit, now: now, automatic: true)
            }
            ForEach(section.metrics) { metric in
                HStack {
                    Text(metric.label).font(.subheadline)
                    Spacer()
                    Text(metric.value).font(.subheadline.monospacedDigit()).foregroundStyle(.secondary)
                }
            }
            if let note = section.note, section.limits.isEmpty && section.metrics.isEmpty {
                Text(busy ? "Refreshing…" : note)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .insetSurface()
    }
}

struct Meter: View {
    let limit: Limit
    let now: Date
    let automatic: Bool
    var body: some View {
        let stale = automatic && limit.reset <= now
        let color: Color = limit.unlimited ? .mint : limit.left <= 10 ? .red : limit.left <= 30 ? .orange : .mint
        VStack(spacing: 5) {
            HStack {
                Text(limit.name).lineLimit(1).fontWeight(.medium)
                Spacer()
                if limit.unlimited {
                    Text("Unlimited").fontWeight(.semibold).foregroundStyle(.mint)
                } else if stale {
                    Text("Awaiting usage update").font(.caption).foregroundStyle(.secondary)
                } else {
                    Text("\(Int(limit.left.rounded()))% left").fontWeight(.semibold).foregroundStyle(color)
                    Text(countdown(limit.reset, now)).frame(width: 74, alignment: .trailing).foregroundStyle(.secondary)
                }
            }.monospacedDigit()
            ProgressView(value: stale ? 0 : limit.left, total: 100).tint(color)
        }.help("Reset " + limit.reset.formatted())
    }
}

struct Editor: View {
    @State var item: Limit
    let exists: Bool
    let cancel: () -> Void
    let save: (Limit) -> Void
    let delete: () -> Void
    @State private var confirming = false

    private let presets: [(label: String, name: String, period: Schedule)] = [
        ("DeepSeek", "DeepSeek", .daily)
    ]

    var body: some View {
        VStack(spacing: 14) {
            if !exists {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        ForEach(presets, id: \.name) { preset in
                            Button(preset.label) {
                                let now = Date()
                                item.name = preset.name
                                item.period = preset.period
                                item.left = 100
                                item.reset = preset.period.next(from: now, after: now)
                                item.monthlyAnchor = nil
                            }
                            .buttonStyle(.glass)
                            .controlSize(.small)
                        }
                    }
                }
            }
            TextField("Subscription or limit name", text: $item.name)
            HStack {
                Slider(value: $item.left, in: 0...100, step: 1)
                Text("\(Int(item.left))% left").monospacedDigit().frame(width: 64)
                Stepper("Remaining percentage", value: $item.left, in: 0...100).labelsHidden()
            }
            DatePicker("Next reset", selection: $item.reset)
            if item.reset <= Date() {
                Text("Choose a future reset time to save.").foregroundStyle(.orange)
            }
            Picker("Repeat", selection: $item.period) {
                ForEach(Schedule.allCases, id: \.self) { period in
                    Text(period.label).tag(period)
                }
            }
            .onChange(of: item.period) { _, schedule in
                if !exists && schedule != .once {
                    let now = Date()
                    item.reset = schedule.next(from: now, after: now)
                }
            }
            .onChange(of: item.reset) { _, date in
                if let anchor = item.monthlyAnchor, Schedule.monthly.next(from: anchor, after: Date()) != date {
                    item.monthlyAnchor = nil
                }
            }
            if item.period != .once {
                Button("Start a full cycle now") {
                    let now = Date()
                    item.left = 100
                    item.reset = item.period.next(from: now, after: now)
                    if item.period == .monthly { item.monthlyAnchor = now }
                }
                Text("Remaining usage returns to 100% at each reset.").font(.caption).foregroundStyle(.secondary)
            }
            HStack {
                if exists {
                    Button(confirming ? "Confirm removal" : "Remove", role: .destructive) {
                        if confirming { delete() } else { confirming = true }
                    }
                }
                Spacer()
                Button("Cancel", action: cancel).buttonStyle(.glass).keyboardShortcut(.cancelAction)
                Button("Save") {
                    item.name = item.name.trimmingCharacters(in: .whitespacesAndNewlines)
                    item.monthlyAnchor = item.period == .monthly ? item.monthlyAnchor ?? item.reset : nil
                    save(item)
                }.buttonStyle(.glassProminent).keyboardShortcut(.defaultAction)
                    .disabled(item.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || item.reset <= Date())
            }
        }
    }
}