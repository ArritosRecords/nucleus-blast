import Foundation
import MCP

// Nucleus Blast · le journal des appels, les enchaînements et le rapport de support.
// - `trace {}`   : ce que le serveur a fait dernièrement (commande, paramètres, résultat, durée).
// - `batch {}`   : plusieurs commandes d'affilée, arrêt au premier échec, ou simple répétition à blanc.
// - `support {}` : tout ce qu'il faut joindre à une demande d'aide, en un objet.

/// Une ligne du journal.
struct CallRecord {
    let at: Date
    let command: String
    let params: String
    let success: Bool
    let verified: Bool
    let error: String
    let seconds: Double

    var asObject: [String: Any] {
        var o: [String: Any] = ["at": Journal.stamp(at), "command": command, "params": params, "success": success, "verified": verified,
                                "seconds": (seconds * 10).rounded() / 10]
        if !error.isEmpty { o["error"] = error }
        return o
    }
}

/// Journal en mémoire (les 300 derniers appels de ce serveur) et sur disque (`trace.jsonl` dans le dossier de données).
final class Journal: @unchecked Sendable {
    static let shared = Journal()
    private let lock = NSLock()
    private var records: [CallRecord] = []
    private let capacity = 300
    private let fileLimit = 2_000_000

    static func stamp(_ date: Date) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd HH:mm:ss"
        return f.string(from: date)
    }

    var file: URL { Places.home.appendingPathComponent("trace.jsonl") }

    func add(_ record: CallRecord) {
        lock.lock()
        records.append(record)
        if records.count > capacity { records.removeFirst(records.count - capacity) }
        lock.unlock()
        // Sur disque : une ligne JSON par appel. Le fichier est coupé de moitié quand il dépasse 2 Mo.
        guard let data = try? JSONSerialization.data(withJSONObject: record.asObject, options: [.sortedKeys]) else { return }
        let fm = FileManager.default
        try? fm.createDirectory(at: Places.home, withIntermediateDirectories: true)
        if let size = (try? fm.attributesOfItem(atPath: file.path))?[.size] as? Int, size > fileLimit,
           let old = try? Data(contentsOf: file) {
            let half = old.suffix(fileLimit / 2)
            if let cut = half.firstIndex(of: 0x0A) { try? Data(half[half.index(after: cut)...]).write(to: file, options: .atomic) }
        }
        if let handle = try? FileHandle(forWritingTo: file) {
            defer { try? handle.close() }
            _ = try? handle.seekToEnd()
            try? handle.write(contentsOf: data + Data([0x0A]))
        } else {
            try? (data + Data([0x0A])).write(to: file, options: .atomic)
        }
    }

    func last(_ count: Int, failuresOnly: Bool = false) -> [CallRecord] {
        lock.lock(); defer { lock.unlock() }
        let pool = failuresOnly ? records.filter { !$0.success || !$0.verified } : records
        return Array(pool.suffix(max(0, count)))
    }

    func clear() {
        lock.lock(); records.removeAll(); lock.unlock()
        try? FileManager.default.removeItem(at: file)
    }

    var count: Int { lock.lock(); defer { lock.unlock() }; return records.count }
}

