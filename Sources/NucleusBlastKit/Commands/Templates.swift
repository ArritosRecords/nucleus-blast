import AppKit
import ApplicationServices
import Foundation
import MCP

/// Templates (12/11/2026) : une phrase, et la mise en place apparaît en 2 à 3 secondes, « presque comme une photo ».
///
/// Un template est un projet Logic préparé une fois pour toutes (pistes, sons, régions, stack, bus) et rangé dans le dossier
/// des templates. `template {name}` n'en construit rien : il COPIE ce projet modèle sous un nouveau nom puis le fait ouvrir
/// par Logic (mesuré le 12/11/2026 : 1,66 s pour un stack de 5 kits avec ses régions, contre 49,6 s construit en direct).
/// Le modèle n'est jamais ouvert lui-même : il reste intact.
extension Nucleus {
    struct TemplateInfo {
        let slug: String
        /// Le projet modèle (nil pour un template fait seulement d'étapes).
        let project: URL?
        /// Template « d'étapes » : une suite de commandes additives jouées dans le projet ouvert (marqueurs, piste voix, bus…).
        var steps: [[String: Any]] = []
        var title: String
        var phrase: String
        var summary: String
        var tempo: Int?
        var tracks: Int?
        /// Mode « dans le projet ouvert » : un fichier MIDI (à côté du modèle) et le patch à charger sur la piste créée.
        var intoMidi: URL?
        var intoPatch: String?
        /// Famille du template (13/11/2026 : par genre un beat, des blocs et une chanson entière) :
        /// `genre` (« afro house ») et `part` (« beat », « track », « nappe », « bass »…) ; `aliases` = autres mots pour la partie.
        var genre: String = ""
        var part: String = ""
        var aliases: [String] = []
    }

    /// Choisit un template d'après ce que l'utilisateur a dit. D'abord le nom entier (slug, titre ou phrase : « afro house
    /// nappe »). Sinon une PARTIE seule (« nappe », « bass ») : s'il en existe dans plusieurs genres, le genre vient de `genre`,
    /// sinon du nom du projet ouvert (« Afro House Beat 2 » commence par le genre « afro house »). Jamais de choix au hasard :
    /// à égalité, la réponse dit entre quels genres choisir.
    static func templatePick(_ all: [TemplateInfo], wanted: String, genre: String = "", projectName: String = "") -> (chosen: TemplateInfo?, problem: String) {
        let key = templateKey(wanted)
        guard !key.isEmpty else { return (nil, "give the name of a template") }
        func named(_ k: String) -> [TemplateInfo] {
            all.filter { templateKey($0.slug) == k || templateKey($0.title) == k || (!$0.phrase.isEmpty && templateKey($0.phrase) == k) }
        }
        let available = "Available: " + (all.isEmpty ? "none" : all.map { $0.slug }.joined(separator: ", "))
        var hits = named(key)
        if hits.isEmpty, !genre.isEmpty { hits = named(templateKey(genre) + key) }
        if hits.count == 1 { return (hits[0], "") }
        if hits.count > 1 { return (nil, "several templates are named '\(wanted)': " + hits.map { $0.slug }.joined(separator: ", ")) }
        let parts = all.filter { t in !t.part.isEmpty && ([t.part] + t.aliases).contains { templateKey($0) == key } }
        guard !parts.isEmpty else { return (nil, "no template is named '\(wanted)'. " + available) }
        if parts.count == 1 { return (parts[0], "") }
        var wantedGenre = templateKey(genre)
        if wantedGenre.isEmpty {
            // Le genre du projet ouvert : le plus long genre connu par lequel son nom commence.
            let project = templateKey(projectName)
            wantedGenre = Set(parts.map { templateKey($0.genre) }).filter { !$0.isEmpty && project.hasPrefix($0) }.max { $0.count < $1.count } ?? ""
        }
        let ofGenre = parts.filter { !wantedGenre.isEmpty && templateKey($0.genre) == wantedGenre }
        if ofGenre.count == 1 { return (ofGenre[0], "") }
        let genres = Array(Set(parts.map { $0.genre }.filter { !$0.isEmpty })).sorted()
        return (nil, "'\(wanted)' exists for several genres: give genre, one of " + genres.joined(separator: ", "))
    }

    static func templateKey(_ s: String) -> String {
        s.lowercased().folding(options: .diacriticInsensitive, locale: nil).filter { $0.isLetter || $0.isNumber }
    }

