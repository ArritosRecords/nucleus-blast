import AppKit
import Foundation
import MCP

// Nucleus Blast · Logic Pro + Suno MCP. Serveur natif fait par Nuclé pour Arritos Records.
// Il parle le protocole MCP sur l'entrée et la sortie standard, et expose un outil à commandes : `logic`.

public enum NucleusBlast {
    static let name = "nucleus-blast"
    static let title = "Nucleus Blast · Logic Pro + Suno MCP"
    static let version = "0.2.2"

    static let instructions = """
        Nucleus Blast drives Logic Pro on this Mac through macOS Accessibility. One tool, `logic`, takes a `command` and its \
        `params`. Every command reads its result back and says `verified: true` only when Logic showed the expected state. \
        Commands that change the project need `confirmed: true`. A Logic dialog is never answered on its own: its text is \
        returned so the user can decide. Start with `health {}` to check permissions, then `project {}` and `tracks {}` to see \
        the project; `help {}` lists every command. It does not listen to audio and it does not compose: the producer decides, the tool executes and reads back.
        """

    static let usage = """
        nucleus-blast \(version) · full-stack control for Logic Pro (MCP server)

        Usage:
          nucleus-blast            start the MCP server on standard input / output (what an MCP client launches)
          nucleus-blast --check    print what the server sees: permissions, Logic Pro, project window
          nucleus-blast --version  print the version
          nucleus-blast --help     print this text
        """
}

/// Un seul appel à la fois : deux gestes simultanés dans Logic se marcheraient dessus.
actor CallGate {
    private var busy = false
    private var waiting: [CheckedContinuation<Void, Never>] = []

    func enter() async {
        if !busy { busy = true; return }
        await withCheckedContinuation { waiting.append($0) }
    }

    func leave() {
        if waiting.isEmpty { busy = false } else { waiting.removeFirst().resume() }
    }
}

extension NucleusBlast {
    /// Point d'entrée du programme. Rend le code de sortie.
    public static func run(arguments: [String]) async -> Int32 {
        if arguments.contains("--version") || arguments.contains("-V") {
            print(version)
            return 0
        }
        if arguments.contains("--help") || arguments.contains("-h") {
            print(usage)
            return 0
        }
        if arguments.contains("--check") {
            print(Nucleus.json(Nucleus.healthReport()))
            return 0
        }
        do {
            let server = await makeServer()
            try await server.start(transport: QuietStdioTransport())
            await server.waitUntilCompleted()
            return 0
        } catch {
            FileHandle.standardError.write(Data("nucleus-blast: \(error)\n".utf8))
            return 1
        }
    }