extension Nucleus {
    /// Lit dans une réponse ce que le journal retient : réussite, relecture, code d'erreur.
    static func outcome(of result: CallTool.Result) -> (success: Bool, verified: Bool, error: String, object: [String: Any]) {
        guard case .text(let text, _, _)? = result.content.first,
              let object = try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any] else {
            return (result.isError != true, false, "", [:])
        }
        return ((object["success"] as? Bool) ?? (result.isError != true), (object["verified"] as? Bool) ?? false, (object["error"] as? String) ?? "", object)
    }

    /// Paramètres d'un appel, en JSON court, pour le journal (les textes longs sont abrégés).
    static func shortParams(_ params: [String: Value]) -> String {
        guard let data = try? JSONEncoder().encode(params), let text = String(data: data, encoding: .utf8) else { return "{}" }
        return text.count > 300 ? String(text.prefix(300)) + "…" : text
    }

    // MARK: - trace

    static func traceCommand(params: [String: Value]) -> CallTool.Result {
        if boolParamOrNil(params, "clear") == true {
            guard case .value(true) = strictBoolParam(params, "confirmed") else {
                return fail("confirmation_required", "trace {clear: true} erases the journal of calls (memory and file): call again with confirmed: true")
            }
            Journal.shared.clear()
            return ok(["tool": toolName, "command": "trace", "cleared": true])
        }
        let limit = min(max(intParamOrNil(params, "limit", "last") ?? 20, 1), 300)
        let failures = boolParamOrNil(params, "failures") == true
        let rows = Journal.shared.last(limit, failuresOnly: failures)
        return ok(["tool": toolName, "command": "trace", "count": rows.count, "calls": rows.map(\.asObject), "total_in_memory": Journal.shared.count,
                   "file": Journal.shared.file.path,
                   "note": "newest last. failures: true keeps only the calls that failed or were not verified; limit: 1..300"])
    }

    // MARK: - batch

    static func batchCommand(params: [String: Value]) async -> CallTool.Result {
        guard case .array(let rawSteps)? = params["steps"], !rawSteps.isEmpty else {
            return fail("invalid_params", "batch needs steps: [{command: 'name', params: {…}}, …] (30 at most)")
        }
        guard rawSteps.count <= 30 else { return fail("invalid_params", "batch takes 30 steps at most (\(rawSteps.count) given)") }
        let dryRun = boolParamOrNil(params, "dry_run") == true
        let keepGoing = boolParamOrNil(params, "continue_on_error") == true
        // Chaque étape est contrôlée AVANT d'en lancer une seule : forme, commande connue, confirmation donnée.
        var steps: [(spec: CommandSpec, params: [String: Value])] = []
        var plan: [[String: Any]] = []
        for (i, raw) in rawSteps.enumerated() {
            guard let object = raw.objectValue, let typed = object["command"]?.stringValue else {
                return fail("invalid_params", "step \(i + 1) must be an object {command: 'name', params: {…}}")
            }
            let name = commandAliases[typed.lowercased()] ?? typed.lowercased()
            guard let spec = commandsByName[name] else {
                let close = suggestions(for: name)
                return fail("unknown_command", "step \(i + 1): no command named '\(typed)'." + (close.isEmpty ? "" : " Did you mean: " + close.joined(separator: ", ") + "?"))
            }
            guard !["batch", "trace", "support"].contains(spec.name) else { return fail("invalid_params", "step \(i + 1): '\(spec.name)' cannot run inside a batch") }
            let stepParams = object["params"]?.objectValue ?? object.filter { $0.key != "command" }
            let confirmed: Bool = { if case .value(true) = strictBoolParam(stepParams, "confirmed") { return true }; return false }()
            var missing = false
            switch spec.confirmation {
            case .always: missing = !confirmed
            case .whenGiven(let keys): missing = !confirmed && keys.contains { stepParams[$0] != nil }
            default: break
            }
            if missing {
                return fail("confirmation_required", "step \(i + 1) (\(spec.name)) changes the project: give confirmed: true in ITS params. Nothing was run")
            }
            steps.append((spec, stepParams))
            plan.append(["step": i + 1, "command": spec.name, "changes_project": spec.changes, "summary": spec.summary])
        }
        if dryRun {
            return ok(["tool": toolName, "command": "batch", "dry_run": true, "steps": plan,
                       "note": "nothing was run: every step names a known command and carries the confirmation it needs. Commands that confirm inside themselves are only checked when they run"])
        }
        var done: [[String: Any]] = []
        var failedAt: Int? = nil
        for (i, step) in steps.enumerated() {
            // Un court répit entre deux étapes : Logic finit de reprendre ou de rendre le premier plan.
            if i > 0 { try? await Task.sleep(for: .milliseconds(350)) }
            if step.spec.waitsForQuietKeyboard, await waitKeyboardQuiet(timeout: 90) >= 89.5 {
                done.append(["step": i + 1, "command": step.spec.name, "success": false, "error": "user_busy"])
                failedAt = i + 1
                break
            }
            let started = Date()
            prepareWalks(for: step.spec.name)   // le Browser de Logic 13 n'est traversé que par les étapes qui y travaillent
            let result = await step.spec.run(step.spec.name, step.params)
            let read = outcome(of: result)
            var row = read.object
            row["step"] = i + 1
            row["command"] = step.spec.name
            row["seconds"] = (Date().timeIntervalSince(started) * 10).rounded() / 10
            done.append(row)
            Journal.shared.add(CallRecord(at: started, command: "batch › " + step.spec.name, params: shortParams(step.params), success: read.success,
                                          verified: read.verified, error: read.error, seconds: Date().timeIntervalSince(started)))
            // Un échec, ou une action non vérifiée, arrête l'enchaînement : la suite reposait sur ce résultat.
            if !read.success || (step.spec.changes && !read.verified && row["verified"] != nil && step.spec.name != "menu" && step.spec.name != "mouse") {
                failedAt = i + 1
                if !keepGoing { break }
            }
        }
        let o: [String: Any] = ["tool": toolName, "command": "batch", "requested": steps.count, "ran": done.count, "results": done,
                                "stopped_at": failedAt.map { $0 as Any } ?? NSNull()]
        if let failedAt, !keepGoing {
            return unverified(o.merging(["hint": "step \(failedAt) did not succeed: the \(steps.count - done.count) step(s) after it were NOT run. Nothing is undone automatically: read the state, then decide"]) { $1 })
        }
        return failedAt == nil ? ok(o) : unverified(o.merging(["hint": "at least one step did not succeed (continue_on_error was set)"]) { $1 })
    }

    // MARK: - support

    static func supportCommand(params: [String: Value]) -> CallTool.Result {
        var o: [String: Any] = ["tool": toolName, "command": "support", "generated": Journal.stamp(Date())]
        o["health"] = healthReport()
        o["commands"] = registry.count
        o["recent_calls"] = Journal.shared.last(40).map(\.asObject)
        o["recent_failures"] = Journal.shared.last(20, failuresOnly: true).map(\.asObject)
        var environment: [String: String] = [:]
        for key in ["LOGIC_PRO_BUNDLE_ID", "NUCLEUS_BLAST_HOME", "NUCLEUS_BLAST_MENUS_INDEX", "NUCLEUS_BLAST_TRANSIT", "NUCLEUS_BLAST_DEBUG"] {
            if let value = ProcessInfo.processInfo.environment[key] { environment[key] = value }
        }
        o["environment"] = environment
        o["trace_file"] = Journal.shared.file.path
        if boolParamOrNil(params, "save") == true {
            guard case .value(true) = strictBoolParam(params, "confirmed") else {
                return fail("confirmation_required", "support {save: true} writes a file on the Desktop: call again with confirmed: true")
            }
            let url = URL(fileURLWithPath: Places.desktop).appendingPathComponent("nucleus-blast-support-\(Int(Date().timeIntervalSince1970)).json")
            do {
                try Data(json(o).utf8).write(to: url, options: .atomic)
                o["saved_to"] = url.path
            } catch {
                return unverified(o.merging(["hint": "the report could not be written to the Desktop: \(error.localizedDescription)"]) { $1 })
            }
        }
        o["note"] = "read-only. Recent calls show parameters (file paths included): read the report before sharing it. save: true writes it to the Desktop"
        return ok(o)
    }
}