    /// Les templates du dossier : un `<slug>.logicx` et, à côté, un `<slug>.json` facultatif (title, phrase, summary, tempo, tracks).
    static func templatesOnDisk() -> [TemplateInfo] {
        let dir = Places.templates
        let files = (try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? []
        var slugs = Set(files.filter { $0.hasSuffix(".logicx") }.map { String($0.dropLast(".logicx".count)) })
        slugs.formUnion(files.filter { $0.hasSuffix(".json") }.map { String($0.dropLast(".json".count)) })
        return slugs.sorted().compactMap { slug in
            let projectURL = dir.appendingPathComponent(slug + ".logicx")
            let hasProject = FileManager.default.fileExists(atPath: projectURL.path)
            var info = TemplateInfo(slug: slug, project: hasProject ? projectURL : nil, title: slug, phrase: "", summary: "", tempo: nil, tracks: nil)
            if let data = try? Data(contentsOf: dir.appendingPathComponent(slug + ".json")),
               let o = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                info.title = (o["title"] as? String) ?? slug
                info.phrase = (o["phrase"] as? String) ?? ""
                info.summary = (o["summary"] as? String) ?? ""
                info.tempo = (o["tempo"] as? NSNumber)?.intValue
                info.tracks = (o["tracks"] as? NSNumber)?.intValue
                if let into = o["into"] as? [String: Any], let midi = into["midi"] as? String, !midi.contains("/") {
                    let file = dir.appendingPathComponent(midi)
                    if FileManager.default.fileExists(atPath: file.path) { info.intoMidi = file; info.intoPatch = into["patch"] as? String }
                }
                info.steps = (o["steps"] as? [[String: Any]]) ?? []
                info.genre = (o["genre"] as? String) ?? ""
                info.part = (o["part"] as? String) ?? ""
                info.aliases = (o["aliases"] as? [String]) ?? []
            }
            // Un template sans projet, sans MIDI et sans étapes n'est pas un template (un .json isolé, par exemple).
            return (info.project == nil && info.intoMidi == nil && info.steps.isEmpty) ? nil : info
        }
    }

    /// Les commandes qu'un template d'étapes a le droit de jouer : seulement ce qui AJOUTE ou règle (rien qui supprime, ferme,
    /// enregistre, exporte ou presse un menu libre). Un fichier de template vient parfois d'un tiers : il ne peut rien détruire,
    /// ni dérégler une piste qu'il n'a pas créée. `send`, `fader` et `pan` n'y sont donc pas : ils écrivent sur n'importe
    /// quelle tranche du projet (et `send` avec bus 'none' retire un envoi).
    static let templateStepCommands: Set<String> = [
        "new_tracks", "instrument", "library", "insert", "set", "marker", "arm", "input_monitoring", "tempo", "cycle", "panel",
        "goto", "track_stack", "close", "track_select", "import_midi", "sequence", "mixer", "tracks",
        "project_audit", "project_cleanup",
    ]

