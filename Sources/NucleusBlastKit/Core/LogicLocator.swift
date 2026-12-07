import AppKit
import ApplicationServices

// Nucleus Blast · où se trouve Logic Pro, et où sont ses tranches, ses emplacements de plug-ins et ses régions.
// Tout est lu par l'Accessibilité de macOS. La forme de l'arbre a été relevée dans Logic Pro 12.3.1 le 11/11/2026 :
//   fenêtre du projet  : AXStandardWindow « <projet> - Tracks »
//   mixer              : AXGroup 'Mixer' > AXLayoutArea 'Mixer' > une AXLayoutItem par tranche (description = son nom)
//   emplacement vide   : AXButton 'audio plug-in' (aide « Audio Effect slot… »)
//   emplacement occupé : AXGroup au nom du plug-in, avec une case 'bypass' et des boutons 'open' et 'list'
//   instrument         : AXGroup 'input', sur la rangée du bouton 'input' des pistes audio
//   région             : AXLayoutItem dont l'aide dit « Region starts at … and ends at … , Audio region… »,
//                        rangée dans une AXLayoutArea « Track N “Nom” »

/// Un emplacement d'effet audio d'une tranche. L'emplacement 0 est le plus haut à l'écran, le premier dans le signal.
struct InsertSlot {
    let index: Int
    /// Nom affiché dans l'emplacement (Logic le tronque sur une tranche étroite : « ValhallaDe »). `nil` s'il est vide.
    let name: String?
    let occupied: Bool
    let element: AXUIElement
}

/// Une région de l'arrangement, telle que Logic la décrit.
struct RegionInfo {
    let name: String
    /// "audio", "midi", ou le premier mot du type donné par Logic, en minuscules ("drummer", "pattern"…).
    let kind: String
    /// Index de la piste, 0 = première piste de la liste.
    let trackIndex: Int
    let startBar: Int
    let endBar: Int
}

enum Logic {
    // MARK: - L'application

    /// Identifiants de Logic Pro : Logic Pro 12 Creator Studio (`com.apple.mobilelogic`) et Logic Pro 13 / édition achetée
    /// (`com.apple.logic10`). `LOGIC_PRO_BUNDLE_ID` passe en PREMIER, mais n'exclut plus les autres : le 15/11/2026, Logic 13 a
    /// été installé alors que la configuration du serveur imposait l'identifiant du 12, et l'outil répondait « Logic ne
    /// tourne pas » devant un Logic ouvert. C'est le Logic qui tourne qui compte.
    static var bundleIdentifiers: [String] {
        var ids = ["com.apple.mobilelogic", "com.apple.logic10"]
        if let forced = ProcessInfo.processInfo.environment["LOGIC_PRO_BUNDLE_ID"], !forced.isEmpty {
            ids.removeAll { $0 == forced }
            ids.insert(forced, at: 0)
        }
        return ids
    }

    /// Vrai pour Logic Pro 13 et suivants (lu dans l'application qui tourne). Sert aux rares endroits où le 13 se comporte
    /// autrement que le 12 (sélection de piste, Browser à la place de la Bibliothèque).
    static var isVersion13OrLater: Bool {
        guard let url = running()?.bundleURL, let v = Bundle(url: url)?.infoDictionary?["CFBundleShortVersionString"] as? String,
              let major = Int(v.split(separator: ".").first ?? "") else { return false }
        return major >= 13
    }

    /// Le Logic qui tourne, s'il y en a un.
    static func running() -> NSRunningApplication? {
        for id in bundleIdentifiers {
            if let found = NSRunningApplication.runningApplications(withBundleIdentifier: id).first(where: { !$0.isTerminated }) {
                return found
            }
        }
        return nil
    }

    /// L'élément d'Accessibilité de l'application, si Logic tourne et répond.
    static func app() -> AXUIElement? {
        guard let process = running() else { return nil }
        let element = AXUIElementCreateApplication(process.processIdentifier)
        // Un Logic qui vient de quitter laisse un élément muet : on vérifie qu'il répond. Un Logic occupé (il vient de
        // finir un geste) peut ne pas répondre sur l'instant : on redemande pendant une demi-seconde avant de conclure.
        for attempt in 0..<5 {
            var role: CFTypeRef?
            let status = AXUIElementCopyAttributeValue(element, kAXRoleAttribute as CFString, &role)
            if status == .success { return element }
            if status == .apiDisabled || status == .invalidUIElement { return nil }
            if attempt < 4 { usleep(120_000) }
        }
        return nil
    }