    /// Le serveur MCP : il annonce l'outil et sert un appel à la fois.
    static func makeServer() async -> Server {
        let gate = CallGate()
        let server = Server(
            name: name,
            version: version,
            title: title,
            instructions: instructions,
            capabilities: .init(resources: .init(subscribe: false, listChanged: false), tools: .init(listChanged: false))
        )
        // Les ressources : les lectures courantes sous une adresse logic://… Elles passent par les mêmes commandes, une à
        // la fois, avec le même filet que les appels d'outil.
        await server.withMethodHandler(ListResources.self) { _ in
            ListResources.Result(resources: Nucleus.resources)
        }
        await server.withMethodHandler(ListResourceTemplates.self) { _ in
            ListResourceTemplates.Result(templates: [])
        }
        await server.withMethodHandler(ReadResource.self) { request in
            guard let arguments = Nucleus.resourceArguments(uri: request.uri) else {
                let known = Nucleus.resourceSpecs.map(\.uri).joined(separator: ", ")
                return ReadResource.Result(contents: [.text(Nucleus.json([
                    "success": false, "error": "unknown_resource", "hint": "no resource at \(request.uri). Resources: \(known)",
                ]), uri: request.uri, mimeType: "application/json")])
            }
            await gate.enter()
            if Task.isCancelled {
                await gate.leave()
                return ReadResource.Result(contents: [.text(Nucleus.json(["success": false, "error": "cancelled"]), uri: request.uri, mimeType: "application/json")])
            }
            let result = await Task.detached { await served(arguments) }.value
            await gate.leave()
            var text = "{}"
            if case .text(let body, _, _)? = result.content.first { text = body }
            return ReadResource.Result(contents: [.text(text, uri: request.uri, mimeType: "application/json")])
        }
        await server.withMethodHandler(ListTools.self) { _ in
            ListTools.Result(tools: [Nucleus.tool])
        }
        await server.withMethodHandler(CallTool.self) { call in
            guard call.name == Nucleus.toolName || Nucleus.toolAliases.contains(call.name) else {
                return toolTextResult(Nucleus.json([
                    "success": false, "verified": false, "error": "unknown_tool",
                    "hint": "this server has one tool: \(Nucleus.toolName) {command, params}",
                ]), isError: true)
            }
            await gate.enter()
            // Un appel annulé par le client pendant qu'il attendait son tour ne s'exécute pas.
            if Task.isCancelled {
                await gate.leave()
                return toolTextResult(Nucleus.json([
                    "tool": Nucleus.toolName, "success": false, "verified": false, "error": "cancelled",
                    "hint": "the call was cancelled before it started: nothing was done in Logic",
                ]), isError: true)
            }
            // Un appel déjà commencé va au bout dans une tâche à part, que l'annulation n'atteint pas : une commande
            // interrompue au milieu verrait toutes ses attentes revenir aussitôt (menus ouverts pendant la frappe, relectures
            // à vide). Elle finit donc proprement ; sa réponse est simplement perdue si le client n'écoute plus.
            let arguments = call.arguments ?? [:]
            let result = await Task.detached { await served(arguments) }.value
            await gate.leave()
            return result
        }
        return server
    }

    /// Un appel, du début à la fin, avec le filet qui rend à l'utilisateur l'application qu'il utilisait.
    static func served(_ arguments: [String: Value]) async -> CallTool.Result {
        // Si Logic passe devant pendant l'appel alors que l'utilisateur était dans une autre app, on remet cette app devant :
        // ses frappes ne doivent jamais partir dans Logic. Seule exception : il a lui-même cliqué pendant un appel long,
        // APRÈS la dernière fois où le serveur a mis Logic devant ; c'est alors lui qui a choisi l'app de devant.
        // Surveillance laissée par l'appel précédent (projet qui finissait de charger) : arrêtée ici. Si Logic est passé devant
        // tout seul entre-temps, l'app à rendre reste celle d'avant, pas Logic (constaté le 11/11/2026).
        let watched = FrontWatch.shared.take()
        var previousFront = Nucleus.frontmostToken()
        if let watched, let front = previousFront, FrontWatch.isLogic(front) {
            Nucleus.mouseDebug("token: Logic came forward by itself after the last call, keeping \(watched.app.localizedName ?? "?")")
            previousFront = watched.app
        }
        let started = Date()
        let result = await Nucleus.handle(arguments: arguments)
        // Le journal : ce qui a été demandé, et ce qui en est sorti.
        let command = (arguments["command"]?.stringValue ?? "").lowercased()
        if !["trace", "support", "help"].contains(command) {
            let read = Nucleus.outcome(of: result)
            let params = arguments["params"]?.objectValue ?? arguments.filter { $0.key != "command" && $0.key != "params" }
            Journal.shared.add(CallRecord(at: started, command: command, params: Nucleus.shortParams(params), success: read.success,
                                          verified: read.verified, error: read.error, seconds: Date().timeIntervalSince(started)))
        }
        if !Nucleus.userChoseFrontApp(since: started) {
            Nucleus.restoreFrontmost(previous: previousFront)
            await Nucleus.ensureFrontRestored(previous: previousFront)
            if FrontWatch.mayChangeProject(arguments) {
                FrontWatch.shared.start(previous: previousFront, seconds: FrontWatch.afterProjectChange)
            } else if let watched {
                FrontWatch.shared.start(previous: previousFront, seconds: watched.until.timeIntervalSinceNow)
            }
        }
        return result
    }
}