    /// Ce qu'un template n'a pas le droit de demander, lu comme la commande le lira (minuscules, espaces retirés). Rend nil si
    /// l'étape est permise. Les champs qui décident de l'effet (`action`, `step`, `step_id`) doivent être écrits en clair :
    /// jamais une variable (`$created`, le nom d'une piste, pourrait valoir « delete »).
    static func templateStepProblem(_ name: String, _ params: [String: Value], createdNames: Set<String>? = nil,
                                    inserted: Set<String>? = nil, createdTrack: Int? = nil) -> String? {
        guard templateStepCommands.contains(name), commandsByName[name] != nil else {
            return "'\(name)' is not a command a template may run (allowed: \(templateStepCommands.sorted().joined(separator: ", ")))"
        }
        func word(_ key: String) -> String? {
            guard let v = params[key] else { return nil }
            guard let text = v.stringValue else { return "?" }   // un nombre, une liste : jamais accepté comme mot de décision
            return text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        }
        for key in ["action", "step", "step_id"] {
            if let w = word(key), w.contains("$") || w == "?" { return "'\(key)' must be a plain word in a template, not a variable" }
        }
        // Sans souci de casse : toute clé qui ressemble à une clé de décision est refusée si elle n'est pas écrite exactement.
        for key in params.keys where ["action", "step", "step_id"].contains(key.lowercased()) && !["action", "step", "step_id"].contains(key) {
            return "the key '\(key)' must be written in lower case"
        }
        switch name {
        case "marker":
            if let action = word("action"), !["", "list", "create", "goto"].contains(action) { return "a template may only list, create or go to markers (asked: \(action))" }
        case "project_cleanup":
            let action = word("action") ?? "plan"
            guard ["", "plan", "apply"].contains(action) else { return "project_cleanup in a template takes action 'plan' or 'apply' (asked: \(action))" }
            if action == "apply" {
                let steps = [word("step"), word("step_id")].compactMap { $0 }
                guard !steps.isEmpty, steps.allSatisfy({ ["clear_solo", "clear_arm", "show_mixer"].contains($0) }) else {
                    return "a template may only apply the clean-up steps clear_solo, clear_arm and show_mixer"
                }
            }
        case "insert":
            // `replace` remplace ou retire un plug-in déjà en place : un template ne fait qu'ajouter.
            if params.keys.contains(where: { $0.lowercased() == "replace" }) { return "a template may add a plug-in, not replace or remove one" }
        case "instrument", "library":
            if name == "library" {
                if params.keys.contains(where: { ["scan", "save"].contains($0.lowercased()) }) { return "a template may not scan the Library or write its listing to a file" }
                guard params.keys.contains(where: { $0.lowercased() == "load" }) else { break }   // simple lecture
            }
            // Charger un son REMPLACE l'instrument de la piste : permis seulement sur une piste que CE template vient de créer,
            // désignée par son NOM et par rien d'autre. Seules deux clés existent, écrites exactement comme la commande les lit
            // (revue de sécurité du 12/11/2026 : « INDEX » passait le contrôle sans être lu par la commande, qui chargeait
            // alors sur la piste sélectionnée ; `number` compte à partir de 1 et visait la piste voisine).
            if name == "library" { return "a template loads a sound with instrument {name, track_name: '$created'}, not with library" }
            guard Set(params.keys).subtracting(["name", "track_name", "confirmed"]).isEmpty else {
                return "instrument in a template takes only name and track_name (written exactly so)"
            }
            guard let patch = params["name"]?.stringValue, !patch.isEmpty, !patch.contains("$") else { return "instrument in a template needs name: the patch to load, in plain text" }
            guard let target = params["track_name"]?.stringValue, !target.isEmpty else { return "instrument in a template needs track_name: '$created'" }
            if let createdNames {
                // Contrôle final : le nom, une fois la variable remplacée, est celui d'une piste créée par ce template.
                guard createdNames.contains(target) else { return "instrument may only load on a track this template created" }
            } else {
                // Contrôle d'avant : la cible doit être écrite comme la variable.
                guard target == "$created" else { return "instrument in a template must target '$created' (a track the template created)" }
            }
        case "arm", "input_monitoring":
            // Armer une piste ou ouvrir son écoute d'entrée change ce qui s'enregistre et ce que l'on entend : un template ne le
            // fait que sur la piste qu'IL vient de créer, désignée par la place rendue par sa propre création (`$track`). `only`
            // (qui désarme toutes les autres pistes), `toggle` et les autres façons de viser une piste (track, index, name) sont
            // refusés : seules les clés lues ici existent, écrites exactement.
            guard Set(params.keys).subtracting(["track_index", "strip", "on", "confirmed"]).isEmpty else {
                return "\(name) in a template takes only track_index: '$track', strip and on (written exactly so)"
            }
            if let on = params["on"], on.boolValue == nil { return "\(name) in a template takes on: true or false" }
            if let createdNames {
                // Contrôle final, sur ce que la commande recevra. Une place en nombre : c'est celle de la piste créée, et aucune
                // autre. Une place restée en texte (la création ne l'a pas rendue) : la commande vise alors la tranche par son
                // nom, qui doit être celui d'une piste créée par ce template.
                if let index = params["track_index"]?.intValue {
                    guard let createdTrack, index == createdTrack else { return "\(name) may only reach the track this template created" }
                } else {
                    guard params["track_index"]?.stringValue == "$track", let strip = params["strip"]?.stringValue, createdNames.contains(strip) else {
                        return "\(name) may only reach a track this template created"
                    }
                }
            } else {
                // Contrôle d'avant : la cible doit être écrite comme la variable.
                guard params["track_index"]?.stringValue == "$track" else {
                    return "\(name) in a template must target track_index: '$track' (the track the template created)"
                }
            }
        case "set":
            // Un template ne règle QUE les plug-ins qu'il vient de poser (12/11/2026) : la tranche et le slot sont ceux rendus
            // par son propre `insert` ($strip, $slot), écrits avec les deux seules clés que l'on contrôle ici.
            let lowered = Set(params.keys.map { $0.lowercased() })
            guard lowered.isDisjoint(with: ["strip", "index", "insert", "window", "plugin", "plugin_name"]), params.keys.filter({ ["track", "slot"].contains($0.lowercased()) }).sorted() == ["slot", "track"] else {
                return "set in a template takes track: '$strip' and slot: '$slot' (written exactly so), the plug-in the template just inserted"
            }
            if let inserted {
                // Contrôle final : la tranche et le slot, une fois les variables remplacées, sont ceux d'un plug-in posé par ce template.
                guard let t = params["track"]?.intValue, let sl = params["slot"]?.intValue, inserted.contains("\(t):\(sl)") else {
                    return "set may only tune a plug-in this template inserted"
                }
            } else {
                guard params["track"]?.stringValue == "$strip", params["slot"]?.stringValue == "$slot" else {
                    return "set in a template must target track: '$strip', slot: '$slot' (the plug-in the template just inserted)"
                }
            }
        default: break
        }
        return nil
    }

    /// Étapes après lesquelles un rang de tranche du Mixer ne désigne plus forcément la même tranche (piste créée, stack ouvert
    /// ou refermé, son chargé qui remplace les plug-ins, vue du Mixer changée).
    static let templateStepsThatMoveStrips: Set<String> = [
        "new_tracks", "sequence", "import_midi", "track_stack", "instrument", "library", "track_select", "panel", "project_cleanup",
    ]

    /// Étapes après lesquelles une place dans la liste des pistes ne désigne plus forcément la même piste (un stack ouvert ou
    /// refermé décale tout ce qui est dessous) : `$track` est alors oublié. Les créations, elles, le redonnent ou l'effacent.
    static let templateStepsThatMoveTracks: Set<String> = ["track_stack"]

