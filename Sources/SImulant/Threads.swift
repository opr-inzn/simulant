import Foundation
import SQLite3

enum Source: String, Sendable {
    case t3 = "T3 Code"
    case codex = "Codex"
    case claudeCode = "Claude Code"
    case antigravity = "Antigravity"
    case muse = "Muse Code"
    case vibe = "Mistral Vibe"

    var bundleID: String? {
        switch self {
        case .t3: "com.t3tools.t3code"
        case .codex: "com.openai.codex"
        case .claudeCode, .antigravity, .muse, .vibe: nil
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
    var pending = PendingTool.none
    // When the user's prompt set off the work, which can span several turns: a background command or subagent that finishes starts a new one.
    var workStarted: Date?
    // When a Claude Code session last wrote something of a turn. Its file can change long after that, as when it is renamed.
    var lastTurn: Date?
    // When a thread that waits on background work ended its turn.
    var waitingSince: Date?

    // T3 Code runs a thread that has no project in its scratch folder and calls it No Project.
    // The Codex app makes each such thread a folder of its own, such as ~/Documents/Codex/2026-12-24/new-chat.
    var projectName: String {
        project == AgentThread.t3Scratch || AgentThread.isCodexScratch(project) ? "No Project" : (project as NSString).lastPathComponent
    }

    static func isCodexScratch(_ path: String) -> Bool {
        guard path.hasPrefix(codexScratch) else { return false }
        return path.dropFirst(codexScratch.count).wholeMatch(of: /\d{4}-\d{2}-\d{2}\/[^\/]+\/?/) != nil
    }

    private static let codexScratch = FileManager.default.homeDirectoryForCurrentUser.appending(path: "Documents/Codex").standardizedFileURL.path + "/"

    static let t3Scratch = FileManager.default.homeDirectoryForCurrentUser.appending(path: ".t3/scratch").standardizedFileURL.path

    func with(state: ThreadState, since: Date) -> AgentThread {
        AgentThread(id: id, title: title, source: source, state: state, since: since, project: project, provider: provider, pending: pending, workStarted: workStarted, lastTurn: lastTurn)
    }
}

enum ThreadScanner {
    static let doneWindow: TimeInterval = 6 * 3600
    static let staleAfter: TimeInterval = 30 * 60

    static func scan(previous: [AgentThread]) -> [AgentThread] {
        let cutoff = Date().addingTimeInterval(-doneWindow)
        func kept(_ source: Source) -> [AgentThread] { previous.filter { $0.source == source } }
        let threads = (t3(after: cutoff) ?? kept(.t3)) + (codex(after: cutoff) ?? kept(.codex)) + claudeCode(after: cutoff)
            + (antigravity(after: cutoff, previous: kept(.antigravity)) ?? kept(.antigravity)) + muse(after: cutoff)
            + (vibe(after: cutoff) ?? kept(.vibe))
        // Files that have not changed since the cutoff are skipped, so what was learned about them is no longer needed.
        cache.prune(before: cutoff)
        stepCache.prune(before: cutoff)
        museProgress.prune(before: cutoff)
        claudeProgress.prune(before: cutoff)
        codexProgress.prune(before: cutoff)
        // A thread can be written to long after its last turn, as when Codex saves a changed setting, which does not make it recent.
        return threads.filter { $0.state.isActive || $0.since > cutoff }
    }

    private static let home = FileManager.default.homeDirectoryForCurrentUser
    private static let cache = ParseCache<AgentThread?>()
    private static let stepCache = ParseCache<Int?>()
    private static let museProgress = ParseCache<MuseProgress>()
    private static let claudeProgress = ParseCache<ClaudeProgress>()
    private static let codexProgress = ParseCache<CodexProgress>()
    private static let transcripts = TranscriptIndex()
    private static let providerCache = ParseCache<[String: String]>()
    private static let t3RowsCache = StampCache<(threads: [[String?]], subagents: [[String?]])>()
    private static let t3VibeIdsCache = StampCache<String>()
    private static let codexRowsCache = StampCache<[[String?]]>()
    private static let antigravitySummariesCache = StampCache<[String: [String?]]>()
    private static let eventMsgMarker = Data("\"event_msg\"".utf8)
    private static let setEnvelopeMarker = Data("set_envelope".utf8)

    // MARK: T3 Code

    private static func t3(after cutoff: Date) -> [AgentThread]? {
        // A thread's state is its last run that started, as T3 Code shows it. A follow-up still queued behind the running turn,
        // or one cancelled before it began, such as a message steered into that turn, leaves the running turn in charge.
        // A thread with no started run, such as a new one still queued, falls back to its newest run.
        // Ending a run also updates its thread, so only threads updated since the cutoff or with an active run are looked at, not the thousands of older ones.
        let sql = """
        WITH latest AS (
          SELECT thread_id, COALESCE(MAX(CASE WHEN status <> 'queued'
            AND NOT (status = 'cancelled' AND (NOT json_valid(payload_json) OR json_extract(payload_json, '$.startedAt') IS NULL))
            THEN ordinal END), MAX(ordinal)) AS ordinal
          FROM orchestration_v2_projection_runs
          WHERE thread_id IN (SELECT thread_id FROM orchestration_v2_projection_threads WHERE deleted_at IS NULL AND archived_at IS NULL AND updated_at > ?1
            UNION SELECT thread_id FROM orchestration_v2_projection_runs WHERE status IN ('queued', 'preparing', 'starting', 'running', 'waiting'))
          GROUP BY thread_id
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
                   AND CASE WHEN b.type = 'object' THEN json_extract(b.value, '$.awaited') END = 1),
          (SELECT MAX(s.updated_at) FROM orchestration_v2_projection_subagents s
                 WHERE s.thread_id = r.thread_id AND s.status IN ('pending', 'running', 'waiting') AND s.updated_at > ?1),
          CASE WHEN json_valid(r.payload_json) THEN json_extract(r.payload_json, '$.workStartedAt') END
        FROM latest l
        JOIN orchestration_v2_projection_runs r ON r.thread_id = l.thread_id AND r.ordinal = l.ordinal
        JOIN orchestration_v2_projection_threads t ON t.thread_id = r.thread_id
        LEFT JOIN projection_projects p ON p.project_id = t.project_id
        WHERE t.deleted_at IS NULL AND t.archived_at IS NULL
          AND (r.status IN ('queued', 'preparing', 'starting', 'running', 'waiting') OR r.completed_at > ?1)
        """
        // The subagents a provider runs itself, such as Claude Code's, have no runs of their own. One that T3 Code delegated is a thread with runs, which the query above finds.
        // A subagent that changes also updates its thread, so here too only threads updated since the cutoff are looked at.
        let subagentSQL = """
        SELECT s.subagent_id, CASE WHEN json_valid(s.payload_json) THEN json_extract(s.payload_json, '$.title') END, s.status, s.started_at, p.workspace_root, COALESCE(s.provider_instance_id, s.provider), s.updated_at
        FROM orchestration_v2_projection_subagents s
        JOIN orchestration_v2_projection_threads t ON t.thread_id = s.thread_id
        LEFT JOIN projection_projects p ON p.project_id = t.project_id
        WHERE s.thread_id IN (SELECT thread_id FROM orchestration_v2_projection_threads WHERE deleted_at IS NULL AND archived_at IS NULL AND updated_at > ?1)
          AND s.origin = 'provider_native' AND s.status IN ('pending', 'running', 'waiting') AND s.updated_at > ?1
          AND t.deleted_at IS NULL AND t.archived_at IS NULL
        """
        let path = home.appending(path: ".t3/userdata/statev2.sqlite").path
        let stamp = SQLiteReader.stamp(path)
        let rows: [[String?]]
        let subagentRows: [[String?]]
        if let stamp, let cached = t3RowsCache.get(stamp) {
            (rows, subagentRows) = cached
        } else {
            // Opening this database takes longer than reading from it, so both share one connection.
            let results = SQLiteReader.rows(path, [sql, subagentSQL], [isoString(cutoff)])
            guard let fresh = results[0] else { return nil }
            // A T3 Code version without this table still shows its threads.
            let freshSubagents = results[1] ?? []
            if let stamp { t3RowsCache.set(stamp, (fresh, freshSubagents)) }
            (rows, subagentRows) = (fresh, freshSubagents)
        }
        let providers = t3ProviderNames()
        func provider(_ instance: String) -> String {
            providers[instance] ?? t3DriverName(instance)
        }
        // The rows are kept while the database does not change, so a subagent that T3 Code left marked as running when it quit is checked for its age here too.
        func isFresh(_ updated: String?) -> Bool { updated.flatMap(parseDate).map { $0 > cutoff } ?? false }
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
            // and keeps the Mac awake: T3 Code wakes it with a new run when the command ends.
            // Past two hours, Claude Code has stopped the command.
            let ended = row[4].flatMap(parseDate) ?? started
            let waitsOnCommand = state == .done && row[9] == "1" && Date().timeIntervalSince(ended) < 2 * 3600
            // It waits the same way on subagents that are still running, which wake it when they finish.
            let waitsOnWork = waitsOnCommand || (state == .done && isFresh(row[10]))
            if waitsOnWork { state = .waiting }
            if !state.isActive, ended <= cutoff { continue }
            // A run that finished background work started carries the time the user's prompt set the work off, so the time does not start over with each one.
            let since = state.isActive ? row[11].flatMap(parseDate) ?? started : ended
            latest[id] = (ordinal, AgentThread(id: "t3:" + id, title: row[1] ?? "Thread", source: .t3, state: state, since: since, project: ProjectRoot.of(row[7]), provider: provider(row[8] ?? ""), pending: waitsOnWork ? .tool : .none, waitingSince: waitsOnWork ? ended : nil))
        }
        let subagents = subagentRows.compactMap { row -> AgentThread? in
            guard let id = row[0], let started = row[3].flatMap(parseDate), isFresh(row[6]) else { return nil }
            return AgentThread(id: "t3:" + id, title: row[1] ?? "Subagent", source: .t3, state: row[2] == "waiting" ? .waiting : .working, since: started, project: ProjectRoot.of(row[4]), provider: provider(row[5] ?? ""))
        }
        return latest.values.map(\.thread) + subagents
    }

    // T3 Code names each provider instance in its settings; an instance without a name shows its driver's name, as T3 Code does.
    private static func t3ProviderNames() -> [String: String] {
        let url = home.appending(path: ".t3/userdata/settings.json")
        guard let modified = modificationDate(url.path) else { return [:] }
        if let cached = providerCache.get(url.path, modified) { return cached }
        guard let data = try? Data(contentsOf: url),
              let settings = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let instances = settings["providerInstances"] as? [String: [String: Any]] else { return [:] }
        let names: [String: String] = instances.reduce(into: [:]) { names, entry in
            let name = (entry.value["displayName"] as? String)?.trimmingCharacters(in: .whitespaces)
            let driver = entry.value["driver"] as? String ?? entry.key
            names[entry.key] = name?.isEmpty == false ? name! : t3DriverName(driver)
        }
        providerCache.set(url.path, modified, names)
        return names
    }

    private static func t3DriverName(_ driver: String) -> String {
        switch driver {
        case "claudeAgent": "Claude Code"
        case "codex": "Codex"
        case "antigravity": "Antigravity"
        case "muse": "Muse"
        case "cursor": "Cursor"
        case "grok": "Grok"
        case "opencode": "OpenCode"
        default: driver
        }
    }

    // MARK: Codex

    private static func codex(after cutoff: Date) -> [AgentThread]? {
        let sql = """
        SELECT id, COALESCE(NULLIF(name, ''), NULLIF(title, ''), first_user_message), rollout_path, cwd, updated_at,
          source, agent_path, agent_nickname
        FROM threads
        WHERE archived = 0 AND updated_at > ? AND COALESCE(originator, '') NOT IN ('T3 Code', 't3code_desktop')
        """
        let path = home.appending(path: ".codex/state_5.sqlite").path
        let cutoffSec = Int(cutoff.timeIntervalSince1970)
        let stamp = SQLiteReader.stamp(path)
        let rows: [[String?]]
        if let stamp, let cached = codexRowsCache.get(stamp) {
            rows = cached
        } else {
            guard let fresh = SQLiteReader.rows(path, sql, [String(cutoffSec)]) else { return nil }
            if let stamp { codexRowsCache.set(stamp, fresh) }
            rows = fresh
        }
        // A subagent is listed only while it runs. The guardian, which checks commands before Codex runs them, is part of the thread it checks.
        return rows.compactMap { row in
            // The source is a word such as cli, or for a subagent an object that says what started it.
            let subagent = row[5].flatMap { json(Data($0.utf8)) }?["subagent"]
            if (subagent as? [String: Any])?["other"] as? String == "guardian" { return nil }
            guard let thread = codexThread(row, cutoffSec: cutoffSec), subagent == nil || thread.state.isActive else { return nil }
            return thread
        }
    }

    private static func codexThread(_ row: [String?], cutoffSec: Int) -> AgentThread? {
        guard let id = row[0], let rollout = row[2] else { return nil }
        if let updatedAt = row[4].flatMap(Int.init), updatedAt <= cutoffSec { return nil }
        let modified = modificationDate(rollout) ?? .distantPast
        let age = Date().timeIntervalSince(modified)
        // A subagent has no title, only a path such as /root/flow_audit and a nickname.
        let task = row[6]?.split(separator: "/").last?.replacingOccurrences(of: "_", with: " ")
        let taskTitle = task.map { $0.prefix(1).uppercased() + $0.dropFirst() }
        let title = [row[1], taskTitle, row[7]].compactMap { $0 }.first { !$0.isEmpty }.map(firstLine) ?? "Codex thread"
        if let cached = cache.get(rollout, modified), let thread = cached, thread.title == title {
            guard thread.state.isActive, age > staleAfter else { return thread }
            return thread.with(state: .stopped, since: modified)
        }
        var progress = codexProgress.latest(rollout) ?? CodexProgress()
        let lines = progress.position.newLines(rollout)
        if progress.position.restarted { progress = CodexProgress(position: progress.position) }
        for line in lines where line.range(of: eventMsgMarker) != nil {
            if let object = json(line) { progress.read(object) }
        }
        codexProgress.set(rollout, modified, progress)
        var state = progress.state ?? .stopped
        var since = progress.since ?? modified
        if progress.state == nil, age < 30 { state = .working }
        if state.isActive, age > staleAfter { state = .stopped; since = modified }
        let thread = AgentThread(id: "codex:" + id, title: title, source: .codex, state: state, since: since, project: ProjectRoot.of(row[3]))
        cache.set(rollout, modified, thread)
        return thread
    }

    // MARK: Claude Code

    private static func claudeCode(after cutoff: Date) -> [AgentThread] {
        let fm = FileManager.default
        let configs = (try? fm.contentsOfDirectory(atPath: home.path))?.filter { $0.hasPrefix(".claude") } ?? []
        var threads: [AgentThread] = []
        for config in configs {
            let projects = home.appending(path: config).appending(path: "projects")
            let running = runningClaudeSessions(home.appending(path: config).appending(path: "sessions"))
            for (path, modified) in transcripts.recent(in: projects.path, open: running, after: cutoff) {
                let file = URL(fileURLWithPath: path)
                if isArchived(file) { continue }
                let cached = cache.get(file.path, modified)
                let parsed = cached ?? claudeSession(file, modified: modified)
                if cached == nil { cache.set(file.path, modified, parsed) }
                guard let parsed else { continue }
                var thread = parsed
                if thread.state.isActive { thread = settle(thread, modified: modified) }
                let isOpen = running?.contains(file.deletingPathExtension().lastPathComponent) ?? true
                let subagents = isOpen ? claudeSubagents(of: thread, file) : []
                // A session whose subagents still run is not over: they work inside its turn, which writes nothing meanwhile, or in the background, and wake it when they finish.
                if !subagents.isEmpty, !thread.state.isActive {
                    thread = parsed.with(state: parsed.pending == .tool ? .working : .waiting, since: parsed.workStarted ?? parsed.since)
                    thread.pending = .tool
                    if thread.state == .waiting { thread.waitingSince = parsed.lastTurn ?? modified }
                }
                threads += subagents
                // A session that was quit in the middle of a turn leaves a transcript that looks like it is still going.
                if thread.state.isActive, !isOpen, Date().timeIntervalSince(modified) >= 30 {
                    thread = thread.with(state: .stopped, since: thread.lastTurn ?? modified)
                }
                threads.append(thread)
            }
        }
        return threads
    }

    // Claude Code writes each subagent's conversation to <session>/subagents/agent-<id>.jsonl, with its task and whether it finished in agent-<id>.meta.json beside it.
    private static func claudeSubagents(of parent: AgentThread, _ session: URL) -> [AgentThread] {
        let folder = session.deletingPathExtension().appending(path: "subagents")
        let keys: Set<URLResourceKey> = [.contentModificationDateKey, .creationDateKey]
        guard let files = FileManager.default.enumerator(at: folder, includingPropertiesForKeys: Array(keys)) else { return [] }
        return files.compactMap { entry in
            guard let file = entry as? URL, file.pathExtension == "jsonl", file.lastPathComponent.hasPrefix("agent-"),
                  let values = try? file.resourceValues(forKeys: keys), let modified = values.contentModificationDate,
                  Date().timeIntervalSince(modified) < staleAfter else { return nil }
            let metaPath = file.deletingPathExtension().path + ".meta.json"
            let meta = FileManager.default.contents(atPath: metaPath).flatMap(json) ?? [:]
            // A finished subagent can be sent another message, and then its conversation is newer than the note that it finished.
            let ended = meta["finished"] as? Bool == true || meta["stoppedByUser"] as? Bool == true
            if ended, let noted = modificationDate(metaPath), noted.addingTimeInterval(5) >= modified { return nil }
            let cached = cache.get(file.path, modified)
            let parsed = cached ?? claudeSession(file, modified: modified)
            if cached == nil { cache.set(file.path, modified, parsed) }
            guard let parsed, parsed.state.isActive else { return nil }
            return AgentThread(id: "claude:" + file.deletingPathExtension().lastPathComponent, title: meta["description"] as? String ?? "Subagent", source: .claudeCode,
                               state: .working, since: values.creationDate ?? parsed.since, project: parent.project)
        }
    }

    // Claude Code keeps sessions/<pid>.json for each session that is open. An older version keeps no such folder, and then nothing is known.
    private static func runningClaudeSessions(_ folder: URL) -> Set<String>? {
        guard let files = try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil) else { return nil }
        return Set(files.compactMap { file in
            // A session that crashed leaves its file behind.
            guard file.pathExtension == "json", let pid = pid_t(file.deletingPathExtension().lastPathComponent), kill(pid, 0) == 0 || errno == EPERM,
                  let data = try? Data(contentsOf: file) else { return nil }
            return json(data)?["sessionId"] as? String
        })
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
        return thread.with(state: state, since: state.isActive ? thread.since : thread.lastTurn ?? modified)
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
        var progress = claudeProgress.latest(file.path) ?? ClaudeProgress()
        // T3 Code shows the sessions it starts itself.
        if !progress.isT3 {
            let lines = progress.position.newLines(file.path)
            if progress.position.restarted { progress = ClaudeProgress(position: progress.position) }
            for line in lines where !progress.isT3 {
                if let object = json(line) { progress.read(object) }
            }
        }
        claudeProgress.set(file.path, modified, progress)
        // A session where nothing was asked, such as one opened only for /login, is not a thread.
        guard !progress.isT3, progress.sawTurn else { return nil }
        let tools = progress.tools
        let pending: PendingTool = tools.isEmpty ? .none : tools.values.contains(where: questionTools.contains) ? .question : .tool
        let state = progress.interrupted ? .stopped : claudeState(endedTurn: progress.endedTurn, pending: pending, modified: modified)
        let name = progress.title ?? progress.lastPrompt.map(firstLine) ?? "Claude Code session"
        return AgentThread(id: "claude:" + file.deletingPathExtension().lastPathComponent, title: name, source: .claudeCode, state: state, since: state.isActive ? (progress.promptTime ?? modified) : progress.lastTurn ?? modified, project: ProjectRoot.of(progress.cwd), pending: pending, workStarted: progress.promptTime, lastTurn: progress.lastTurn)
    }

