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

// What a Claude Code session's last turn is waiting on: a question for the user, or a tool that has not returned yet.
enum PendingTool: Sendable {
    case none, question, tool
}

struct AgentThread: Identifiable, Sendable, Equatable {
    let id: String
    let title: String
    let source: Source
    let state: ThreadState
    let since: Date
    let project: String
    var provider = ""
    var driver = ""
    var pending = PendingTool.none

    // T3 Code runs a thread that has no project in its scratch folder and calls it No Project.
    var projectName: String {
        project == AgentThread.t3Scratch ? "No Project" : (project as NSString).lastPathComponent
    }

    static let t3Scratch = FileManager.default.homeDirectoryForCurrentUser.appending(path: ".t3/scratch").standardizedFileURL.path

    func with(state: ThreadState, since: Date) -> AgentThread {
        AgentThread(id: id, title: title, source: source, state: state, since: since, project: project, provider: provider, driver: driver, pending: pending)
    }
}

enum ThreadScanner {
    static let doneWindow: TimeInterval = 6 * 3600
    static let staleAfter: TimeInterval = 30 * 60

    static func scan(previous: [AgentThread]) -> [AgentThread] {
        let cutoff = Date().addingTimeInterval(-doneWindow)
        func kept(_ source: Source) -> [AgentThread] { previous.filter { $0.source == source } }
        return (t3(after: cutoff) ?? kept(.t3)) + (codex(after: cutoff) ?? kept(.codex)) + claudeCode(after: cutoff)
    }

    private static let home = FileManager.default.homeDirectoryForCurrentUser
    private static let cache = ParseCache()

    // MARK: T3 Code

    private static func t3(after cutoff: Date) -> [AgentThread]? {
        // A thread's state is its last run that started, as T3 Code shows it. A follow-up still queued behind the running turn,
        // or one cancelled before it began, such as a message steered into that turn, leaves the running turn in charge.
        // A thread with no started run, such as a new one still queued, falls back to its newest run.
        let sql = """
        WITH latest AS (
          SELECT thread_id, COALESCE(MAX(CASE WHEN status <> 'queued'
            AND NOT (status = 'cancelled' AND (NOT json_valid(payload_json) OR json_extract(payload_json, '$.startedAt') IS NULL))
            THEN ordinal END), MAX(ordinal)) AS ordinal
          FROM orchestration_v2_projection_runs GROUP BY thread_id
        )
        SELECT r.thread_id, t.title, r.status, r.requested_at, r.completed_at, r.ordinal,
          EXISTS(SELECT 1 FROM orchestration_v2_projection_runtime_requests q
                 WHERE q.thread_id = r.thread_id AND q.status NOT IN ('resolved', 'cancelled')),
          p.workspace_root,
          COALESCE(r.provider_instance_id, r.provider),
          EXISTS(SELECT 1 FROM orchestration_v2_projection_provider_threads pt,
                   json_each(CASE WHEN json_valid(pt.payload_json) AND json_type(pt.payload_json, '$.pendingBackgroundTasks') = 'array'
                             THEN pt.payload_json END, '$.pendingBackgroundTasks') b
                 WHERE pt.provider_thread_id = r.provider_thread_id
                   AND CASE WHEN b.type = 'object' THEN json_extract(b.value, '$.awaited') END = 1)
        FROM latest l
        JOIN orchestration_v2_projection_runs r ON r.thread_id = l.thread_id AND r.ordinal = l.ordinal
        JOIN orchestration_v2_projection_threads t ON t.thread_id = r.thread_id
        LEFT JOIN projection_projects p ON p.project_id = t.project_id
        WHERE t.deleted_at IS NULL AND t.archived_at IS NULL
          AND (r.status IN ('queued', 'preparing', 'starting', 'running', 'waiting') OR r.completed_at > ?)
        """
        let path = home.appending(path: ".t3/userdata/statev2.sqlite").path
        guard let rows = SQLiteReader.rows(path, sql, [isoString(cutoff)]) else { return nil }
        let providers = t3ProviderNames()
        var latest: [String: (ordinal: Int, thread: AgentThread)] = [:]
        for row in rows {
            guard let id = row[0], let status = row[2], let started = row[3].flatMap(parseDate) else { continue }
            let ordinal = Int(row[5] ?? "") ?? 0
            if let known = latest[id], known.ordinal >= ordinal { continue }
            var state: ThreadState = switch status {
            case "waiting": .waiting
            case "queued", "preparing", "starting", "running": row[6] == "1" ? .waiting : .working
            case "completed": .done
            default: .stopped
            }
            // An agent that ended its turn to wait on a background command, such as a long build, waits as T3 Code shows it,
            // timed from when the wait began, and keeps the Mac awake: T3 Code wakes it with a new run when the command ends.
            // Past two hours, Claude Code has stopped the command.
            let ended = row[4].flatMap(parseDate) ?? started
            let waitsOnCommand = state == .done && row[9] == "1" && Date().timeIntervalSince(ended) < 2 * 3600
            if waitsOnCommand { state = .waiting }
            let since = state.isActive && !waitsOnCommand ? started : ended
            let instance = row[8] ?? ""
            let provider = providers[instance] ?? (name: t3DriverName(instance), driver: instance)
            latest[id] = (ordinal, AgentThread(id: "t3:" + id, title: row[1] ?? "Thread", source: .t3, state: state, since: since, project: ProjectRoot.of(row[7]), provider: provider.name, driver: provider.driver, pending: waitsOnCommand ? .tool : .none))
        }
        return latest.values.map(\.thread)
    }