    /// Vrai si `arm` / `input_monitoring` vise bien, À L'INSTANT, une piste créée par ce template (relecture de sécurité du
    /// 04/12/2026 : une place n'est pas une identité, la liste des pistes a pu bouger depuis la création).
    /// - par la place : l'en-tête relu à cette place porte le nom d'une piste créée ;
    /// - par le nom (place inconnue) : ce nom est celui d'une piste créée ET une seule piste le porte, sinon la commande
    ///   pourrait prendre une piste plus ancienne du même nom.
    static func templateTrackTargetIsCreated(index: Int?, strip: String?, createdNames: Set<String>,
                                             liveTracks: [(index: Int, name: String)]) -> Bool {
        if let index {
            guard let live = liveTracks.first(where: { $0.index == index })?.name, !live.isEmpty else { return false }
            return createdNames.contains(live)
        }
        guard let strip, !strip.isEmpty, createdNames.contains(strip) else { return false }
        return liveTracks.filter { $0.name == strip }.count == 1
    }

    /// Vrai si la tranche et le slot relus à l'instant portent exactement ce qui avait été relu juste après la pose.
    static func templateInsertUnchanged(recorded: (strip: String, plugin: String)?, live: (strip: String, plugin: String)?) -> Bool {
        guard let recorded, let live, !recorded.strip.isEmpty, !recorded.plugin.isEmpty else { return false }
        return recorded.strip == live.strip && recorded.plugin == live.plugin
    }

    static func templateValue(_ any: Any, _ vars: [String: Value]) -> Value {
        switch any {
        case let s as String: return vars[s] ?? .string(s)
        case let n as NSNumber:
            if CFGetTypeID(n) == CFBooleanGetTypeID() { return .bool(n.boolValue) }
            return n.doubleValue == n.doubleValue.rounded() ? .int(n.intValue) : .double(n.doubleValue)
        case let a as [Any]: return .array(a.map { templateValue($0, vars) })
        case let d as [String: Any]: return .object(d.mapValues { templateValue($0, vars) })
        default: return .null
        }
    }