    // MARK: Antigravity

    // The Antigravity CLI keeps each conversation's steps in conversations/<id>.db and a summary of every conversation, with its title and folder,
    // in conversation_summaries.db. The state comes from the steps, which are written as they happen.
    // T3 Code runs Antigravity with its own folder, so its threads are not counted twice.
    private static func antigravity(after cutoff: Date, previous: [AgentThread]) -> [AgentThread]? {
        let folder = home.appending(path: ".gemini/antigravity-cli")
        let fm = FileManager.default
        let files = (try? fm.contentsOfDirectory(at: folder.appending(path: "conversations"), includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
        // Steps reach <id>.db-wal first, so the newer of the two files says when the conversation last changed.
        var recent: [String: (path: String, modified: Date)] = [:]
        for file in files {
            let name = file.lastPathComponent
            guard name.hasSuffix(".db") || name.hasSuffix(".db-wal"),
                  let modified = try? file.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate, modified > cutoff else { continue }
            let id = name.hasSuffix(".db") ? String(name.dropLast(3)) : String(name.dropLast(7))
            let path = folder.appending(path: "conversations/\(id).db").path
            if modified > recent[id]?.modified ?? .distantPast { recent[id] = (path, modified) }
        }
        guard !recent.isEmpty else { return [] }
        let ids = Array(recent.keys).sorted()
        let summariesPath = folder.appending(path: "conversation_summaries.db").path
        let summariesStamp = SQLiteReader.stamp(summariesPath).map { "\($0)|\(ids.joined(separator: ","))" }
        let summaries: [String: [String?]]
        if let summariesStamp, let cached = antigravitySummariesCache.get(summariesStamp) {
            summaries = cached
        } else {
            let sql = """
            SELECT conversation_id, title, CASE WHEN json_valid(workspace_uris) THEN json_extract(workspace_uris, '$[0]') END, nesting_depth, killed
            FROM conversation_summaries WHERE conversation_id IN (\(ids.map { _ in "?" }.joined(separator: ", ")))
            """
            guard let rows = SQLiteReader.rows(summariesPath, sql, ids) else { return nil }
            summaries = Dictionary(rows.compactMap { row in row[0].map { ($0, row) } }, uniquingKeysWith: { first, _ in first })
            if let summariesStamp { antigravitySummariesCache.set(summariesStamp, summaries) }
        }
        let known = Dictionary(previous.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        return recent.compactMap { id, file in
            let key = "antigravity:" + id
            let summary = summaries[id]
            // A subagent's conversation belongs to the conversation that started it.
            if let depth = summary?[3].flatMap({ Int($0) }), depth > 0 { return nil }
            let stale = Date().timeIntervalSince(file.modified) > staleAfter
            let step: Int?
            if let cached = stepCache.get(file.path, file.modified) {
                step = cached
            } else {
                // Tool calls run side by side as separate steps, so a later step can finish while an earlier one still runs or waits.
                // The conversation waits if any step waits on the user, works if any step is under way, and otherwise has the last step's outcome.
                let sql = """
                SELECT COALESCE((SELECT 9 FROM steps WHERE status = 9 LIMIT 1),
                  (SELECT status FROM steps WHERE status IN (1, 2, 8, 11) LIMIT 1),
                  (SELECT status FROM steps ORDER BY idx DESC LIMIT 1))
                """
                // A read that fails, such as while the database is busy, keeps the thread as it was and is tried again on the next scan.
                guard let rows = SQLiteReader.rows(file.path, sql) else {
                    guard let thread = known[key] else { return nil }
                    return thread.state.isActive && stale ? thread.with(state: .stopped, since: file.modified) : thread
                }
                step = rows.first?[0].flatMap { Int($0) }
                stepCache.set(file.path, file.modified, step)
            }
            guard let step else { return nil }
            // Step statuses: 1 pending, 2 running, 3 done, 6 cancelled, 7 error, 8 generating, 9 waiting on the user, 10 interrupted, 11 queued.
            var state: ThreadState = switch step {
            case 1, 2, 8, 11: .working
            case 9: .waiting
            case 3: .done
            default: .stopped
            }
            if summary?[4] == "1" { state = .stopped }
            if state.isActive, stale { state = .stopped }
            let wasActive = known[key]?.state.isActive == true
            let since = state.isActive ? (wasActive ? known[key]!.since : Date()) : file.modified
            let title = summary?[1].flatMap { $0.isEmpty ? nil : firstLine($0) } ?? "Antigravity conversation"
            let workspace = summary?[2].flatMap { URL(string: $0)?.path }
            return AgentThread(id: key, title: title, source: .antigravity, state: state, since: since, project: ProjectRoot.of(workspace))
        }
    }

    // MARK: Muse Code

    // Muse Code writes each session to sessions/<year>/<month>/<day>/<id>/session.jsonl, and a resumed session keeps writing to the folder it began in.
    private static func muse(after cutoff: Date) -> [AgentThread] {
        let fm = FileManager.default
        func folders(_ url: URL) -> [URL] {
            ((try? fm.contentsOfDirectory(at: url, includingPropertiesForKeys: nil)) ?? []).filter { !$0.lastPathComponent.hasPrefix(".") }
        }
        var threads: [AgentThread] = []
        for year in folders(home.appending(path: ".local/share/muse/sessions")) {
            for month in folders(year) {
                for day in folders(month) {
                    for session in folders(day) {
                        let file = session.appending(path: "session.jsonl")
                        guard let modified = modificationDate(file.path), modified > cutoff else { continue }
                        let cached = cache.get(file.path, modified)
                        let parsed = cached ?? museSession(file, modified: modified)
                        if cached == nil { cache.set(file.path, modified, parsed) }
                        guard var thread = parsed else { continue }
                        if thread.state.isActive, Date().timeIntervalSince(modified) > staleAfter { thread = thread.with(state: .stopped, since: modified) }
                        threads.append(thread)
                    }
                }
            }
        }
        return threads
    }

    // A session file only grows, so it is read once and then only from where the last scan stopped. Long sessions run to many megabytes,
    // and a turn's start and end can be far apart in them.
    private static func museSession(_ file: URL, modified: Date) -> AgentThread? {
        let id = file.deletingLastPathComponent().lastPathComponent
        var progress = museProgress.latest(file.path) ?? MuseProgress()
        guard let handle = FileHandle(forReadingAtPath: file.path) else { return nil }
        defer { try? handle.close() }
        let size = (try? handle.seekToEnd()) ?? 0
        if size < progress.offset { progress = MuseProgress() }
        if size > progress.offset, !progress.isT3 {
            try? handle.seek(toOffset: progress.offset)
            let data = (try? handle.readToEnd()) ?? Data()
            // Only whole lines are read. A line still being written is read on the next scan.
            // Lines are found in the bytes, since splitting megabytes of text by character is slow.
            if let end = data.lastIndex(of: UInt8(ascii: "\n")) {
                var lineStart = data.startIndex
                while lineStart < end, !progress.isT3 {
                    let lineEnd = data[lineStart...end].firstIndex(of: UInt8(ascii: "\n")) ?? end
                    progress.read(data[lineStart..<lineEnd], session: id)
                    lineStart = lineEnd + 1
                }
                progress.offset += UInt64(end - data.startIndex + 1)
            }
        }
        museProgress.set(file.path, modified, progress)
        // T3 Code shows the sessions it starts itself.
        guard !progress.isT3, var state = progress.state else { return nil }
        if state == .working, !progress.waits.isEmpty { state = .waiting }
        let title = progress.prompt.map(firstLine) ?? progress.name ?? "Muse Code session"
        return AgentThread(id: "muse:" + id, title: title, source: .muse, state: state, since: progress.since ?? modified, project: ProjectRoot.of(progress.cwd))
    }

    // MARK: Mistral Vibe

    // Mistral Vibe keeps each session in logs/session/unified/<id>: meta.json with its folder and title, and a journal whose
    // set_envelope records carry the whole public state of the session. When the journal is compacted, the state moves to the
    // snapshot of the generation CURRENT names. While a session is open, active/<id>.lock.json names the process holding it.
    private static func vibe(after cutoff: Date) -> [AgentThread]? {
        let vibeHome = ProcessInfo.processInfo.environment["VIBE_HOME"].flatMap { $0.isEmpty ? nil : URL(fileURLWithPath: $0) } ?? home.appending(path: ".vibe")
        let root = vibeHome.appending(path: "logs/session")
        let fm = FileManager.default
        var candidates: [(folder: URL, modified: Date)] = []
        for folder in (try? fm.contentsOfDirectory(at: root.appending(path: "unified"), includingPropertiesForKeys: nil)) ?? [] {
            let journal = journalSegments(folder).last
            let files = ["meta.json", "CURRENT"].map { folder.appending(path: $0).path } + (journal.map { [$0.path] } ?? [])
            if let modified = files.compactMap(modificationDate).max(), modified > cutoff { candidates.append((folder, modified)) }
        }
        guard !candidates.isEmpty else { return [] }
        // T3 Code shows the Mistral Vibe sessions it runs itself, and keeps each one's Vibe session id as the native id of its provider thread.
        // If its database cannot be read just now, the threads stay as they were rather than showing T3 Code's sessions twice.
        let t3Path = home.appending(path: ".t3/userdata/statev2.sqlite").path
        let t3Stamp = SQLiteReader.stamp(t3Path)
        let t3: String
        if let t3Stamp, let cached = t3VibeIdsCache.get(t3Stamp) {
            t3 = cached
        } else {
            guard let t3Rows = SQLiteReader.rows(t3Path, """
                SELECT provider_thread_id || ' ' || COALESCE(provider_session_id, '') || ' '
                  || COALESCE(CASE WHEN json_valid(payload_json) THEN json_extract(payload_json, '$.nativeThreadRef.nativeId') END, '')
                FROM orchestration_v2_projection_provider_threads
                WHERE driver = 'acpRegistry' OR provider = 'acpRegistry'
                """) else { return nil }
            t3 = t3Rows.compactMap { $0[0] }.joined(separator: "\n")
            if let t3Stamp { t3VibeIdsCache.set(t3Stamp, t3) }
        }
        return candidates.compactMap { folder, modified in
            let id = folder.lastPathComponent
            if t3.contains(id) { return nil }
            let cached = cache.get(folder.path, modified)
            let parsed = cached ?? vibeSession(folder, modified: modified)
            if cached == nil { cache.set(folder.path, modified, parsed) }
            guard let thread = parsed, thread.state.isActive else { return parsed }
            // A session whose process has quit, or that has been quiet too long, is no longer running.
            let lock = jsonFile(root.appending(path: "active/\(id).lock.json"))
            let pid = (lock?["process_id"] as? NSNumber)?.int32Value ?? 0
            let alive = pid > 0 && (kill(pid, 0) == 0 || errno == EPERM)
            return alive && Date().timeIntervalSince(modified) < staleAfter ? thread : thread.with(state: .stopped, since: modified)
        }
    }

    private static func vibeSession(_ folder: URL, modified: Date) -> AgentThread? {
        let meta = jsonFile(folder.appending(path: "meta.json")) ?? [:]
        // A subagent's session belongs to the session that started it.
        if meta["parent_session_id"] is String || meta["archived_at"] is String { return nil }
        var envelope: [String: Any]?
        // The newest segment can be new and still empty, so older ones are read until one has the state.
        for segment in journalSegments(folder).reversed() where envelope == nil {
            for line in tailLineData(segment.path) where line.range(of: setEnvelopeMarker) != nil {
                guard let object = json(line), object["type"] as? String == "projection_delta",
                      let delta = (object["payload"] as? [String: Any])?["delta"] as? [[String: Any]] else { continue }
                for op in delta where op["op"] as? String == "set_envelope" { envelope = op["state"] as? [String: Any] ?? envelope }
            }
        }
        if envelope == nil, let generation = jsonFile(folder.appending(path: "CURRENT"))?["generation"] as? String {
            envelope = jsonFile(folder.appending(path: "generations/\(generation)/projection-state.json"))?["snapshot"] as? [String: Any]
        }
        guard let envelope, let session = envelope["session"] as? [String: Any] else { return nil }
        let turn = envelope["latestTurn"] as? [String: Any]
        func date(_ value: Any?) -> Date? { (value as? NSNumber).map { Date(timeIntervalSince1970: $0.doubleValue / 1000) } }
        let state: ThreadState
        switch (session["status"] as? [String: Any])?["type"] as? String {
        case "running": state = .working
        case "blocked": state = .waiting
        case "idle": state = turn?["status"] as? String == "completed" ? .done : .stopped
        case "archived": return nil
        default: state = .stopped
        }
        // A session opened without a turn yet is not shown.
        guard let turn else { return nil }
        let since = state.isActive ? date(turn["startedAt"]) : date(turn["completedAt"]) ?? date(session["updatedAt"])
        let title = [meta["title"], session["title"], session["preview"]].compactMap { $0 as? String }.first { !$0.isEmpty }.map(firstLine) ?? "Mistral Vibe session"
        let cwd = (meta["environment"] as? [String: Any])?["working_directory"] as? String
        return AgentThread(id: "vibe:" + folder.lastPathComponent, title: title, source: .vibe, state: state, since: since ?? modified, project: ProjectRoot.of(cwd))
    }

    private static func journalSegments(_ folder: URL) -> [URL] {
        let journal = folder.appending(path: "journal")
        return ((try? FileManager.default.contentsOfDirectory(atPath: journal.path)) ?? [])
            .filter { $0.hasSuffix(".jsonl") }
            .sorted { $0.localizedStandardCompare($1) == .orderedAscending }
            .map { journal.appending(path: $0) }
    }

    // MARK: Helpers

    private static func jsonFile(_ url: URL) -> [String: Any]? {
        guard let data = FileManager.default.contents(atPath: url.path) else { return nil }
        return try? JSONSerialization.jsonObject(with: data) as? [String: Any]
    }

    private static func tailLineData(_ path: String, bytes: UInt64 = 1 << 20) -> [Data] {
        guard let handle = FileHandle(forReadingAtPath: path) else { return [] }
        defer { try? handle.close() }
        let size = (try? handle.seekToEnd()) ?? 0
        let start = size > bytes ? size - bytes : 0
        try? handle.seek(toOffset: start)
        let data = (try? handle.readToEnd()) ?? Data()
        guard !data.isEmpty else { return [] }
        let newline = UInt8(ascii: "\n")
        var lines: [Data] = []
        var cursor = data.startIndex
        if start > 0 {
            guard let firstNewline = data.firstIndex(of: newline) else { return [] }
            cursor = data.index(after: firstNewline)
        }
        while cursor < data.endIndex {
            let end = data[cursor...].firstIndex(of: newline) ?? data.endIndex
            if end > cursor { lines.append(data[cursor..<end]) }
            cursor = end < data.endIndex ? data.index(after: end) : data.endIndex
        }
        return lines
    }

    private static func json(_ line: Data) -> [String: Any]? {
        try? JSONSerialization.jsonObject(with: line) as? [String: Any]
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

// Where reading a transcript stopped. Transcripts only grow, so each look reads only the lines added since the last one, however long the file is.
struct TranscriptPosition: Sendable {
    // The first look starts this far from the end, since a transcript can run to many megabytes.
    static let firstRead: UInt64 = 1 << 20
    private var offset: UInt64 = 0
    private var file: UInt64?
    // The file was replaced or cut short, so what was read from it no longer counts.
    private(set) var restarted = false

    // The whole lines that were added. A line still being written is read on the next look.
    mutating func newLines(_ path: String) -> [Data] {
        restarted = false
        guard let handle = FileHandle(forReadingAtPath: path) else { return [] }
        defer { try? handle.close() }
        var info = stat()
        guard fstat(handle.fileDescriptor, &info) == 0 else { return [] }
        let size = UInt64(info.st_size)
        var skipsPartialLine = false
        if file != info.st_ino || size < offset {
            restarted = file != nil
            file = info.st_ino
            offset = size > Self.firstRead ? size - Self.firstRead : 0
            skipsPartialLine = offset > 0
        }
        guard size > offset, (try? handle.seek(toOffset: offset)) != nil, let data = try? handle.readToEnd() else { return [] }
        let newline = UInt8(ascii: "\n")
        guard let end = data.lastIndex(of: newline) else { return [] }
        offset += UInt64(end - data.startIndex + 1)
        var lines = data[..<end].split(separator: newline)
        if skipsPartialLine, !lines.isEmpty { lines.removeFirst() }
        return lines
    }
}

// What has been read so far from a Codex rollout.
struct CodexProgress: Sendable {
    var position = TranscriptPosition()
    // nil until a turn was seen.
    var state: ThreadState?
    var since: Date?

    mutating func read(_ object: [String: Any]) {
        guard object["type"] as? String == "event_msg", let type = (object["payload"] as? [String: Any])?["type"] as? String,
              let time = (object["timestamp"] as? String).flatMap(ThreadScanner.parseDate) else { return }
        switch type {
        case "task_started": state = .working; since = time
        case "task_complete": state = .done; since = time
        case "turn_aborted": state = .stopped; since = time
        default:
            if type.hasSuffix("approval_request") || type == "request_user_input" {
                if state == .working { state = .waiting }
            } else if state == .waiting {
                state = .working
            }
        }
    }
}

// What has been read so far from a Claude Code transcript.
struct ClaudeProgress: Sendable {
    var position = TranscriptPosition()
    var isT3 = false
    var title: String?
    var lastPrompt: String?
    var promptTime: Date?
    var lastTurn: Date?
    var endedTurn = false
    var interrupted = false
    var sawTurn = false
    var cwd: String?
    // The tools that have not returned yet, by the id of their call.
    var tools: [String: String] = [:]

    private static let localPrefixes = ["<command-name>", "<local-command-", "<bash-input>", "<bash-stdout>", "<bash-stderr>"]

    mutating func read(_ object: [String: Any]) {
        guard let type = object["type"] as? String else { return }
        if object["entrypoint"] as? String == "t3-code" { isT3 = true; return }
        cwd = object["cwd"] as? String ?? cwd
        let time = (object["timestamp"] as? String).flatMap(ThreadScanner.parseDate)
        switch type {
        case "custom-title": title = object["customTitle"] as? String ?? title
        case "ai-title", "summary": title = title ?? (object["aiTitle"] ?? object["summary"]) as? String
        case "last-prompt": lastPrompt = object["lastPrompt"] as? String
        case "user":
            // A notice saved to the transcript only, such as a background command reported stopped when the app reopens a session, never reaches Claude and starts no turn.
            if object["queueTranscriptOnly"] as? Bool == true { return }
            let content = (object["message"] as? [String: Any])?["content"]
            let blocks = content as? [[String: Any]] ?? []
            for block in blocks where block["type"] as? String == "tool_result" {
                if let id = block["tool_use_id"] as? String { tools[id] = nil }
            }
            let text = content as? String ?? blocks.first { $0["type"] as? String == "text" }?["text"] as? String
            if let text {
                if text.hasPrefix("[Request interrupted by user") {
                    interrupted = true
                    tools = [:]
                    lastTurn = time ?? lastTurn
                    return
                }
                // Claude Code's own notes and commands it runs itself, such as /login, are written as user messages but start no turn.
                // The summary that /compact writes starts none either, and when a turn is running it goes on.
                let isNote = object["isMeta"] as? Bool == true && (text.hasPrefix("<system-reminder>") || text.hasPrefix("[Image: "))
                if isNote || object["isCompactSummary"] as? Bool == true || Self.localPrefixes.contains(where: text.hasPrefix) { return }
                // A finished background command or subagent wakes Claude with a message of its own, which goes on with the work the last prompt began.
                let isWake = (object["origin"] as? [String: Any])?["kind"] as? String == "task-notification"
                if !isWake || promptTime == nil { promptTime = time }
                endedTurn = false
                interrupted = false
                sawTurn = true
                tools = [:]
            }
            lastTurn = time ?? lastTurn
        case "assistant":
            let message = object["message"] as? [String: Any]
            for block in message?["content"] as? [[String: Any]] ?? [] where block["type"] as? String == "tool_use" {
                if let id = block["id"] as? String { tools[id] = block["name"] as? String ?? "" }
            }
            endedTurn = message?["stop_reason"] as? String == "end_turn"
            // A turn that fails, such as at a usage limit, ends with the error and no end_turn.
            interrupted = object["isApiErrorMessage"] as? Bool == true
            lastTurn = time ?? lastTurn
            sawTurn = true
        default: break
        }
    }
}

// What has been read so far from a Muse Code session file.
struct MuseProgress: Sendable {
    var offset: UInt64 = 0
    var isT3 = false
    var cwd: String?
    var prompt: String?
    var name: String?
    var state: ThreadState?
    var since: Date?
    // Approvals and questions the session is waiting on the user for.
    var waits: Set<String> = []

    // Most lines are model and task bookkeeping, so only lines that can change what is shown are decoded.
    private static let markers = ["runtime.session.metadata", "session.name.changed", "approval_wait.effect.terminal", "\"session.end\"",
                                  "\"kind\":\"started\"", "\"kind\":\"terminal\"", "\"kind\":\"user_input_prompt_",
                                  "\"kind\":\"requested\"", "\"kind\":\"decision_applied\""].map { Data($0.utf8) }
    private static let t3Marker = Data("\"actor\":\"t3_code\"".utf8)

    mutating func read(_ line: Data, session id: String) {
        // The record type and event kind come first on each line, and some lines carry megabytes of model input after them.
        let start = line.prefix(2048)
        // T3 Code sets the approval mode of the sessions it starts as they open.
        if start.range(of: Self.t3Marker) != nil { isT3 = true; return }
        guard Self.markers.contains(where: { start.range(of: $0) != nil }) else { return }
        guard let object = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
              let type = object["payload_type"] as? String, let payload = object["payload"] as? [String: Any] else { return }
        let record = payload["record"] as? [String: Any]
        let event = payload["event"] as? [String: Any]
        let time = (object["recorded_at"] as? NSNumber).map { Date(timeIntervalSince1970: $0.doubleValue / 1_000_000) }
        let ownStream = (object["stream"] as? [String: Any])?["id"] as? String == id
        switch type {
        case "runtime.session.metadata": cwd = record?["workspace_root"] as? String ?? cwd
        case "session.name.changed": name = payload["new_name"] as? String ?? name
        case "runtime.session":
            switch (payload["kind"] as? String, event?["kind"] as? String) {
            case ("run", "started") where ownStream:
                state = .working
                since = time
                waits = []
                if prompt == nil, let text = event?["prompt"] as? String, !text.isEmpty { prompt = text }
            case ("run", "terminal") where ownStream:
                state = event?["terminal"] as? String == "completed" ? .done : .stopped
                since = time
                waits = []
            case ("run", "user_input_prompt_requested"):
                if let id = event?["prompt_id"] as? String { waits.insert(id) }
            case ("run", "user_input_prompt_settled"):
                if let id = event?["prompt_id"] as? String { waits.remove(id) }
            case ("approval", "requested"):
                if let id = event?["pending_action_id"] as? String { waits.insert(id) }
            case ("approval", "decision_applied"):
                if let id = event?["pending_action_id"] as? String { waits.remove(id) }
            default: break
            }
        case "approval_wait.effect.terminal":
            if let id = record?["pending_action_id"] as? String { waits.remove(id) }
        case "session.end":
            if state?.isActive == true { state = .stopped; since = time }
        default: break
        }
    }
}

// Finds the Claude Code transcripts that changed lately. Claude Code keeps thousands of them, and looking at each one on every scan used more energy than the rest of SImulant.
// Claude Code lists its open sessions, so the transcripts looked at every time are those of open sessions and the ones that changed lately. The folders are looked at only when
// an open session has no known transcript yet, and a folder's names are read again only when its date changed, which adding a transcript does.
// Once a minute everything is looked at, for a session that Claude Code does not list as open.
final class TranscriptIndex: @unchecked Sendable {
    private struct Folder {
        var changed: Date
        var names: Set<String>
        var recent: Set<String> = []
    }

    private let fullCheck: TimeInterval
    private let lock = NSLock()
    private var roots: [String: (checked: Date, folders: [String: Folder])] = [:]

    init(fullCheck: TimeInterval = 60) {
        self.fullCheck = fullCheck
    }

    func recent(in root: String, open: Set<String>?, after cutoff: Date) -> [(path: String, modified: Date)] {
        lock.withLock {
            let now = Date()
            let known = roots[root]
            let age = known.map { now.timeIntervalSince($0.checked) } ?? .infinity
            let checksAll = open == nil || age < 0 || age >= fullCheck
            let openNames = Set((open ?? []).map { $0 + ".jsonl" })
            var found: [(path: String, modified: Date)] = []
            // Adds the files that changed since the cutoff, and remembers them for the next look.
            func look(at files: Set<String>, in path: String, _ folder: inout Folder) {
                folder.recent = []
                for file in files {
                    guard let modified = Self.modified(path + "/" + file), modified > cutoff else { continue }
                    folder.recent.insert(file)
                    found.append((path + "/" + file, modified))
                }
            }
            if !checksAll, let known {
                var missing = openNames
                var watched: [(name: String, files: Set<String>)] = []
                for (name, folder) in known.folders {
                    let isOpen = openNames.intersection(folder.names)
                    missing.subtract(isOpen)
                    let files = folder.recent.union(isOpen)
                    if !files.isEmpty { watched.append((name, files)) }
                }
                if missing.isEmpty {
                    for (name, files) in watched { look(at: files, in: root + "/" + name, &roots[root]!.folders[name]!) }
                    return found
                }
            }
            var folders: [String: Folder] = [:]
            for name in Self.names(in: root) ?? [] {
                let path = root + "/" + name
                // Read before the names, so a transcript added meanwhile makes the next scan read them again.
                guard let changed = Self.modified(path) else { continue }
                var folder: Folder
                let isSame: Bool
                if let old = known?.folders[name], old.changed == changed {
                    (folder, isSame) = (old, true)
                } else {
                    guard let names = Self.names(in: path) else { continue }
                    (folder, isSame) = (Folder(changed: changed, names: Set(names.filter { $0.hasSuffix(".jsonl") })), false)
                }
                look(at: checksAll || !isSame ? folder.names : folder.recent.union(openNames.intersection(folder.names)), in: path, &folder)
                folders[name] = folder
            }
            roots[root] = (checksAll ? now : known?.checked ?? now, folders)
            return found
        }
    }

    private static func names(in folder: String) -> [String]? {
        guard let directory = opendir(folder) else { return nil }
        defer { closedir(directory) }
        var names: [String] = []
        while let entry = readdir(directory) {
            let length = Int(entry.pointee.d_namlen)
            let name = withUnsafePointer(to: &entry.pointee.d_name) {
                $0.withMemoryRebound(to: UInt8.self, capacity: length) { String(decoding: UnsafeBufferPointer(start: $0, count: length), as: UTF8.self) }
            }
            if name != ".", name != ".." { names.append(name) }
        }
        return names
    }

    private static func modified(_ path: String) -> Date? {
        var info = stat()
        guard stat(path, &info) == 0 else { return nil }
        return Date(timeIntervalSince1970: Double(info.st_mtimespec.tv_sec) + Double(info.st_mtimespec.tv_nsec) / 1e9)
    }
}

final class ParseCache<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var entries: [String: (modified: Date, value: Value)] = [:]

    func get(_ path: String, _ modified: Date) -> Value? {
        lock.withLock { entries[path].flatMap { $0.modified == modified ? .some($0.value) : nil } }
    }

    func set(_ path: String, _ modified: Date, _ value: Value) {
        lock.withLock { entries[path] = (modified, value) }
    }

    // The value for a path whatever its date, for a file read a part at a time.
    func latest(_ path: String) -> Value? {
        lock.withLock { entries[path]?.value }
    }

    func prune(before date: Date) {
        lock.withLock { entries = entries.filter { $0.value.modified >= date } }
    }
}

final class StampCache<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var entry: (stamp: String, value: Value)?

    func get(_ stamp: String) -> Value? {
        lock.withLock { entry.flatMap { $0.stamp == stamp ? $0.value : nil } }
    }

    func set(_ stamp: String, _ value: Value) {
        lock.withLock { entry = (stamp, value) }
    }
}

enum SQLiteReader {
    // A database's contents change only when the database file, its WAL, or its rollback journal changes.
    static func stamp(_ path: String) -> String? {
        let fm = FileManager.default
        guard let main = fileStamp(path, fm: fm) else { return nil }
        let wal = fileStamp(path + "-wal", fm: fm) ?? "0:0"
        let journal = fileStamp(path + "-journal", fm: fm) ?? "0:0"
        return "\(main)|\(wal)|\(journal)"
    }

    private static func fileStamp(_ path: String, fm: FileManager) -> String? {
        guard let attrs = try? fm.attributesOfItem(atPath: path) else { return nil }
        let mtime = (attrs[.modificationDate] as? Date)?.timeIntervalSinceReferenceDate ?? 0
        let size = (attrs[.size] as? NSNumber)?.uint64Value ?? 0
        return "\(mtime):\(size)"
    }

    static func rows(_ path: String, _ sql: String, _ arguments: [String] = []) -> [[String?]]? {
        rows(path, [sql], arguments)[0]
    }

    // Runs several queries, each with the same arguments, on one connection. A query that fails gives nil and leaves the others alone.
    static func rows(_ path: String, _ queries: [String], _ arguments: [String]) -> [[[String?]]?] {
        guard FileManager.default.fileExists(atPath: path) else { return queries.map { _ in [] } }
        let (results, code) = run(path, queries, arguments, mode: "mode=ro")
        if results[0] != nil { return results }
        // A database in WAL mode cannot be opened read-only without its -shm file, which is gone when nothing has the database open.
        // Only then, with no journal or unsaved WAL changes that an unchanging read would miss, is it read as an unchanging file.
        let fm = FileManager.default
        let walSize = (try? fm.attributesOfItem(atPath: path + "-wal"))?[.size] as? Int ?? 0
        guard code & 0xff == SQLITE_CANTOPEN, !fm.fileExists(atPath: path + "-shm"), !fm.fileExists(atPath: path + "-journal"), walSize == 0 else { return results }
        return run(path, queries, arguments, mode: "immutable=1").results
    }

    // The code is the first query's.
    private static func run(_ path: String, _ queries: [String], _ arguments: [String], mode: String) -> (results: [[[String?]]?], code: Int32) {
        let none = [[[String?]]?](repeating: nil, count: queries.count)
        guard let encoded = path.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) else { return (none, SQLITE_ERROR) }
        var db: OpaquePointer?
        defer { sqlite3_close(db) }
        let opened = sqlite3_open_v2("file:\(encoded)?\(mode)", &db, SQLITE_OPEN_READONLY | SQLITE_OPEN_URI, nil)
        guard opened == SQLITE_OK else { return (none, opened) }
        sqlite3_busy_timeout(db, 500)
        let answers = queries.map { query(db, $0, arguments) }
        return (answers.map(\.rows), answers[0].code)
    }

    private static func query(_ db: OpaquePointer?, _ sql: String, _ arguments: [String]) -> (rows: [[String?]]?, code: Int32) {
        var statement: OpaquePointer?
        defer { sqlite3_finalize(statement) }
        let prepared = sqlite3_prepare_v2(db, sql, -1, &statement, nil)
        guard prepared == SQLITE_OK else { return (nil, prepared) }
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
        return result == SQLITE_DONE ? (rows, result) : (nil, result)
    }
}
