import AppKit
import Combine
import UserNotifications

final class SessionMonitor: ObservableObject {
    @Published var state: SessionState = .empty
    @Published var transcript: TranscriptSnapshot = .empty
    /// Convenience for the older callsites; mirrors `transcript.latestText`.
    var latestAssistantText: String? { transcript.latestText }

    let sessionId: UUID
    private let statusFilePath: String
    private let isMock: Bool
    private let workingDirectory: String?
    private var overriddenName: String?

    private var dispatchSource: DispatchSourceFileSystemObject?
    private var retryTimer: DispatchSourceTimer?
    private var pollTimer: DispatchSourceTimer?
    private let watchQueue = DispatchQueue(label: "org.claire.claude-terminal.session-monitor", qos: .utility)

    private lazy var transcriptTailer: TranscriptTailer = {
        TranscriptTailer { [weak self] snap in
            self?.transcript = snap
        }
    }()
    private var watchedTranscriptPath: String?

    init(sessionId: UUID, initialName: String? = nil, workingDirectory: String? = nil) {
        self.sessionId = sessionId
        self.isMock = false
        self.workingDirectory = workingDirectory
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        self.statusFilePath = "\(home)/.claude-terminal/sessions/\(sessionId.uuidString)/status.json"
        var initial = SessionState.empty
        if let workingDirectory {
            initial.workingDirectory = workingDirectory
            if let saved = UserDefaults.standard.string(forKey: "sessionName-\(workingDirectory)") {
                initial.sessionName = saved
                self.overriddenName = saved
            } else if let initialName {
                initial.sessionName = initialName
            }
            let persisted = Self.loadPersistedDocuments(for: workingDirectory)
            if !persisted.isEmpty {
                initial.documents = persisted
            }
        } else if let initialName {
            initial.sessionName = initialName
        }
        if initial != .empty {
            _state = Published(initialValue: initial)
        }
    }

    private init(mockState: SessionState) {
        self.sessionId = UUID()
        self.isMock = true
        self.statusFilePath = ""
        self.workingDirectory = nil
        self.state = mockState
    }

    static func mock() -> SessionMonitor {
        let state = SessionState(
            sessionName: "sidebar-feature",
            modelName: "Claude Opus 4.6",
            status: .thinking,
            cost: CostInfo(
                totalCostUsd: 0.0847,
                totalDurationMs: 185_000,
                totalApiDurationMs: 23_400
            ),
            currentToolName: "Read",
            toolDetail: "Sources/SidebarView.swift",
            subagents: [
                SubagentInfo(id: "1", name: "Explore", status: .streaming, description: "Searching codebase"),
                SubagentInfo(id: "2", name: "Plan", status: .idle, description: "Waiting"),
            ],
            tasks: [
                SessionTask(id: "1", subject: "Create data model", status: "completed"),
                SessionTask(id: "2", subject: "Implement file watcher", status: "in_progress"),
                SessionTask(id: "3", subject: "Build sidebar UI", status: "pending"),
            ],
            conversationTurns: 7
        )
        return SessionMonitor(mockState: state)
    }

    func removeSubagent(_ agentId: String) {
        state.subagents.removeAll { $0.id == agentId }
        guard !isMock else { return }
        let dir = (statusFilePath as NSString).deletingLastPathComponent
        let hiddenFile = dir + "/hidden-agents"
        watchQueue.async {
            let existing = (try? String(contentsOfFile: hiddenFile, encoding: .utf8)) ?? ""
            var ids = Set(existing.split(separator: "\n").map(String.init))
            ids.insert(agentId)
            try? ids.joined(separator: "\n").write(toFile: hiddenFile, atomically: true, encoding: .utf8)
        }
    }

    func renameSession(_ name: String?) {
        overriddenName = name
        state.sessionName = name
        if let dir = workingDirectory {
            if let name {
                UserDefaults.standard.set(name, forKey: "sessionName-\(dir)")
            } else {
                UserDefaults.standard.removeObject(forKey: "sessionName-\(dir)")
            }
        }
        guard !isMock else { return }
        writeState()
    }

