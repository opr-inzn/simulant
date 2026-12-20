import Foundation
import SQLite3

enum Source: String, Sendable {
    case t3 = "T3 Code"
    case codex = "Codex"
    case claudeCode = "Claude Code"

    var bundleID: String? {
        switch self {
        case .t3: "com.t3tools.t3code"
        case .codex: "com.openai.codex"
        case .claudeCode: nil
        }
    }
}

enum ThreadState: Sendable {
    case working, waiting, done, stopped

    var isActive: Bool { self == .working || self == .waiting }
}

struct AgentThread: Identifiable, Sendable, Equatable {
    let id: String
    let title: String
    let source: Source
    let state: ThreadState
    let since: Date
}

enum ThreadScanner {
    static let doneWindow: TimeInterval = 6 * 3600
    static let staleAfter: TimeInterval = 30 * 60

    static func scan() -> [AgentThread] {
        let cutoff = Date().addingTimeInterval(-doneWindow)
        return t3(after: cutoff) + codex(after: cutoff) + claudeCode(after: cutoff)
    }

    private static let home = FileManager.default.homeDirectoryForCurrentUser
    private static let cache = ParseCache()

    // MARK: T3 Code

    private static func t3(after cutoff: Date) -> [AgentThread] {
        let sql = """
        SELECT r.thread_id, t.title, r.status, r.requested_at, r.completed_at, r.ordinal,
          EXISTS(SELECT 1 FROM orchestration_v2_projection_runtime_requests q
                 WHERE q.thread_id = r.thread_id AND q.status NOT IN ('resolved', 'cancelled'))
        FROM orchestration_v2_projection_runs r
        JOIN orchestration_v2_projection_threads t ON t.thread_id = r.thread_id
        WHERE t.deleted_at IS NULL
          AND (r.status IN ('queued', 'preparing', 'starting', 'running', 'waiting') OR r.completed_at > ?)
        """
        let path = home.appending(path: ".t3/userdata/statev2.sqlite").path
        var latest: [String: (ordinal: Int, thread: AgentThread)] = [:]
        for row in SQLiteReader.rows(path, sql, [isoString(cutoff)]) {
            guard let id = row[0], let status = row[2], let started = row[3].flatMap(parseDate) else { continue }
            let ordinal = Int(row[5] ?? "") ?? 0
            if let known = latest[id], known.ordinal >= ordinal { continue }
            let state: ThreadState = switch status {
            case "waiting": .waiting
            case "queued", "preparing", "starting", "running": row[6] == "1" ? .waiting : .working
            case "completed": .done
            default: .stopped
            }
            let since = state.isActive ? started : (row[4].flatMap(parseDate) ?? started)
            latest[id] = (ordinal, AgentThread(id: "t3:" + id, title: row[1] ?? "Thread", source: .t3, state: state, since: since))
        }
        return latest.values.map(\.thread)
    }

    // MARK: Codex

    private static func codex(after cutoff: Date) -> [AgentThread] {
        let sql = """
        SELECT id, COALESCE(NULLIF(name, ''), NULLIF(title, ''), first_user_message), rollout_path
        FROM threads WHERE archived = 0 AND updated_at > ?
        """
        let path = home.appending(path: ".codex/state_5.sqlite").path
        return SQLiteReader.rows(path, sql, [String(Int(cutoff.timeIntervalSince1970))]).compactMap { row in
            guard let id = row[0], let rollout = row[2] else { return nil }
            let modified = modificationDate(rollout) ?? .distantPast
            let title = firstLine(row[1] ?? "Codex thread")
            if let cached = cache.get(rollout, modified), let thread = cached, thread.title == title, !thread.state.isActive { return thread }
            var state = ThreadState.stopped
            var since = modified
            for line in tailLines(rollout) {
                guard let object = json(line), object["type"] as? String == "event_msg",
                      let type = (object["payload"] as? [String: Any])?["type"] as? String,
                      let time = (object["timestamp"] as? String).flatMap(parseDate) else { continue }
                switch type {
                case "task_started": state = .working; since = time
                case "task_complete": state = .done; since = time
                case "turn_aborted": state = .stopped; since = time
                default: if type.hasSuffix("approval_request"), state == .working { state = .waiting }
                }
            }
            if state.isActive, Date().timeIntervalSince(modified) > staleAfter { state = .stopped; since = modified }
            let thread = AgentThread(id: "codex:" + id, title: title, source: .codex, state: state, since: since)
            cache.set(rollout, modified, thread)
            return thread
        }
    }

    // MARK: Claude Code

