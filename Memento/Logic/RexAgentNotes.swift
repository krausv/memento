import Foundation
import SwiftData

// Integrace s terminálem Rex: témata sezení agentů (titulek panelu, ve kterém agent pracuje)
// se doplňují jako odrážky do poznámky běžícího záznamu. Agent hlásí stav přes
// Program Status Protocol (OSC 7501), Memento čte události z `rex events --all --json`.

/// Událost z Rexu, která je pro témata agentů podstatná.
enum RexEvent: Equatable {
    /// Kořenový záznam stavu programu v panelu (`working`, `idle`, `done`, `blocked`, `error`).
    case status(block: String, state: String, app: String?)
    /// Program v panelu zrušil své záznamy stavu (např. skončil).
    case statusRemoved(block: String)
    /// Změna titulku panelu.
    case title(block: String, title: String)
}

enum RexEventParser {
    private struct Envelope: Decodable {
        let type: String
        let payload: SessionPayload?
    }

    private struct SessionPayload: Decodable {
        let event: BlockEnvelope?
    }

    private struct BlockEnvelope: Decodable {
        let type: String
        let payload: BlockPayload?
    }

    private struct BlockPayload: Decodable {
        let block_id: String
        let name: String
        let payload: EventPayload?
    }

    private struct EventPayload: Decodable {
        let id: String?
        let ids: [String]?
        let record: Record?
        let title: String?
    }

    private struct Record: Decodable {
        let state: String?
        let app: String?
        let effective_app: String?
    }

    /// Jeden řádek z `rex events --json`; cokoli jiného než stav a titulek je `nil`.
    static func parse(_ line: String) -> RexEvent? {
        guard let data = line.data(using: .utf8),
              let envelope = try? JSONDecoder().decode(Envelope.self, from: data),
              envelope.type == "session_event",
              let blockEvent = envelope.payload?.event, blockEvent.type == "block_event",
              let block = blockEvent.payload else { return nil }
        let payload = block.payload
        switch block.name {
        case "program_status_changed":
            // Jen kořenový záznam – podřízené záznamy popisují dílčí práci programu.
            guard (payload?.id ?? "") == "", let state = payload?.record?.state else { return nil }
            let app = payload?.record?.effective_app ?? payload?.record?.app
            return .status(block: block.block_id, state: state, app: app?.isEmpty == true ? nil : app)
        case "program_status_removed":
            guard payload?.ids?.contains("") ?? true else { return nil }
            return .statusRemoved(block: block.block_id)
        case "title_changed":
            return .title(block: block.block_id, title: payload?.title ?? "")
        default:
            return nil
        }
    }
}

/// Sleduje stav a titulek panelů a určuje, kdy se má zapsat téma.
/// Téma se vrací, když agent v panelu začne pracovat, a když se mu během práce změní titulek.
/// Panel bez hlášeného stavu (běžný shell) nic nezapisuje.
struct AgentTopicTracker {
    private struct BlockState {
        var title: String?
        var state: String?
        var app: String?
        /// Poslední vrácené téma, aby se při opakovaném titulku (spinner) nevracelo znovu.
        var lastTopic: String?
    }

    private var blocks: [String: BlockState] = [:]

    mutating func handle(_ event: RexEvent) -> String? {
        switch event {
        case let .status(block, state, app):
            var current = blocks[block] ?? BlockState()
            let wasWorking = current.state == "working"
            current.state = state
            current.app = app
            var topic: String?
            if state == "working", !wasWorking, app != nil, let title = current.title {
                topic = Self.cleanTitle(title)
                if topic != nil { current.lastTopic = topic }
            }
            blocks[block] = current
            return topic
        case let .statusRemoved(block):
            blocks[block]?.state = nil
            blocks[block]?.app = nil
            return nil
        case let .title(block, title):
            var current = blocks[block] ?? BlockState()
            current.title = title
            var topic: String?
            if current.state == "working", current.app != nil,
               let cleaned = Self.cleanTitle(title), cleaned != current.lastTopic {
                topic = cleaned
                current.lastTopic = cleaned
            }
            blocks[block] = current
            return topic
        }
    }

    private static let genericTitles: Set<String> = [
        "claude", "claude code", "codex", "gemini", "aider", "opencode",
        "zsh", "bash", "fish", "sh", "shell", "login", "terminal",
    ]

    /// Titulek bez úvodních symbolů (spinner, ikona); `nil` pro prázdný nebo obecný titulek.
    static func cleanTitle(_ title: String) -> String? {
        let withoutPrefix = title.drop { !$0.isLetter && !$0.isNumber }
        let cleaned = String(withoutPrefix)
            .components(separatedBy: .newlines).joined(separator: " ")
            .trimmingCharacters(in: .whitespaces)
        guard !cleaned.isEmpty, !title.hasPrefix("/"), !title.hasPrefix("~"),
              !genericTitles.contains(cleaned.lowercased()) else { return nil }
        // Výchozí titulek shellu „uživatel@stroj: ~/cesta“.
        if cleaned.range(of: #"^\S+@\S+:"#, options: .regularExpression) != nil { return nil }
        return cleaned
    }
}

enum AgentNoteAppender {
    /// Poznámka s tématem jako novou odrážkou na konci; `nil`, když už téma v poznámce je.
    static func append(_ topic: String, to note: String?) -> String? {
        let key = normalized(topic)
        let existing = (note ?? "").components(separatedBy: .newlines).map(normalized)
        guard !existing.contains(key) else { return nil }
        let line = "\(BulletText.marker) \(topic)"
        let base = (note ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        return BulletText.clean(base.isEmpty ? line : base + "\n" + line)
    }

    private static func normalized(_ line: String) -> String {
        var text = line.trimmingCharacters(in: .whitespaces)
        if text.hasPrefix(BulletText.marker) { text.removeFirst(BulletText.marker.count) }
        return text.trimmingCharacters(in: .whitespaces).lowercased()
    }
}

/// Poslouchá `rex events` a zapisuje témata do poznámky běžícího záznamu.
/// Zapnutí je v Nastavení › Poznámky; Rex server sám nespouští.
@MainActor
final class RexAgentListener {
    static var isEnabled: Bool {
        UserDefaults.standard.bool(forKey: SettingsKey.rexAgentNotes)
    }