    func startMonitoring() {
        guard !isMock else { return }
        ensureDirectoryExists()
        if state.sessionName != nil {
            writeState()
        }
        attemptWatch()
        startPollTimer()
    }

    func stopMonitoring() {
        guard !isMock else { return }
        retryTimer?.cancel()
        retryTimer = nil
        pollTimer?.cancel()
        pollTimer = nil
        dispatchSource?.cancel()
        dispatchSource = nil
        transcriptTailer.stop()
        watchedTranscriptPath = nil
    }

    private func startPollTimer() {
        let timer = DispatchSource.makeTimerSource(queue: watchQueue)
        timer.schedule(deadline: .now() + 2.0, repeating: 2.0)
        timer.setEventHandler { [weak self] in
            self?.readAndDecode()
        }
        timer.resume()
        pollTimer = timer
    }

    deinit {
        stopMonitoring()
    }

    // MARK: - Private

    private func writeState() {
        // Capture state on the caller's thread (main) to avoid racing with
        // readAndDecode's self.state = decoded on main. The async encode below
        // must see the caller's intended value, not a post-readAndDecode one.
        let snapshot = state
        let filePath = statusFilePath
        watchQueue.async {
            guard let data = try? JSONEncoder().encode(snapshot) else { return }
            let dir = (filePath as NSString).deletingLastPathComponent
            let tmp = dir + "/.status.json.tmp"
            let lockPath = dir + "/.status.lock"
            // Exclusive lock on the status file so we can't interleave with the
            // Python hook and statusline scripts (both flock the same path).
            let lockFd = open(lockPath, O_CREAT | O_WRONLY, 0o644)
            if lockFd >= 0 {
                flock(lockFd, LOCK_EX)
            }
            try? data.write(to: URL(fileURLWithPath: tmp))
            // POSIX rename atomically replaces an existing destination;
            // FileManager.moveItem does not and try? silently swallows the error.
            _ = rename(tmp, filePath)
            if lockFd >= 0 {
                flock(lockFd, LOCK_UN)
                close(lockFd)
            }
        }
    }

    private func ensureDirectoryExists() {
        let dir = (statusFilePath as NSString).deletingLastPathComponent
        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
    }

    private func attemptWatch() {
        let fd = open(statusFilePath, O_EVTONLY)
        if fd < 0 {
            scheduleRetry()
            return
        }
        readAndDecode()
        startDispatchSource(fd: fd)
    }

    private func startDispatchSource(fd: Int32) {
        let source = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: fd,
            eventMask: [.write, .rename, .delete],
            queue: watchQueue
        )

        source.setEventHandler { [weak self] in
            guard let self else { return }
            let event = source.data
            if event.contains(.rename) || event.contains(.delete) {
                self.handleFileRemoved()
            } else if event.contains(.write) {
                self.readAndDecode()
            }
        }

        // The source owns `fd` and closes it here, after the source is done
        // with it. It must not read a shared fd property: handleFileRemoved
        // runs on every rename(2) of status.json (each statusLine poll), and a
        // shared property is already reset or reassigned by the time this runs,
        // which leaked one fd per poll until the app hit EMFILE.
        source.setCancelHandler { close(fd) }