    // T3 Code names each provider instance in its settings; an instance without a name shows its driver's name, as T3 Code does.
    // The driver is kept for the icon color, with an ACP agent's instance id standing in for its driver so Mistral Vibe stays apart from other ACP agents.
    private static func t3ProviderNames() -> [String: (name: String, driver: String)] {
        let url = home.appending(path: ".t3/userdata/settings.json")
        guard let data = try? Data(contentsOf: url),
              let settings = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let instances = settings["providerInstances"] as? [String: [String: Any]] else { return [:] }
        return instances.reduce(into: [:]) { names, entry in
            let name = (entry.value["displayName"] as? String)?.trimmingCharacters(in: .whitespaces)
            let driver = entry.value["driver"] as? String ?? entry.key
            names[entry.key] = (name?.isEmpty == false ? name! : t3DriverName(driver), driver == "acpRegistry" ? entry.key : driver)
        }
    }

    private static func t3DriverName(_ driver: String) -> String {
        switch driver {
        case "claudeAgent": "Claude Code"
        case "codex": "Codex"
        case "antigravity": "Antigravity"
        case "muse": "Muse"
        case "cursor": "Cursor"
        case "opencode": "OpenCode"
        default: driver
        }
    }

    // MARK: Codex

    private static func codex(after cutoff: Date) -> [AgentThread]? {
        let sql = """
        SELECT id, COALESCE(NULLIF(name, ''), NULLIF(title, ''), first_user_message), rollout_path, cwd
        FROM threads
        WHERE archived = 0 AND updated_at > ? AND COALESCE(originator, '') NOT IN ('T3 Code', 't3code_desktop')
        """
        let path = home.appending(path: ".codex/state_5.sqlite").path
        guard let rows = SQLiteReader.rows(path, sql, [String(Int(cutoff.timeIntervalSince1970))]) else { return nil }
        return rows.compactMap { row in
            guard let id = row[0], let rollout = row[2] else { return nil }
            let modified = modificationDate(rollout) ?? .distantPast
            let age = Date().timeIntervalSince(modified)
            let title = firstLine(row[1] ?? "Codex thread")
            if let cached = cache.get(rollout, modified), let thread = cached, thread.title == title {
                guard thread.state.isActive, age > staleAfter else { return thread }
                return thread.with(state: .stopped, since: modified)
            }
            var state = ThreadState.stopped
            var since = modified
            var sawTurn = false
            for line in tailLines(rollout) {
                guard let object = json(line), object["type"] as? String == "event_msg",
                      let type = (object["payload"] as? [String: Any])?["type"] as? String,
                      let time = (object["timestamp"] as? String).flatMap(parseDate) else { continue }
                switch type {
                case "task_started": state = .working; since = time; sawTurn = true
                case "task_complete": state = .done; since = time; sawTurn = true
                case "turn_aborted": state = .stopped; since = time; sawTurn = true
                default:
                    if type.hasSuffix("approval_request") || type == "request_user_input" {
                        if state == .working { state = .waiting }
                    } else if state == .waiting {
                        state = .working
                    }
                }
            }
            if !sawTurn, age < 30 { state = .working }
            if state.isActive, age > staleAfter { state = .stopped; since = modified }
            let thread = AgentThread(id: "codex:" + id, title: title, source: .codex, state: state, since: since, project: ProjectRoot.of(row[3]))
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
                          modified > cutoff, !isArchived(file) else { continue }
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

    // The Claude app archives a session by writing <session>/archived.json next to its transcript. An archived session is not running.
    private static func isArchived(_ file: URL) -> Bool {
        let marker = file.deletingPathExtension().appending(path: "archived.json")
        guard let data = FileManager.default.contents(atPath: marker.path),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return false }
        return object["archived"] as? Bool ?? true
    }

    private static func settle(_ thread: AgentThread, modified: Date) -> AgentThread {
        let state = claudeState(endedTurn: false, pending: thread.pending, modified: modified)
        return thread.with(state: state, since: state.isActive ? thread.since : modified)
    }

    // A question waits on the user at once. A tool that has not returned, such as a long build, is working however quiet the file is.
    // With nothing pending, a quiet file means Claude is stuck or waiting on a permission prompt, which the transcript does not record.
    private static func claudeState(endedTurn: Bool, pending: PendingTool, modified: Date) -> ThreadState {
        let age = Date().timeIntervalSince(modified)
        if endedTurn { return .done }
        if age >= staleAfter { return .stopped }
        switch pending {
        case .question: return .waiting
        case .tool: return .working
        case .none: return age < 30 ? .working : .waiting
        }
    }

    private static let questionTools: Set<String> = ["AskUserQuestion", "ExitPlanMode"]

    private static func claudeSession(_ file: URL, modified: Date) -> AgentThread? {
        var title: String?
        var lastPrompt: String?
        var promptTime: Date?
        var endedTurn = false
        var cwd: String?
        var tools: [String: String] = [:]
        for line in tailLines(file.path) {
            guard let object = json(line), let type = object["type"] as? String else { continue }
            if object["entrypoint"] as? String == "t3-code" { return nil }
            cwd = object["cwd"] as? String ?? cwd
            switch type {
            case "custom-title": title = object["customTitle"] as? String ?? title
            case "ai-title", "summary": title = title ?? (object["aiTitle"] ?? object["summary"]) as? String
            case "last-prompt": lastPrompt = object["lastPrompt"] as? String
            case "user":
                // A notice saved to the transcript only, such as a background command reported stopped when the app reopens a session, never reaches Claude and starts no turn.
                if object["queueTranscriptOnly"] as? Bool == true { continue }
                let content = (object["message"] as? [String: Any])?["content"]
                let blocks = content as? [[String: Any]] ?? []
                for block in blocks where block["type"] as? String == "tool_result" {
                    if let id = block["tool_use_id"] as? String { tools[id] = nil }
                }
                let isPrompt = content is String || blocks.contains { $0["type"] as? String == "text" }
                if isPrompt {
                    promptTime = (object["timestamp"] as? String).flatMap(parseDate)
                    endedTurn = false
                    tools = [:]
                }
            case "assistant":
                let message = object["message"] as? [String: Any]
                for block in message?["content"] as? [[String: Any]] ?? [] where block["type"] as? String == "tool_use" {
                    if let id = block["id"] as? String { tools[id] = block["name"] as? String ?? "" }
                }
                endedTurn = message?["stop_reason"] as? String == "end_turn"
            default: break
            }
        }
        let pending: PendingTool = tools.isEmpty ? .none : tools.values.contains(where: questionTools.contains) ? .question : .tool
        let state = claudeState(endedTurn: endedTurn, pending: pending, modified: modified)
        let name = title ?? lastPrompt.map(firstLine) ?? "Claude Code session"
        return AgentThread(id: "claude:" + file.deletingPathExtension().lastPathComponent, title: name, source: .claudeCode, state: state, since: state.isActive ? (promptTime ?? modified) : modified, project: ProjectRoot.of(cwd), pending: pending)
    }

    // MARK: Helpers

    private static func tailLines(_ path: String, bytes: UInt64 = 1 << 20) -> [Substring] {
        guard let handle = FileHandle(forReadingAtPath: path) else { return [] }
        defer { try? handle.close() }
        let size = (try? handle.seekToEnd()) ?? 0
        let start = size > bytes ? size - bytes : 0
        try? handle.seek(toOffset: start)
        let text = String(decoding: (try? handle.readToEnd()) ?? Data(), as: UTF8.self)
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

enum ProjectRoot {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var known: [String: String] = [:]

    static func of(_ path: String?) -> String {
        guard let path, !path.isEmpty else { return "" }
        if let root = lock.withLock({ known[path] }) { return root }
        let root = find(path)
        lock.withLock { known[path] = root }
        return root
    }

    // A worktree's .git is a file that points into the main checkout's .git/worktrees, so all worktrees of a repository share one root.
    private static func find(_ path: String) -> String {
        var folder = URL(fileURLWithPath: path).standardizedFileURL
        while folder.path != "/" {
            let git = folder.appending(path: ".git")
            var isFolder: ObjCBool = false
            if FileManager.default.fileExists(atPath: git.path, isDirectory: &isFolder) {
                if isFolder.boolValue { return folder.path }
                if let text = try? String(contentsOf: git, encoding: .utf8),
                   let pointer = text.split(separator: "gitdir:").last?.trimmingCharacters(in: .whitespacesAndNewlines),
                   let range = pointer.range(of: "/.git/worktrees/") {
                    return String(pointer[..<range.lowerBound])
                }
                return folder.path
            }
            folder.deleteLastPathComponent()
        }
        return path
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
    static func rows(_ path: String, _ sql: String, _ arguments: [String] = []) -> [[String?]]? {
        guard FileManager.default.fileExists(atPath: path) else { return [] }
        guard let encoded = path.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) else { return nil }
        var db: OpaquePointer?
        defer { sqlite3_close(db) }
        guard sqlite3_open_v2("file:\(encoded)?mode=ro", &db, SQLITE_OPEN_READONLY | SQLITE_OPEN_URI, nil) == SQLITE_OK else { return nil }
        sqlite3_busy_timeout(db, 500)
        var statement: OpaquePointer?
        defer { sqlite3_finalize(statement) }
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else { return nil }
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        for (index, argument) in arguments.enumerated() {
            sqlite3_bind_text(statement, Int32(index + 1), argument, -1, transient)
        }
        var rows: [[String?]] = []
        let columns = sqlite3_column_count(statement)
        var result = sqlite3_step(statement)
        while result == SQLITE_ROW {
            rows.append((0..<columns).map { column in
                sqlite3_column_text(statement, column).map { String(cString: $0) }
            })
            result = sqlite3_step(statement)
        }
        return result == SQLITE_DONE ? rows : nil
    }
}