    private static func claudeCode(after cutoff: Date) -> [AgentThread] {
        let fm = FileManager.default
        let configs = (try? fm.contentsOfDirectory(atPath: home.path))?.filter { $0.hasPrefix(".claude") } ?? []
        var threads: [AgentThread] = []
        for config in configs {
            let projects = home.appending(path: config).appending(path: "projects")
            for project in (try? fm.contentsOfDirectory(at: projects, includingPropertiesForKeys: nil)) ?? [] {
                let files = (try? fm.contentsOfDirectory(at: project, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
                for file in files where file.pathExtension == "jsonl" {
                    guard let modified = try? file.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate,
                          modified > cutoff else { continue }
                    let cached = cache.get(file.path, modified)
                    let parsed = cached ?? claudeSession(file, modified: modified)
                    if cached == nil { cache.set(file.path, modified, parsed) }
                    guard var thread = parsed else { continue }
                    if thread.state.isActive { thread = settle(thread, modified: modified) }
                    threads.append(thread)
                }
            }
        }
        return threads
    }

    private static func settle(_ thread: AgentThread, modified: Date) -> AgentThread {
        let age = Date().timeIntervalSince(modified)
        let state: ThreadState = age < 30 ? .working : age < staleAfter ? .waiting : .stopped
        return AgentThread(id: thread.id, title: thread.title, source: thread.source, state: state, since: state.isActive ? thread.since : modified)
    }

    private static func claudeSession(_ file: URL, modified: Date) -> AgentThread? {
        var title: String?
        var lastPrompt: String?
        var promptTime: Date?
        var endedTurn = false
        for line in tailLines(file.path) {
            guard let object = json(line), let type = object["type"] as? String else { continue }
            if object["entrypoint"] as? String == "t3-code" { return nil }
            switch type {
            case "custom-title": title = object["customTitle"] as? String ?? title
            case "ai-title", "summary": title = title ?? (object["aiTitle"] ?? object["summary"]) as? String
            case "last-prompt": lastPrompt = object["lastPrompt"] as? String
            case "user":
                let content = (object["message"] as? [String: Any])?["content"]
                let isPrompt = content is String || ((content as? [[String: Any]])?.contains { $0["type"] as? String == "text" } ?? false)
                if isPrompt {
                    promptTime = (object["timestamp"] as? String).flatMap(parseDate)
                    endedTurn = false
                }
            case "assistant":
                endedTurn = (object["message"] as? [String: Any])?["stop_reason"] as? String == "end_turn"
            default: break
            }
        }
        let age = Date().timeIntervalSince(modified)
        let state: ThreadState = age < 30 ? .working : endedTurn ? .done : age < staleAfter ? .waiting : .stopped
        let name = title ?? lastPrompt.map(firstLine) ?? "Claude Code session"
        return AgentThread(id: "claude:" + file.deletingPathExtension().lastPathComponent, title: name, source: .claudeCode, state: state, since: state.isActive ? (promptTime ?? modified) : modified)
    }

    // MARK: Helpers

    private static func tailLines(_ path: String, bytes: UInt64 = 1 << 20) -> [Substring] {
        guard let handle = FileHandle(forReadingAtPath: path) else { return [] }
        defer { try? handle.close() }
        let size = (try? handle.seekToEnd()) ?? 0
        let start = size > bytes ? size - bytes : 0
        try? handle.seek(toOffset: start)
        let text = String(decoding: handle.readDataToEndOfFile(), as: UTF8.self)
        let lines = text.split(separator: "\n")
        return start > 0 ? Array(lines.dropFirst()) : lines
    }

    private static func json(_ line: Substring) -> [String: Any]? {
        try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any]
    }

    private static func modificationDate(_ path: String) -> Date? {
        (try? FileManager.default.attributesOfItem(atPath: path))?[.modificationDate] as? Date
    }

    private static func firstLine(_ text: String) -> String {
        let line = text.split(whereSeparator: \.isNewline).first.map(String.init) ?? text
        return line.count > 80 ? String(line.prefix(80)) + "…" : line
    }

    static func parseDate(_ text: String) -> Date? {
        (try? Date.ISO8601FormatStyle(includingFractionalSeconds: true).parse(text)) ?? (try? Date.ISO8601FormatStyle().parse(text))
    }

    private static func isoString(_ date: Date) -> String {
        date.formatted(Date.ISO8601FormatStyle(includingFractionalSeconds: true))
    }
}

final class ParseCache: @unchecked Sendable {
    private let lock = NSLock()
    private var entries: [String: (modified: Date, thread: AgentThread?)] = [:]

    func get(_ path: String, _ modified: Date) -> AgentThread?? {
        lock.withLock { entries[path].flatMap { $0.modified == modified ? .some($0.thread) : nil } }
    }

    func set(_ path: String, _ modified: Date, _ thread: AgentThread?) {
        lock.withLock { entries[path] = (modified, thread) }
    }
}

enum SQLiteReader {
    static func rows(_ path: String, _ sql: String, _ arguments: [String] = []) -> [[String?]] {
        guard FileManager.default.fileExists(atPath: path),
              let encoded = path.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) else { return [] }
        var db: OpaquePointer?
        defer { sqlite3_close(db) }
        guard sqlite3_open_v2("file:\(encoded)?mode=ro", &db, SQLITE_OPEN_READONLY | SQLITE_OPEN_URI, nil) == SQLITE_OK else { return [] }
        sqlite3_busy_timeout(db, 500)
        var statement: OpaquePointer?
        defer { sqlite3_finalize(statement) }
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else { return [] }
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        for (index, argument) in arguments.enumerated() {
            sqlite3_bind_text(statement, Int32(index + 1), argument, -1, transient)
        }
        var rows: [[String?]] = []
        let columns = sqlite3_column_count(statement)
        while sqlite3_step(statement) == SQLITE_ROW {
            rows.append((0..<columns).map { column in
                sqlite3_column_text(statement, column).map { String(cString: $0) }
            })
        }
        return rows
    }
}