    static func locateRex() -> URL? {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        return [
            "\(home)/Library/Application Support/com.superlogical.rex/RexServer/Versions/Current/Rex Server.app/Contents/MacOS/rex",
            "/opt/homebrew/bin/rex",
            "/usr/local/bin/rex",
            "\(home)/.local/bin/rex",
        ]
        .first { FileManager.default.isExecutableFile(atPath: $0) }
        .map { URL(fileURLWithPath: $0) }
    }

    private let timer: TimerController
    private let context: ModelContext
    /// Je otevřené okno poznámky? Témata se pak odkládají, aby je uložení okna nepřepsalo.
    var isEditingNote: () -> Bool = { false }

    private var tracker = AgentTopicTracker()
    private var pending: [String] = []
    private var process: Process?
    private var buffer = Data()
    private var retryDelay: TimeInterval = 5
    private var retryWork: DispatchWorkItem?
    private var defaultsObserver: NSObjectProtocol?

    init(timer: TimerController, context: ModelContext) {
        self.timer = timer
        self.context = context
    }

    func start() {
        defaultsObserver = NotificationCenter.default.addObserver(
            forName: UserDefaults.didChangeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.updateRunning() }
        }
        updateRunning()
    }

    /// Zapíše odložená témata (po zavření okna poznámky).
    func flushPending() {
        // Okno se mohlo hned znovu otevřít (nové okno nahrazuje staré); pak počkat na jeho zavření.
        guard !isEditingNote() else { return }
        let topics = pending
        pending.removeAll()
        for topic in topics { write(topic) }
    }

    private func updateRunning() {
        if Self.isEnabled {
            if process == nil && retryWork == nil { launch() }
        } else {
            stop()
        }
    }

    private func stop() {
        retryWork?.cancel()
        retryWork = nil
        if let process {
            self.process = nil
            process.terminationHandler = nil
            (process.standardOutput as? Pipe)?.fileHandleForReading.readabilityHandler = nil
            if process.isRunning { process.terminate() }
        }
        tracker = AgentTopicTracker()
        pending.removeAll()
        buffer.removeAll()
    }

    private func launch() {
        retryWork = nil
        guard let rex = Self.locateRex() else { scheduleRetry(); return }
        let process = Process()
        process.executableURL = rex
        process.arguments = ["events", "--all", "--json", "--autostart=false"]
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        process.standardInput = FileHandle.nullDevice
        pipe.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            DispatchQueue.main.async {
                MainActor.assumeIsolated { self?.receive(data) }
            }
        }
        process.terminationHandler = { [weak self] ended in
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self, self.process === ended else { return }
                    (ended.standardOutput as? Pipe)?.fileHandleForReading.readabilityHandler = nil
                    self.process = nil
                    self.tracker = AgentTopicTracker()
                    self.buffer.removeAll()
                    self.scheduleRetry()
                }
            }
        }
        do {
            try process.run()
            self.process = process
            retryDelay = 5
        } catch {
            scheduleRetry()
        }
    }

    private func scheduleRetry() {
        guard Self.isEnabled else { return }
        let work = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.retryWork != nil else { return }
                self.retryWork = nil
                if Self.isEnabled && self.process == nil { self.launch() }
            }
        }
        retryWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + retryDelay, execute: work)
        retryDelay = min(retryDelay * 2, 60)
    }

    private func receive(_ data: Data) {
        guard process != nil, !data.isEmpty else { return }
        buffer.append(data)
        while let newline = buffer.firstIndex(of: 0x0A) {
            let line = String(decoding: buffer[buffer.startIndex..<newline], as: UTF8.self)
            buffer.removeSubrange(buffer.startIndex...newline)
            if let event = RexEventParser.parse(line), let topic = tracker.handle(event) {
                handle(topic)
            }
        }
    }

    private func handle(_ topic: String) {
        guard timer.runningEntry != nil else { return }
        if isEditingNote() {
            if !pending.contains(topic) { pending.append(topic) }
        } else {
            write(topic)
        }
    }

    private func write(_ topic: String) {
        // Záznam mohl mezitím zmizet (smazání, obnova zálohy) nebo se zastavit.
        guard let entry = timer.runningEntry, !entry.isDeleted, entry.modelContext != nil,
              let note = AgentNoteAppender.append(topic, to: entry.note) else { return }
        entry.note = note
        try? context.save()
    }
}