    /// La fenêtre du projet (« <projet> - Tracks »). À défaut, la fenêtre principale, puis la première fenêtre normale.
    static func mainWindow() -> AXUIElement? {
        guard let app = app() else { return nil }
        var standard: [AXUIElement] = []
        for attempt in 0..<4 {   // même patience : la liste des fenêtres peut revenir vide un instant
            standard = Nucleus.windows(app).filter { Nucleus.str($0, kAXSubroleAttribute) == "AXStandardWindow" }
            if !standard.isEmpty { break }
            if attempt < 3 { usleep(120_000) }
        }
        // Plusieurs projets ouverts : celui dont la fenêtre Tracks est la fenêtre principale de Logic (`project {action:
        // 'switch'}` en change). Sinon la première fenêtre Tracks, puis la fenêtre principale, puis la première fenêtre.
        let main = Nucleus.element(app, kAXMainWindowAttribute)
        if let main, Nucleus.str(main, kAXSubroleAttribute) == "AXStandardWindow", Nucleus.str(main, kAXTitleAttribute).hasSuffix(" - Tracks") {
            return main
        }
        if let tracks = standard.first(where: { Nucleus.str($0, kAXTitleAttribute).hasSuffix(" - Tracks") }) { return tracks }
        // La fenêtre « Choose a Project » n'est jamais un projet (relecture du 11/11/2026 : prise pour lui, elle donnait des
        // menus « grisés » sans explication).
        func isProjectCandidate(_ w: AXUIElement) -> Bool { Nucleus.str(w, "AXIdentifier") != "newProjectDialog" }
        if let main, Nucleus.str(main, kAXSubroleAttribute) == "AXStandardWindow", isProjectCandidate(main) { return main }
        return standard.first(where: isProjectCandidate)
    }

    /// Les fenêtres Tracks de tous les projets ouverts.
    static func projectWindows() -> [AXUIElement] {
        guard let app = app() else { return [] }
        return Nucleus.windows(app).filter {
            Nucleus.str($0, kAXSubroleAttribute) == "AXStandardWindow" && Nucleus.str($0, kAXTitleAttribute).hasSuffix(" - Tracks")
        }
    }

    /// Nom d'un projet lu dans le titre de sa fenêtre : « Mon titre - Tracks » → Mon titre.
    static func projectName(of window: AXUIElement) -> String {
        let title = Nucleus.str(window, kAXTitleAttribute)
        return title.hasSuffix(" - Tracks") ? String(title.dropLast(" - Tracks".count)) : title
    }

    /// Fichier du projet d'une fenêtre (nil tant qu'il n'a jamais été enregistré).
    static func projectPath(of window: AXUIElement) -> String? {
        guard let document = Nucleus.attr(window, kAXDocumentAttribute) as? String, let url = URL(string: document) else { return nil }
        return url.path
    }

    /// Chemin réel d'un fichier, liens symboliques résolus (« /tmp » et « /private/tmp » désignent le même endroit).
    static func realPath(_ path: String) -> String {
        URL(fileURLWithPath: path).resolvingSymlinksInPath().standardizedFileURL.path
    }

    // MARK: - Tranches et emplacements

    /// Nom d'une tranche : sa description (le nom entier), sinon son champ 'name' (que Logic tronque à 30 caractères).
    static func stripName(_ strip: AXUIElement) -> String? {
        let description = Nucleus.str(strip, kAXDescriptionAttribute)
        if !description.isEmpty { return description }
        for child in Nucleus.children(strip)
        where Nucleus.str(child, kAXRoleAttribute) == "AXTextField" && Nucleus.str(child, kAXDescriptionAttribute) == "name" {
            let value = Nucleus.str(child, kAXValueAttribute)
            if !value.isEmpty { return value }
        }
        return nil
    }

    /// Un groupe « plug-in posé » : une case 'bypass' et un bouton 'open'.
    private static func isLoadedSlot(_ element: AXUIElement) -> Bool {
        guard Nucleus.str(element, kAXRoleAttribute) == "AXGroup" else { return false }
        let parts = Nucleus.children(element).map { Nucleus.str($0, kAXDescriptionAttribute) }
        return parts.contains("bypass") && parts.contains("open")
    }