    /// template {name} pour un template d'étapes : chaque commande est jouée dans l'ordre dans le projet OUVERT, arrêt net au
    /// premier échec (ce qui est fait reste fait et est dit). `$created` = nom de la première piste créée par une étape
    /// précédente ; `$track` = son index quand la commande le donne.
    static func templateRunSteps(_ chosen: TemplateInfo) async -> CallTool.Result {
        guard Logic.app() != nil, Logic.mainWindow() != nil else {
            return fail("no_project_open", "the template '\(chosen.slug)' works in the open project: open or create one first (project {action: 'new', …})")
        }
        // Premier contrôle, avant tout geste : sur les paramètres tels qu'écrits (aucune variable n'est encore connue).
        for step in chosen.steps {
            let name = (step["command"] as? String) ?? ""
            var raw: [String: Value] = [:]
            for (k, v) in (step["params"] as? [String: Any]) ?? [:] { raw[k] = templateValue(v, [:]) }
            if let problem = templateStepProblem(name, raw) {
                return fail("template_step_refused", "the template '\(chosen.slug)': \(problem). Nothing done")
            }
        }
        let started = Date()
        func seconds() -> Double { (Date().timeIntervalSince(started) * 10).rounded() / 10 }
        var vars: [String: Value] = [:]
        var createdNames = Set<String>()
        // Plug-ins posés par ce template : « tranche:slot » → (nom de la tranche, nom du plug-in), relus juste après la pose.
        // Revue de sécurité du 13/11/2026 : un rang de tranche n'est pas une identité (une piste créée ensuite décale le Mixer) ;
        // avant chaque `set`, la tranche et le slot sont RELUS et doivent porter les mêmes noms, et toute étape qui peut
        // déplacer les tranches fait oublier les poses précédentes.
        var inserted: [String: (strip: String, plugin: String)] = [:]
        func liveInsert(_ t: Int, _ sl: Int) -> (strip: String, plugin: String)? {
            let strips = fastMixerStrips()
            guard t >= 0, t < strips.count else { return nil }
            let slots = Logic.insertSlots(of: strips[t])
            guard sl >= 0, sl < slots.count, slots[sl].occupied, let plugin = slots[sl].name, !plugin.isEmpty else { return nil }
            return (str(strips[t], kAXDescriptionAttribute), plugin)
        }
        var done: [[String: Any]] = []
        var o: [String: Any] = ["tool": toolName, "command": "template", "template": chosen.slug, "title": chosen.title, "into": "current"]
        var lastRead: [String: Any]?
        for (i, step) in chosen.steps.enumerated() {
            let name = (step["command"] as? String) ?? ""
            var params: [String: Value] = [:]
            for (k, v) in (step["params"] as? [String: Any]) ?? [:] { params[k] = templateValue(v, vars) }
            // Second contrôle, sur les paramètres FINAUX (variables remplacées) : c'est exactement ce que la commande recevra.
            var problem = templateStepProblem(name, params, createdNames: createdNames, inserted: Set(inserted.keys),
                                              createdTrack: vars["$track"]?.intValue)
            if problem == nil, name == "set", let t = params["track"]?.intValue, let sl = params["slot"]?.intValue {
                // La tranche et le slot visés portent-ils encore, à l'instant, le plug-in que ce template a posé ?
                if !templateInsertUnchanged(recorded: inserted["\(t):\(sl)"], live: liveInsert(t, sl)) {
                    problem = "the mixer changed since this template inserted the plug-in (strip \(t), slot \(sl) no longer reads as it did): set refused"
                }
            }
            if problem == nil, ["arm", "input_monitoring"].contains(name) {
                // La cible est-elle encore, à l'instant, une piste de ce template ? Les en-têtes sont relus juste avant le geste.
                let live: [(index: Int, name: String)] = (Logic.mainWindow().map { Logic.trackHeaders($0) } ?? []).compactMap { header in
                    let label = str(header, kAXDescriptionAttribute)
                    return Logic.trackIndex(fromLabel: label).map { (index: $0, name: Logic.trackName(fromLabel: label)) }
                }
                if !templateTrackTargetIsCreated(index: params["track_index"]?.intValue, strip: params["strip"]?.stringValue,
                                                 createdNames: createdNames, liveTracks: live) {
                    problem = "the track list no longer shows a track this template created at that place (or two tracks share its name): \(name) refused"
                }
            }
            if let problem {
                o["steps"] = done
                o["hint"] = "step \(i + 1) refused: \(problem). What was done before it stays in the project"
                return toolTextResult(json(o.merging(["success": false, "verified": false, "error": "template_step_refused"]) { $1 }), isError: true)
            }
            // Le chargement de son est reconstruit ici avec ses deux seuls champs : rien d'autre n'arrive à la commande.
            if name == "instrument" {
                let target = params["track_name"] ?? .string("")
                params = ["name": params["name"] ?? .string(""), "track_name": target]
                // Deux pistes peuvent porter le nom de la piste créée (deux pistes neuves prennent le même son par défaut) : le nom
                // seul est alors refusé par `instrument`. La place rendue par le `new_tracks` de CE template désigne la bonne, à
                // condition que l'en-tête à cette place porte bien ce nom (04/12/2026). Elle vient du moteur, jamais de la fiche.
                if let index = vars["$track"]?.intValue, let wanted = target.stringValue, !wanted.isEmpty,
                   let main = Logic.mainWindow(), trackName(main, index: index) == wanted {
                    params = ["name": params["name"] ?? .string(""), "index": .int(index)]
                }
            }
            if commandsByName[name]?.changes == true { params["confirmed"] = .bool(true) }
            let result = await commandsByName[name]!.run(name, params)
            let r = resultObject(result)
            // Seules les commandes qui CRÉENT une piste alimentent les variables (un autre résultat ne peut pas les forger).
            if result.isError != true, ["new_tracks", "import_midi", "sequence"].contains(name) {
                if let created = r["created"] as? [String], let first = created.first { vars["$created"] = .string(first); createdNames.formUnion(created) }
                // Une création qui ne rend pas la place de sa piste fait oublier la place précédente : `$track` ne désigne
                // jamais une piste plus ancienne que `$created`.
                if let index = (r["created_track_index"] as? NSNumber)?.intValue { vars["$track"] = .int(index) } else { vars["$track"] = nil }
            }
            // Un plug-in posé donne sa tranche et son slot aux étapes suivantes (ses réglages) ; rien d'autre ne les alimente.
            if result.isError != true, name == "insert", let t = (r["track"] as? NSNumber)?.intValue, let sl = (r["slot"] as? NSNumber)?.intValue,
               let live = liveInsert(t, sl), live.strip == (r["strip"] as? String) {
                vars["$strip"] = .int(t); vars["$slot"] = .int(sl); inserted["\(t):\(sl)"] = live
            }
            // Une étape qui peut déplacer les tranches du Mixer fait oublier les poses : `$strip` / `$slot` redeviennent du texte.
            if templateStepsThatMoveStrips.contains(name) { inserted.removeAll(); vars["$strip"] = nil; vars["$slot"] = nil }
            // Une étape qui peut décaler la liste des pistes fait oublier la place de la piste créée : `$track` redevient du texte.
            if templateStepsThatMoveTracks.contains(name) { vars["$track"] = nil }
            // Un son chargé renomme la piste (Logic lui donne le nom du patch) : ce nouveau nom reste « une piste du template ».
            if result.isError != true, name == "instrument", let after = r["track_after"] as? String, !after.isEmpty { createdNames.insert(after) }
            let good = result.isError != true
            // Le résultat d'une étape de LECTURE (audit, liste) est le fruit du template : on le rend.
            if good, commandsByName[name]?.changes == false, ["project_audit", "mixer", "tracks"].contains(name) { lastRead = r }
            var entry: [String: Any] = ["step": i + 1, "command": name, "ok": good, "at": seconds()]
            // Une étape qui échoue dit pourquoi, même facultative (04/12/2026 : « 2 of 3 steps » sans raison ne servait à rien).
            if !good {
                if let e = r["error"] as? String { entry["error"] = e }
                if let h = r["hint"] as? String { entry["hint"] = h }
                if (step["optional"] as? Bool) == true { entry["skipped"] = true }
            }
            done.append(entry)
            if !good {
                // Optionnel : une étape marquée "optional": true peut échouer sans arrêter le template (réglage de confort).
                if (step["optional"] as? Bool) == true { continue }
                o["steps"] = done
                o["failed_step"] = r
                o["hint"] = "step \(i + 1) (\(name)) failed: what was done before it stays in the project; fix the cause and finish by hand, or undo"
                return toolTextResult(json(o.merging(["success": false, "verified": false]) { $1 }), isError: true)
            }
        }
        let total = seconds()
        o["steps"] = done
        o["seconds"] = total
        let applied = done.filter { ($0["ok"] as? Bool) == true }.count
        o["line"] = "\(applied) of \(done.count) steps · \(String(format: "%.1f", total)) s · verified"
        if let lastRead { o["result"] = lastRead }
        return ok(o)
    }