        source.resume()
        dispatchSource = source
    }

    private func handleFileRemoved() {
        dispatchSource?.cancel()
        dispatchSource = nil
        watchQueue.asyncAfter(deadline: .now() + 0.1) { [weak self] in
            self?.attemptWatch()
        }
    }

    private func scheduleRetry() {
        retryTimer?.cancel()
        let timer = DispatchSource.makeTimerSource(queue: watchQueue)
        timer.schedule(deadline: .now() + 1.0, repeating: 1.0)
        timer.setEventHandler { [weak self] in
            guard let self else { return }
            let fd = open(self.statusFilePath, O_EVTONLY)
            if fd >= 0 {
                self.retryTimer?.cancel()
                self.retryTimer = nil
                self.readAndDecode()
                self.startDispatchSource(fd: fd)
            }
        }
        timer.resume()
        retryTimer = timer
    }

    private func readAndDecode() {
        watchQueue.async { [weak self] in
            guard let self else { return }
            guard let data = FileManager.default.contents(atPath: self.statusFilePath) else { return }
            guard var decoded = try? JSONDecoder().decode(SessionState.self, from: data) else { return }
            DispatchQueue.main.async {
                let wasNeeding = self.state.needsInput ?? false

                if decoded.workingDirectory == nil {
                    decoded.workingDirectory = self.state.workingDirectory
                }
                if let name = self.overriddenName {
                    decoded.sessionName = name
                }

                // Union hook-reported docs with the persisted list so docs
                // Claude writes are sticky across relaunches. Always filter
                // for file existence here so SidebarView can trust the list
                // and skip stat syscalls on every redraw.
                if let dir = self.workingDirectory {
                    let persisted = Self.loadPersistedDocuments(for: dir)
                    let hookDocs = decoded.documents ?? []
                    let merged = Self.mergeDocuments(persisted, hookDocs)
                    if merged != (decoded.documents ?? []) {
                        decoded.documents = merged
                    }
                    let newEntries = hookDocs.filter { !persisted.contains($0) }
                    if !newEntries.isEmpty {
                        Self.persistDocuments(merged, for: dir)
                    }
                } else if let docs = decoded.documents {
                    decoded.documents = docs.filter { FileManager.default.fileExists(atPath: $0) }
                }

                if let dir = self.workingDirectory, let modelId = decoded.modelId,
                   modelId != self.state.modelId {
                    LastModel.save(modelId, forDir: dir)
                }
                self.state = decoded
                if decoded.needsInput == true && !wasNeeding {
                    self.scheduleNeedsInputNotification()
                } else if decoded.needsInput != true {
                    // The wait is over: drop the banner too, so answered
                    // prompts do not pile up in Notification Center.
                    self.withdrawNotification(removeDelivered: wasNeeding)
                }
                self.syncTranscriptTailer()
            }
        }
    }

    /// Start (or re-point) the transcript watcher whenever the (workingDir,
    /// claudeCodeSessionId) pair is known. Claude Code stores transcripts at
    /// `~/.claude/projects/<dir-with-slashes-to-dashes>/<cc-session>.jsonl`.
    private func syncTranscriptTailer() {
        guard !isMock else { return }
        guard let dir = state.workingDirectory ?? workingDirectory,
              let ccId = state.claudeCodeSessionId,
              !ccId.isEmpty else { return }
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let sanitized = dir.replacingOccurrences(of: "/", with: "-")
        let path = "\(home)/.claude/projects/\(sanitized)/\(ccId).jsonl"
        guard watchedTranscriptPath != path else { return }
        watchedTranscriptPath = path
        transcriptTailer.watch(path: path)
    }

    func addDocument(path: String) {
        let ext = (path as NSString).pathExtension.lowercased()
        let allowed: Set<String> = [
            "md", "markdown", "mdown",
            "png", "jpg", "jpeg", "gif", "bmp", "tiff", "tif",
            "webp", "heic", "heif", "svg", "ico", "avif",
        ]
        guard allowed.contains(ext) else { return }
        var docs = state.documents ?? []
        guard !docs.contains(path) else { return }
        docs.append(path)
        state.documents = docs
        if !isMock {
            writeState()
            if let dir = workingDirectory {
                Self.persistDocuments(docs, for: dir)
            }
        }
    }

    /// Removes the doc's entry from the sidebar and persist file. The
    /// file on disk is untouched.
    func removeDocument(path: String) {
        var docs = state.documents ?? []
        guard let idx = docs.firstIndex(of: path) else { return }
        docs.remove(at: idx)
        state.documents = docs
        if !isMock {
            writeState()
            if let dir = workingDirectory {
                Self.persistDocuments(docs, for: dir)
            }
        }
    }

    // MARK: - Document persistence

    private static var persistFilePath: String {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        return "\(home)/.claude-terminal/docs-by-dir.json"
    }

    private static let persistQueue = DispatchQueue(label: "org.claire.claude-terminal.docs-persist", qos: .utility)

    static func loadPersistedDocuments(for workingDirectory: String) -> [String] {
        guard let data = FileManager.default.contents(atPath: persistFilePath),
              let map = try? JSONSerialization.jsonObject(with: data) as? [String: [String]],
              let list = map[workingDirectory] else {
            return []
        }
        return list.filter { FileManager.default.fileExists(atPath: $0) }
    }

    static func persistDocuments(_ docs: [String], for workingDirectory: String) {
        persistQueue.async {
            var map: [String: [String]] = [:]
            if let data = FileManager.default.contents(atPath: persistFilePath),
               let parsed = try? JSONSerialization.jsonObject(with: data) as? [String: [String]] {
                map = parsed
            }
            map[workingDirectory] = docs
            let dir = (persistFilePath as NSString).deletingLastPathComponent
            try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
            guard let data = try? JSONSerialization.data(withJSONObject: map, options: [.sortedKeys]) else { return }
            try? data.write(to: URL(fileURLWithPath: persistFilePath), options: .atomic)
        }
    }

    static func mergeDocuments(_ persisted: [String], _ hookDocs: [String]) -> [String] {
        var seen: Set<String> = []
        var result: [String] = []
        for p in persisted + hookDocs where !seen.contains(p) {
            if FileManager.default.fileExists(atPath: p) {
                seen.insert(p)
                result.append(p)
            }
        }
        return result
    }

    /// How long `needsInput` must hold before it notifies (Settings >
    /// Notifications). Auto-mode asks, quick answers in another window and
    /// prompts that clear by themselves flip the flag for a few seconds; those
    /// are not real waits. In the hook log of 250 permission waits, 131 ended
    /// within 10 s and 68 more within 30 s, so 30 s is the default.
    static let notifyDelayKey = "needsInputNotifyDelaySeconds"
    static let notifyDelayChoices: [Int] = [10, 30, 60, 120]
    static let defaultNotifyDelaySeconds = 30
    static var needsInputSettleSeconds: TimeInterval {
        let saved = UserDefaults.standard.integer(forKey: notifyDelayKey)
        return TimeInterval(saved > 0 ? saved : defaultNotifyDelaySeconds)
    }
    private var pendingNeedsInputWork: DispatchWorkItem?

    private func scheduleNeedsInputNotification() {
        pendingNeedsInputWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.pendingNeedsInputWork = nil
            guard self.state.needsInput == true else { return }
            self.sendNeedsInputNotification()
        }
        pendingNeedsInputWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.needsInputSettleSeconds, execute: work)
    }

    private var notificationIdentifier: String { "claude-terminal-\(sessionId.uuidString)" }

    /// Cancels a notification that has not fired yet and, when asked, removes
    /// the one already delivered. Called when the wait ends and when the
    /// session closes: without it, a tab closed inside the settle window still
    /// notified, and delivered banners stayed after the prompt was answered.
    func withdrawNotification(removeDelivered: Bool = true) {
        pendingNeedsInputWork?.cancel()
        pendingNeedsInputWork = nil
        guard removeDelivered, !isMock else { return }
        UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: [notificationIdentifier])
    }

    private func sendNeedsInputNotification() {
        guard UserDefaults.standard.object(forKey: "notificationsEnabled") as? Bool ?? true else { return }
        guard !NSApp.isActive else { return }

        let content = UNMutableNotificationContent()
        content.title = state.sessionName ?? "Claude Code"
        content.body = "Needs your attention"
        content.sound = .default

        let request = UNNotificationRequest(
            identifier: notificationIdentifier,
            content: content,
            trigger: nil
        )
        UNUserNotificationCenter.current().add(request)
    }
}