    /// Les emplacements d'effets audio d'une tranche, du haut vers le bas. L'instrument et les effets MIDI n'en font pas partie.
    static func insertSlots(of strip: AXUIElement) -> [InsertSlot] {
        let kids = Nucleus.children(strip)
        func top(_ e: AXUIElement) -> CGFloat { Nucleus.position(e).y }
        func description(_ e: AXUIElement) -> String { Nucleus.str(e, kAXDescriptionAttribute) }
        func help(_ e: AXUIElement) -> String { Nucleus.str(e, kAXHelpAttribute) }

        // La rangée de l'entrée (bouton 'input' d'une piste audio, groupe 'input' d'un instrument) est juste au-dessus
        // des effets audio. Sans elle, on se cale sous l'emplacement d'effet MIDI, puis sous l'instrument qui le suit.
        var floor = -CGFloat.greatestFiniteMagnitude
        if let input = kids.first(where: { description($0) == "input" || help($0).hasPrefix("Instrument slot") || help($0).hasPrefix("Input slot") }) {
            // L'entrée d'une piste audio, ou l'instrument (posé ou non) d'une piste d'instrument.
            floor = top(input)
        } else if let midi = kids.first(where: { help($0).hasPrefix("MIDI Effect slot") || description($0) == "MIDI plug-in" }) {
            floor = top(midi)
            if let instrument = kids.filter({ isLoadedSlot($0) && top($0) > floor }).min(by: { top($0) < top($1) }) {
                floor = top(instrument)
            }
        }

        var found: [(y: CGFloat, name: String?, occupied: Bool, element: AXUIElement)] = []
        for kid in kids where top(kid) > floor + 2 {
            // Les « insert bar » (1 px de haut, entre deux effets posés) ne sont pas des emplacements.
            if description(kid) == "insert bar" || Nucleus.sizeOf(kid).height <= 2 { continue }
            if isLoadedSlot(kid), description(kid) != "input" {
                found.append((top(kid), description(kid), true, kid))
            } else if Nucleus.str(kid, kAXRoleAttribute) == "AXButton",
                      help(kid).hasPrefix("Audio Effect slot") || description(kid) == "audio plug-in" {
                found.append((top(kid), nil, false, kid))
            }
        }
        found.sort { $0.y < $1.y }
        return found.enumerated().map { InsertSlot(index: $0.offset, name: $0.element.name, occupied: $0.element.occupied, element: $0.element.element) }
    }

    /// Ce qu'il faut presser pour ouvrir la fenêtre d'un plug-in posé : son bouton 'open' d'abord, l'emplacement ensuite.
    static func openControls(of slot: AXUIElement) -> [AXUIElement] {
        let open = Nucleus.children(slot).filter {
            Nucleus.str($0, kAXRoleAttribute) == "AXButton" && Nucleus.str($0, kAXDescriptionAttribute) == "open"
        }
        return open + [slot]
    }

    // MARK: - Pistes et régions

    /// Numéro de piste lu dans « Track 12 “Nom” » → 11. `nil` si le texte n'a pas cette forme.
    static func trackIndex(fromLabel label: String) -> Int? {
        guard label.hasPrefix("Track ") else { return nil }
        let digits = label.dropFirst(6).prefix { $0.isNumber }
        guard let number = Int(digits), number >= 1 else { return nil }
        return number - 1
    }

    /// Nom de piste lu dans « Track 12 “Nom”, mute » → Nom.
    static func trackName(fromLabel label: String) -> String {
        guard let open = label.firstIndex(of: "“"), let close = label.lastIndex(of: "”"), open < close else { return label }
        return String(label[label.index(after: open)..<close])
    }

    /// Les en-têtes de piste visibles, dans l'ordre de la liste.
    /// Une grande zone de la fenêtre principale par sa description (« Tracks », « Control Bar », « Mixer »…), lue parmi ses
    /// enfants directs : un seul appel. Sur Logic 13 (15/11/2026), partir de la bonne zone évite de traverser le séquenceur
    /// pas à pas ou les éditeurs (des centaines d'éléments) à chaque lecture.
    static func areas(_ main: AXUIElement, _ description: String) -> [AXUIElement] {
        Nucleus.children(main).filter { Nucleus.str($0, kAXDescriptionAttribute) == description }
    }

    static func trackHeaders(_ main: AXUIElement) -> [AXUIElement] {
        var headers: [AXUIElement] = []
        func walk(_ e: AXUIElement, _ depth: Int) {
            if Nucleus.str(e, kAXRoleAttribute) == "AXLayoutItem", trackIndex(fromLabel: Nucleus.str(e, kAXDescriptionAttribute)) != nil,
               Nucleus.str(e, kAXHelpAttribute).hasPrefix("Track header") {
                headers.append(e)
                return
            }
            guard depth > 0 else { return }
            for c in Nucleus.children(e) { walk(c, depth - 1) }
        }
        let start = areas(main, "Tracks")
        if start.isEmpty { walk(main, 9) } else { for zone in start { walk(zone, 8) } }
        if headers.isEmpty, !start.isEmpty { walk(main, 9) }   // structure inattendue : recherche complète
        return headers.sorted { (trackIndex(fromLabel: Nucleus.str($0, kAXDescriptionAttribute)) ?? 0) < (trackIndex(fromLabel: Nucleus.str($1, kAXDescriptionAttribute)) ?? 0) }
    }