    static func templateCommand(command: String, params: [String: Value]) async -> CallTool.Result {
        let all = templatesOnDisk()
        func listing(_ t: TemplateInfo) -> [String: Any] {
            var o: [String: Any] = ["name": t.slug, "title": t.title]
            if !t.phrase.isEmpty { o["phrase"] = t.phrase }
            if !t.summary.isEmpty { o["summary"] = t.summary }
            if let tempo = t.tempo { o["tempo"] = tempo }
            if let tracks = t.tracks { o["tracks"] = tracks }
            if !t.genre.isEmpty { o["genre"] = t.genre }
            if !t.part.isEmpty { o["part"] = t.part }
            var modes: [String] = []
            if t.project != nil { modes.append("new project") }
            if t.intoMidi != nil { modes.append("into: 'current'") }
            if !t.steps.isEmpty { modes.append("steps in the open project") }
            o["modes"] = modes
            return o
        }
        let wantedName = stringParam(params, "name", "part")
        let wantedGenre = stringParam(params, "genre")
        guard !wantedName.isEmpty else {
            // `genre` seul : la liste de ce genre (son beat, sa chanson, ses blocs).
            let shown = wantedGenre.isEmpty ? all : all.filter { templateKey($0.genre) == templateKey(wantedGenre) }
            return ok(["tool": toolName, "command": "template", "folder": Places.templates.path, "count": shown.count,
                       "templates": shown.map(listing),
                       "note": all.isEmpty ? "no template in this folder yet: a template is a Logic project saved there as <name>.logicx"
                                           : "template {name, confirmed: true} runs one: see modes (a 'new project' template opens a copy of itself and takes tempo?, save_as?, in?, play?; 'steps in the open project' adds to the project that is open)"])
        }
        let openProject = Logic.mainWindow().map { Logic.projectName(of: $0) } ?? ""
        let picked = templatePick(all, wanted: wantedName, genre: wantedGenre, projectName: openProject)
        guard let chosen = picked.chosen else {
            return fail(picked.problem.hasPrefix("no template") ? "template_not_found" : "template_ambiguous", picked.problem)
        }
        guard case .value(true) = strictBoolParam(params, "confirmed") else {
            let what = chosen.project != nil ? "open a copy of this template as a new project"
                : (chosen.steps.isEmpty ? "add this template to the open project" : "run its steps in the open project")
            return ok(["tool": toolName, "command": "template", "preview": listing(chosen),
                       "note": "nothing done: call again with confirmed: true to \(what)"])
        }
        var tempo: Int?
        if params["tempo"] != nil {
            guard let bpm = intParamOrNil(params, "tempo"), (5...990).contains(bpm) else { return fail("invalid_params", "tempo must be a whole number from 5 to 990") }
            tempo = bpm
        }
        let play = boolParamOrNil(params, "play") ?? true
        // Le projet déjà ouvert, s'il a des changements : `unsaved` est le choix de l'utilisateur, donné d'avance.
        let unsaved = stringParam(params, "unsaved").lowercased()
        guard ["", "save", "discard"].contains(unsaved) else { return fail("invalid_params", "unsaved must be 'save' or 'discard'") }

        // Un template d'étapes se joue dans le projet ouvert, quel que soit `into`.
        if !chosen.steps.isEmpty, chosen.project == nil, chosen.intoMidi == nil { return await templateRunSteps(chosen) }
        let into = stringParam(params, "into").lowercased()
        guard ["", "new", "current"].contains(into) else { return fail("invalid_params", "into must be 'current' (add to the open project) or 'new' (default: open as a new project)") }
        // Un bloc (une région et son son, sans projet modèle) ne peut que s'ajouter au projet ouvert : c'est son mode par défaut.
        if into == "current" || (into.isEmpty && chosen.project == nil && chosen.intoMidi != nil) {
            return await templateIntoCurrent(chosen, tempo: tempo, play: play, params: params)
        }
        guard let model = chosen.project else {
            return fail("mode_not_available", "the template '\(chosen.slug)' has no project to open: use into: 'current'")
        }

        // Où poser la copie : jamais par-dessus un projet qui existe.
        let folder = (stringParam(params, "in", default: "~/Music/Logic") as NSString).expandingTildeInPath
        guard folder.hasPrefix("/") else { return fail("invalid_params", "in must be a folder path") }
        var isFolder: ObjCBool = false
        guard FileManager.default.fileExists(atPath: folder, isDirectory: &isFolder), isFolder.boolValue else { return fail("folder_not_found", "no folder at \(folder)") }
        let asked = stringParam(params, "save_as").trimmingCharacters(in: .whitespaces)
        let base = asked.isEmpty ? chosen.title : (asked.hasSuffix(".logicx") ? String(asked.dropLast(7)) : asked)
        guard !base.isEmpty, !base.contains("/"), !base.contains(":") else { return fail("invalid_params", "save_as must be a plain project name") }
        var destination = URL(fileURLWithPath: folder).appendingPathComponent(base + ".logicx")
        if FileManager.default.fileExists(atPath: destination.path) {
            guard asked.isEmpty else { return fail("file_exists", "\(destination.path) already exists: choose another save_as") }
            var n = 2
            while FileManager.default.fileExists(atPath: destination.path), n < 1000 {
                destination = URL(fileURLWithPath: folder).appendingPathComponent("\(base) \(n).logicx"); n += 1
            }
        }
        let started = Date()
        func seconds() -> Double { (Date().timeIntervalSince(started) * 10).rounded() / 10 }
        do { try FileManager.default.copyItem(at: model, to: destination) }
        catch { return fail("copy_failed", "the template could not be copied to \(destination.path): \(error.localizedDescription)") }
        var o: [String: Any] = ["tool": toolName, "command": "template", "template": chosen.slug, "title": chosen.title, "path": destination.path]
        var steps: [String: Any] = ["copied": seconds()]

        let opened = await projectCommand(command: "project", params: ["action": .string("open"), "path": .string(destination.path), "confirmed": .bool(true)])
        steps["opened"] = seconds()
        var answered: String?
        if !unsaved.isEmpty, let app = Logic.app(), let alert = alertWindow(app),
           allTexts(alert).contains(where: { $0.contains("save the changes") }) {
            // La question « Do you want to save the changes… » du projet en cours : la réponse a été donnée d'avance.
            let titles = unsaved == "save" ? ["Save"] : ["Don’t Save", "Don't Save"]
            if pressNamedButton(in: alert, titles) {
                answered = titles[0]
                for _ in 0..<80 {
                    try? await Task.sleep(for: .milliseconds(150))
                    if alertWindow(app) != nil { continue }
                    if let main = Logic.mainWindow(), Logic.projectPath(of: main).map({ Logic.realPath($0) }) == Logic.realPath(destination.path) { break }
                }
                steps["question_answered"] = seconds()
            }
        }
        if let answered { o["previous_project"] = unsaved == "save" ? "saved (\(answered))" : "changes discarded (\(answered))" }
        if (opened.isError == true && answered == nil) || openQuestionPending() {
            // Logic pose une question (projet en cours à fermer ou à enregistrer…) : on la rend telle quelle, sans y répondre.
            var r = resultObject(opened)
            r["command"] = "template"; r["template"] = chosen.slug; r["path"] = destination.path; r["seconds_at"] = steps
            r["hint"] = "Logic asks something before opening the copy: answer with dialog; the project then opens (set the tempo with tempo {bpm} and start with transport {action: 'play'} yourself). Next time give unsaved: 'save' | 'discard' to template: the question about the current project is then answered as you said, in the same call."
            return toolTextResult(json(r), isError: true)
        }
        guard let main = Logic.mainWindow(), Logic.projectPath(of: main).map({ Logic.realPath($0) }) == Logic.realPath(destination.path) else {
            return unverified(o.merging(["seconds_at": steps, "hint": "the copy was handed to Logic but its window does not read as the main window yet: call project {}"]) { $1 })
        }
        var verified = true
        if let tempo {
            let set = await tempoCommand(main: main, params: ["bpm": .int(tempo), "confirmed": .bool(true)])
            steps["tempo_set"] = seconds()
            o["tempo"] = tempo
            if set.isError == true { verified = false; o["tempo_note"] = "the tempo could not be set: call tempo {bpm: \(tempo), confirmed: true}" }
        } else if let own = chosen.tempo { o["tempo"] = own }
        let seen = regionSnapshot()
        o["tracks"] = seen.trackCount
        o["regions"] = seen.regions.count
        let ready = seconds()
        steps["ready"] = ready
        if play {
            let started = await transportCommand(main: main, params: ["action": .string("play")])
            steps["playing"] = seconds()
            o["playing"] = started.isError != true
            if started.isError == true { verified = false }
        }
        o["seconds_at"] = steps
        o["seconds"] = ready
        o["line"] = "\(seen.trackCount) tracks · \(String(format: "%.1f", ready)) s · \(verified ? "verified" : "check")"
        o["next"] = "ask for one change now (make the kick drier, another tempo, mute a part): the project is yours"
        return verified ? ok(o) : unverified(o)
    }

    /// template {name, into: 'current'} : ajoute le template au projet OUVERT. Une région (le fichier MIDI du modèle) est posée
    /// sur une piste neuve, puis le patch est chargé sur cette piste (la région reste : mesuré le 12/11/2026). Deux gestes, tous
    /// deux relus. Le tempo du projet n'est changé que si `tempo` est donné.
    static func templateIntoCurrent(_ chosen: TemplateInfo, tempo: Int?, play: Bool, params: [String: Value]) async -> CallTool.Result {
        guard let midi = chosen.intoMidi else {
            return fail("mode_not_available", "the template '\(chosen.slug)' has no MIDI file for into: 'current': open it as a new project (template {name, confirmed: true})")
        }
        guard Logic.app() != nil, let main = Logic.mainWindow() else {
            return fail("no_project_open", "into: 'current' needs an open project: call template {name, confirmed: true} to open the template as a new project")
        }
        let started = Date()
        func seconds() -> Double { (Date().timeIntervalSince(started) * 10).rounded() / 10 }
        var o: [String: Any] = ["tool": toolName, "command": "template", "template": chosen.slug, "title": chosen.title, "into": "current",
                                "project": Logic.projectName(of: main)]
        var steps: [String: Any] = [:]
        var verified = true
        if let tempo {
            let set = await tempoCommand(main: main, params: ["bpm": .int(tempo), "confirmed": .bool(true)])
            if set.isError == true { return set }
            o["tempo"] = tempo
            steps["tempo_set"] = seconds()
        }
        let bar = intParamOrNil(params, "bar") ?? 1
        guard (1...9999).contains(bar) else { return fail("invalid_params", "bar must be 1..9999") }
        let imported = await controlCommand(command: "import_midi", params: ["path": .string(midi.path), "bar": .int(bar), "confirmed": .bool(true)])
        steps["region_placed"] = seconds()
        let region = resultObject(imported)
        guard imported.isError != true, let trackIndex = (region["created_track_index"] as? NSNumber)?.intValue else {
            var r = region
            r["command"] = "template"; r["template"] = chosen.slug; r["stage"] = "region"
            return toolTextResult(json(r), isError: true)
        }
        o["track_index"] = trackIndex
        o["bar"] = bar
        o["end_bar"] = region["end_bar"] ?? NSNull()
        if let patch = chosen.intoPatch, !patch.isEmpty, let spec = commandsByName["instrument"] {
            // Le son du bloc, s'il est livré avec le template (un dossier <patch>.patch à côté) : posé chez l'utilisateur
            // avant d'être chargé. Jamais d'écrasement ; seulement des fichiers de réglages (voir installTemplatePatch).
            let install = installTemplatePatch(named: patch, from: Places.templates)
            if let problem = install.problem {
                return toolTextResult(json(o.merging(["success": false, "verified": false, "error": "patch_refused", "stage": "patch",
                    "hint": "the region is on track \(trackIndex), but the sound of this template was not installed: \(problem)"]) { $1 }), isError: true)
            }
            if install.installed { o["patch_installed"] = patch; steps["patch_installed"] = seconds() }
            let loaded = await spec.run("instrument", ["name": .string(patch), "index": .int(trackIndex), "confirmed": .bool(true)])
            steps["sound_loaded"] = seconds()
            let sound = resultObject(loaded)
            if loaded.isError == true {
                // La région est posée ; le son ne s'est pas chargé (pack absent, question de Logic…) : on rend ce que Logic a dit.
                var r = sound
                r["command"] = "template"; r["template"] = chosen.slug; r["stage"] = "sound"; r["track_index"] = trackIndex
                r["note"] = "the region is on track \(trackIndex), but its sound was not loaded"
                return toolTextResult(json(r), isError: true)
            }
            o["sound"] = patch
            o["track"] = sound["track_after"] ?? NSNull()
            if (sound["verified"] as? Bool) == false { verified = false }
        }
        let ready = seconds()
        steps["ready"] = ready
        if play, let now = Logic.mainWindow() {
            _ = await gotoBar(now, bar: bar)
            let started = await transportCommand(main: now, params: ["action": .string("play")])
            steps["playing"] = seconds()
            o["playing"] = started.isError != true
        }
        o["seconds_at"] = steps
        o["seconds"] = ready
        o["line"] = "1 track · \(String(format: "%.1f", ready)) s · \(verified ? "verified" : "check")"
        o["next"] = "ask for one change now (make the kick drier, mute a part, another sound): the track is yours"
        return verified ? ok(o) : unverified(o)
    }

    /// Vrai si Logic montre une question (alerte ou feuille) juste après une demande d'ouverture.
    static func openQuestionPending() -> Bool {
        guard let app = Logic.app() else { return false }
        return alertWindow(app) != nil
    }

    static func allTexts(_ root: AXUIElement) -> [String] {
        descendants(root, maxDepth: 6) { str($0, kAXRoleAttribute) == "AXStaticText" }.map { (attr($0, kAXValueAttribute) as? String) ?? "" }
    }

    static func resultObject(_ result: CallTool.Result) -> [String: Any] {
        if case .text(let text, _, _)? = result.content.first, let data = text.data(using: .utf8),
           let o = try? JSONSerialization.jsonObject(with: data) as? [String: Any] { return o }
        return [:]
    }
}