    /// Mesure lue dans un morceau d'aide de région : « 9 bars 153 ticks » → 9 ; « 4 beats 4 divisions » → 1 (Logic tait la mesure 1).
    static func bar(inSpan span: String) -> Int {
        let words = span.split(separator: " ").map(String.init)
        for (i, word) in words.enumerated() where word == "bar" || word == "bars" {
            if i > 0, let n = Int(words[i - 1]) { return n }
        }
        return 1
    }

    /// Lit ce que Logic dit d'une région : nom sans suffixe d'état, type, mesures de début et de fin.
    static func describe(region: AXUIElement, trackIndex: Int) -> RegionInfo {
        let read = parseRegionHelp(Nucleus.str(region, kAXHelpAttribute))
        return RegionInfo(name: Nucleus.regionBaseName(region), kind: read.kind, trackIndex: trackIndex, startBar: read.startBar, endBar: read.endBar)
    }

    /// Le texte d'aide d'une région, tel que Logic l'écrit : « Region starts at 4 beats 4 divisions 226 ticks  and ends at
    /// 9 bars 153 ticks , Audio region. … ». Rend les mesures de début et de fin et le type.
    static func parseRegionHelp(_ help: String) -> (startBar: Int, endBar: Int, kind: String) {
        var start = 1, end = 1
        if let from = help.range(of: "starts at "), let mid = help.range(of: " and ends at ", range: from.upperBound..<help.endIndex) {
            start = bar(inSpan: String(help[from.upperBound..<mid.lowerBound]))
            let rest = help[mid.upperBound...]
            let stop = rest.range(of: " ,")?.lowerBound ?? rest.endIndex
            end = bar(inSpan: String(rest[..<stop]))
        }
        var kind = "region"
        if let comma = help.range(of: " , ") {
            let tail = help[comma.upperBound...].lowercased()
            if tail.hasPrefix("audio") { kind = "audio" }
            else if tail.hasPrefix("midi") { kind = "midi" }
            else if let first = tail.split(separator: " ").first { kind = String(first).trimmingCharacters(in: .punctuationCharacters) }
        }
        return (start, end, kind)
    }

    /// Toutes les régions visibles de l'arrangement, avec la piste qui les porte, et le nombre d'en-têtes de piste.
    static func regions(_ main: AXUIElement) -> (regions: [RegionInfo], trackCount: Int, laneCount: Int) {
        var infos: [RegionInfo] = []
        var lanes = 0
        func isRegion(_ e: AXUIElement) -> Bool {
            Nucleus.str(e, kAXRoleAttribute) == "AXLayoutItem" && Nucleus.str(e, kAXHelpAttribute).localizedCaseInsensitiveContains("region")
        }
        func walk(_ e: AXUIElement, _ depth: Int) {
            if Nucleus.str(e, kAXRoleAttribute) == "AXLayoutArea", let index = trackIndex(fromLabel: Nucleus.str(e, kAXDescriptionAttribute)) {
                lanes += 1
                for kid in Nucleus.children(e) where isRegion(kid) { infos.append(describe(region: kid, trackIndex: index)) }
                return
            }
            guard depth > 0 else { return }
            for c in Nucleus.children(e) { walk(c, depth - 1) }
        }
        let start = areas(main, "Tracks")
        if start.isEmpty { walk(main, 12) } else { for zone in start { walk(zone, 11) } }
        if lanes == 0, !start.isEmpty { walk(main, 12) }   // structure inattendue : recherche complète
        infos.sort { $0.trackIndex != $1.trackIndex ? $0.trackIndex < $1.trackIndex : $0.startBar < $1.startBar }
        return (infos, trackHeaders(main).count, lanes)
    }

    /// Le texte d'aide de chaque région visible, avec sa piste : Logic y écrit le début et la fin au tick près
    /// (« Region starts at 1 bar and ends at 66 bars 2 beats 2 divisions 13 ticks »).
    static func regionHelpTexts(_ main: AXUIElement) -> [(trackIndex: Int, help: String)] {
        var out: [(trackIndex: Int, help: String)] = []
        func walk(_ e: AXUIElement, _ depth: Int) {
            if Nucleus.str(e, kAXRoleAttribute) == "AXLayoutArea", let index = trackIndex(fromLabel: Nucleus.str(e, kAXDescriptionAttribute)) {
                for kid in Nucleus.children(e) where Nucleus.str(kid, kAXRoleAttribute) == "AXLayoutItem" {
                    let help = Nucleus.str(kid, kAXHelpAttribute)
                    if help.localizedCaseInsensitiveContains("region") { out.append((index, help)) }
                }
                return
            }
            guard depth > 0 else { return }
            for c in Nucleus.children(e) { walk(c, depth - 1) }
        }
        let start = areas(main, "Tracks")
        if start.isEmpty { walk(main, 12) } else { for zone in start { walk(zone, 11) } }
        return out
    }
}
