import AppKit
import ApplicationServices
import Foundation
import MCP

/// Logic Pro 13.0 (mesuré le 15/11/2026) : le « Browser » remplace la Bibliothèque et le navigateur
/// de boucles du 12. Mesuré en direct :
///  - zone `AXGroup` « Browser » de la fenêtre principale ; affichée par la case « Library » de la barre de contrôle (aide « Browser ») ;
///  - barre latérale « Sidebar » : cases All, Loops & One-Shots, Instruments, Effects, Plug-in Presets ; bouton Sound Library ;
///  - champ de recherche = `AXTextField` dont l'enfant est le bouton « Search ». PIÈGE : écrire puis AXConfirm crée un filtre
///    « ✦ Sounds like … » (recherche par le sens, 1 000 résultats sans rapport avec le nom), et chaque recherche AJOUTE un filtre
///    aux précédents (six s'étaient empilés pendant les essais). Le bon chemin : écrire le texte, attendre le popover
///    « Suggestions window » (une fenêtre AXPopover de l'application), appuyer sur la cellule « Name Contains "…" » ;
///    le filtre devient un bouton « Removes this filter » au-dessus de la table, « Remove All Active Filters » les vide tous ;
///  - UNE table (`AXTable`) : 4 109 lignes pour les instruments ; chaque ligne porte un bouton « Instrument Patch, Play preview »,
///    le nom du son, un bouton « Add to Favorites », et un élément « Focused » sur le son de la piste sélectionnée ;
///  - cases « Link to selection » et « Replace on selection » cochées : SÉLECTIONNER une ligne (AXSelectedRows de la table)
///    charge le son sur la piste sélectionnée. Essai : « Deep Sub Bass » chargé sur une piste « Studio Grand », lu dans l'inspecteur.
/// Ces parcours ne descendent jamais dans les lignes de la table au-delà de ce qui est lu explicitement (33 000 éléments en tout).
extension Nucleus {
    struct BrowserParts {
        let zone: AXUIElement
        var search: AXUIElement?
        var table: AXUIElement?
        var status: AXUIElement?
        var categories: [String: AXUIElement] = [:]
        var replaceOnSelection: AXUIElement?
        var removeAllFilters: AXUIElement?
        /// Le bouton « More » (…) sous la table et le groupe qui le porte, où s'ouvre son menu (« Save Patch for Selected Track… »).
        var more: AXUIElement?
        var localMenuBar: AXUIElement?
        /// Les filtres actifs, dans l'ordre affiché : leur texte et le bouton qui retire chacun.
        var filters: [(text: String, button: AXUIElement)] = []
    }

    static func browser13Zone(_ main: AXUIElement) -> AXUIElement? { Logic.areas(main, "Browser").first }

    /// Les pièces du Browser, sans entrer dans la table.
    static func browser13Parts(_ zone: AXUIElement) -> BrowserParts {
        var parts = BrowserParts(zone: zone)
        func walk(_ e: AXUIElement, _ depth: Int) {
            let role = str(e, kAXRoleAttribute)
            if role == "AXTable" { if parts.table == nil { parts.table = e }; return }
            if role == "AXTextField", parts.search == nil, children(e).contains(where: { str($0, kAXDescriptionAttribute) == "Search" }) { parts.search = e }
            if role == "AXStaticText", str(e, kAXValueAttribute).hasPrefix("Sorted by") { parts.status = e }
            if role == "AXGroup", str(e, "AXIdentifier") == "soundLibrary/LocalMenuBar" { parts.localMenuBar = e }
            if role == "AXButton" {
                if str(e, kAXDescriptionAttribute) == "More" { parts.more = e }
                if str(e, kAXDescriptionAttribute) == "Remove All Active Filters" { parts.removeAllFilters = e }
                if str(e, kAXHelpAttribute) == "Removes this filter" { parts.filters.append((str(e, kAXDescriptionAttribute), e)) }
            }
            if role == "AXCheckBox" {
                let d = str(e, kAXDescriptionAttribute)
                if ["All", "Loops & One-Shots", "Instruments", "Effects", "Plug-in Presets"].contains(d) { parts.categories[d] = e }
                if d == "Replace on selection" { parts.replaceOnSelection = e }
            }
            guard depth < 10 else { return }
            for c in children(e) { walk(c, depth + 1) }
        }
        walk(zone, 0)
        return parts
    }

    /// Le nom d'une ligne de la table du Browser, sa nature (« Instrument Patch »…) et si c'est le son de la piste sélectionnée.
    static func browser13Row(_ row: AXUIElement) -> (name: String, kind: String, focused: Bool) {
        var name = "", kind = "", focused = false
        for cell in children(row) {
            for e in [cell] + children(cell) {
                let d = str(e, kAXDescriptionAttribute)
                if d == "Focused" { focused = true }
                if kind.isEmpty, d.hasSuffix("Play preview") { kind = d.replacingOccurrences(of: ", Play preview", with: "") }
                if name.isEmpty, ["AXStaticText", "AXTextField"].contains(str(e, kAXRoleAttribute)) {
                    let v = str(e, kAXValueAttribute)
                    if !v.isEmpty { name = v }
                }
            }
        }
        return (name, kind, focused)
    }

    /// Affiche le Browser s'il est masqué. Rend la zone, et vrai si c'est cet appel qui l'a ouvert.
    static func showBrowser13(_ main: AXUIElement) async -> (zone: AXUIElement?, openedByUs: Bool) {
        if let zone = browser13Zone(main) { return (zone, false) }
        guard let button = controlBar(main, "Library", roles: ["AXCheckBox"]) ?? controlBar(main, "Browser", roles: ["AXCheckBox"]) else { return (nil, false) }
        press(button)
        for _ in 0..<25 {
            try? await Task.sleep(for: .milliseconds(100))
            if let zone = browser13Zone(main) { return (zone, true) }
        }
        return (nil, true)
    }

    static func hideBrowser13(_ main: AXUIElement) {
        if browser13Zone(main) != nil, let button = controlBar(main, "Library", roles: ["AXCheckBox"]) ?? controlBar(main, "Browser", roles: ["AXCheckBox"]) { press(button) }
    }

    /// Le nom d'une ligne lu directement dans sa 2e cellule (un appel par niveau) : 1 000 lignes en environ 4 s, contre 30 s
    /// en lisant toutes les cellules (mesuré le 15/11/2026).
    static func browser13QuickName(_ row: AXUIElement) -> String {
        let cells = children(row)
        guard cells.count > 1 else { return "" }
        for e in children(cells[1]) { if let v = attr(e, kAXValueAttribute) as? String, !v.isEmpty { return v } }
        return ""
    }

    /// La « signature » de la table : ses trois premiers noms et le texte d'état. Sert à savoir quand elle a fini de changer.
    static func browser13Signature(_ parts: BrowserParts) -> String {
        let rows = (parts.table.flatMap { attr($0, kAXRowsAttribute) as? [AXUIElement] }) ?? []
        return (parts.status.map { str($0, kAXValueAttribute) } ?? "") + "|" + rows.prefix(4).map(browser13QuickName).joined(separator: "|")
    }

    /// Le texte visible d'un élément et de ses descendants proches (lignes du popover de suggestions).
    static func browser13Texts(_ e: AXUIElement, _ depth: Int = 0) -> String {
        var t = str(e, kAXValueAttribute) + str(e, kAXDescriptionAttribute) + str(e, kAXTitleAttribute)
        if depth < 3 { for c in children(e) { t += browser13Texts(c, depth + 1) } }
        return t
    }

    /// La cellule « Name Contains "…" » du popover « Suggestions window » (une fenêtre AXPopover de l'application, pas un
    /// enfant de la fenêtre principale ; mesuré le 15/11/2026).
    static func browser13NameSuggestion(_ app: AXUIElement) -> AXUIElement? {
        for popover in children(app) where str(popover, kAXRoleAttribute) == "AXPopover" {
            var table: AXUIElement?
            func find(_ e: AXUIElement, _ depth: Int) {
                if table != nil { return }
                if str(e, kAXRoleAttribute) == "AXTable" { table = e; return }
                if depth < 4 { for c in children(e) { find(c, depth + 1) } }
            }
            find(popover, 0)
            for row in (table.flatMap { attr($0, kAXRowsAttribute) as? [AXUIElement] }) ?? []
            where browser13Texts(row).hasPrefix("Name Contains") {
                return children(row).first
            }
        }
        return nil
    }

    /// Pose un filtre PAR NOM sur la table : écrit le texte, puis appuie sur la suggestion « Name Contains ». Rend vrai quand le
    /// filtre est affiché et que la table a fini de changer (elle se met à jour avec un temps de retard : une lecture trop rapide
    /// rendait les résultats précédents). Ne jamais confirmer le champ directement : cela pose un filtre « par le sens ».
    static func browser13NameFilter(app: AXUIElement, zone: AXUIElement, _ text: String) async -> Bool {
        let start = browser13Parts(zone)
        guard let field = start.search else { return false }
        let before = browser13Signature(start)
        _ = AXUIElementSetAttributeValue(field, kAXFocusedAttribute as CFString, kCFBooleanTrue)
        _ = AXUIElementSetAttributeValue(field, kAXValueAttribute as CFString, "" as CFString)
        try? await Task.sleep(for: .milliseconds(150))
        _ = AXUIElementSetAttributeValue(field, kAXValueAttribute as CFString, text as CFString)
        var suggestion: AXUIElement?
        for _ in 0..<30 {
            try? await Task.sleep(for: .milliseconds(100))
            suggestion = browser13NameSuggestion(app)
            if suggestion != nil { break }
        }
        guard let suggestion else {
            _ = AXUIElementSetAttributeValue(field, kAXValueAttribute as CFString, "" as CFString)
            return false
        }
        _ = AXUIElementPerformAction(suggestion, kAXPressAction as CFString)   // rend -25205 alors que l'appui est bien pris (mesuré)
        var last = ""
        var stable = 0
        for _ in 0..<40 {
            try? await Task.sleep(for: .milliseconds(150))
            let parts = browser13Parts(zone)
            guard parts.filters.contains(where: { $0.text == text }) else { continue }
            let now = browser13Signature(parts)
            if now != before, now == last { stable += 1; if stable >= 2 { return true } } else { stable = 0 }
            last = now
        }
        return browser13Parts(zone).filters.contains { $0.text == text }
    }

    /// Retire le filtre posé par l'outil (son bouton « Removes this filter »), sans toucher aux autres.
    static func browser13RemoveFilter(zone: AXUIElement, _ text: String) async {
        guard let button = browser13Parts(zone).filters.first(where: { $0.text == text })?.button else { return }
        press(button)
        try? await Task.sleep(for: .milliseconds(300))
    }

    /// Attend que le filtre `text` soit affiché au-dessus de la table et que celle-ci ait fini de changer depuis `before`.
    static func browser13WaitFilter(zone: AXUIElement, _ text: String, before: String) async -> Bool {
        var last = ""
        var stable = 0
        for _ in 0..<40 {
            try? await Task.sleep(for: .milliseconds(150))
            let parts = browser13Parts(zone)
            guard parts.filters.contains(where: { $0.text == text }) else { continue }
            let now = browser13Signature(parts)
            if now != before, now == last { stable += 1; if stable >= 2 { return true } } else { stable = 0 }
            last = now
        }
        return browser13Parts(zone).filters.contains { $0.text == text }
    }

    /// Le nombre de sons annoncé sous la table (« Sorted by: Relevance, 4 109 Items »), ou nil.
    static func browser13Count(_ parts: BrowserParts) -> Int? {
        guard let status = parts.status.map({ str($0, kAXValueAttribute) }), let tail = status.split(separator: ",").last else { return nil }
        return Int(tail.filter(\.isNumber))
    }

    /// Les noms de la table, dans l'ordre affiché (la première ligne est vide : elle est sautée).
    static func browser13Names(_ zone: AXUIElement, limit: Int) -> [String] {
        let rows = (browser13Parts(zone).table.flatMap { attr($0, kAXRowsAttribute) as? [AXUIElement] }) ?? []
        var names: [String] = []
        for row in rows where names.count < limit {
            let n = browser13QuickName(row)
            if !n.isEmpty { names.append(n) }
        }
        return names
    }

    // MARK: - Séance commune à instrument et library

    /// Les groupes d'étiquettes du panneau « All Filters » (relevés le 15/11/2026).
    static let browser13GroupNames = ["Type", "Instruments", "Properties", "Genre", "Descriptors", "Sound Packs", "Effects", "Instrument Plug-ins"]

    struct Browser13Session {
        let zone: AXUIElement
        let openedByUs: Bool
        /// La catégorie cochée au départ (« Instruments », « Effects »…), rendue à la fin ; nil si aucune des cinq ne l'était.
        let originalCategory: String?
        let removedFilters: [String]
        /// L'élément qui avait le focus clavier avant la commande. Écrire dans le champ de recherche lui donne le focus : sans
        /// le rendre, les frappes de l'utilisateur partaient dans ce champ et Logic désactivait Edit > Undo (mesuré le 15/11/2026).
        let focusBefore: AXUIElement?
    }

    /// Prépare le Browser : affiché, catégorie « Instruments », aucun filtre. Les filtres déjà posés se combineraient avec ceux de
    /// la commande et pourraient cacher un son : ils sont retirés et nommés dans la réponse (un filtre « par le sens » ne se
    /// distingue pas d'un filtre par nom, on ne peut pas les reposer à l'identique).
    /// `clearFilters: false` (lecture seule de `library {}`) : les filtres de l'utilisateur restent, la réponse les nomme
    /// (relecture du 15/11/2026 : une simple lecture, check.py compris, ne doit pas effacer ses filtres).
    static func beginBrowser13(main: AXUIElement, needReplaceOnSelection: Bool, clearFilters: Bool = true) async -> (session: Browser13Session?, failure: CallTool.Result?) {
        let focusBefore = Logic.app().flatMap { element($0, kAXFocusedUIElementAttribute) }
        let shown = await showBrowser13(main)
        guard let zone = shown.zone else { return (nil, fail("library_unavailable", "the Logic 13 Browser could not be shown (control bar button Library / Browser)")) }
        var parts = browser13Parts(zone)
        // Juste ouvert, le Browser n'a pas encore son champ ni sa liste (mesuré le 15/11/2026 dans un projet neuf) : on attend.
        for _ in 0..<30 where parts.search == nil || parts.table == nil {
            try? await Task.sleep(for: .milliseconds(100))
            parts = browser13Parts(zone)
        }
        guard parts.search != nil, parts.table != nil else {
            if shown.openedByUs { hideBrowser13(main) }
            return (nil, fail("library_unavailable", "the Browser search field or its result table was not found"))
        }
        if needReplaceOnSelection, let box = parts.replaceOnSelection, str(box, kAXValueAttribute) != "1" {
            if shown.openedByUs { hideBrowser13(main) }
            return (nil, fail("browser_setting", "the Browser's 'Replace on selection' is off: choosing a sound would not load it on the track. Turn it on in the Browser (it is the user's setting, left as it is)"))
        }
        // Les sons d'instrument : catégorie « Instruments » (une boucle peut porter le même nom qu'un patch).
        let originalCategory = parts.categories.first { str($0.value, kAXValueAttribute) == "1" }?.key
        if let instruments = parts.categories["Instruments"], str(instruments, kAXValueAttribute) != "1" {
            press(instruments)
            try? await Task.sleep(for: .milliseconds(400))
            parts = browser13Parts(zone)
        }
        let removed = clearFilters ? parts.filters.map(\.text) : []
        if !removed.isEmpty, let clear = parts.removeAllFilters {
            press(clear)
            try? await Task.sleep(for: .milliseconds(600))
        }
        return (Browser13Session(zone: zone, openedByUs: shown.openedByUs, originalCategory: originalCategory, removedFilters: removed, focusBefore: focusBefore), nil)
    }

    /// Remet le Browser comme avant la commande : ses filtres retirés, la catégorie rendue, masqué s'il l'était.
    static func endBrowser13(main: AXUIElement, _ session: Browser13Session, ourFilters: [String]) async {
        for text in ourFilters.reversed() { await browser13RemoveFilter(zone: session.zone, text) }
        if let original = session.originalCategory, let box = browser13Parts(session.zone).categories[original], str(box, kAXValueAttribute) != "1" {
            press(box)
            try? await Task.sleep(for: .milliseconds(300))
        }
        if session.openedByUs {
            hideBrowser13(main)   // masquer rend le focus à la zone Tracks ; rien d'autre à faire (un appui de plus le rouvrirait)
            return
        }
        await restoreFocus13(main: main, session)
    }

    /// Le focus clavier, s'il est DANS le Browser (champ de recherche, tableau, ligne…), sinon nil.
    static func browser13FocusedInside() -> AXUIElement? {
        guard let app = Logic.app(), let now = element(app, kAXFocusedUIElementAttribute) else { return nil }
        var node: AXUIElement? = parent(now)
        for _ in 0..<10 {
            guard let current = node else { break }
            if str(current, kAXRoleAttribute) == "AXGroup", str(current, kAXDescriptionAttribute) == "Browser" { return now }
            node = parent(current)
        }
        return nil
    }

    /// Sort le focus clavier du CHAMP DE RECHERCHE du Browser quand la commande l'y a laissé (écrire dans le champ lui donne le
    /// focus) : les frappes de l'utilisateur y partaient et Logic grisait Edit > Undo. Mesuré le 15/11/2026 : AXFocused écrit sur
    /// un en-tête de piste, la zone Tracks ou la fenêtre est accepté sans effet, Échap envoyé à Logic derrière non plus ; masquer
    /// puis réafficher le Browser sort le focus du champ (il va au tableau ou au groupe « Browser »).
    /// Relecture du 15/11/2026 : PAS de clic sur l'en-tête de piste pour rendre le focus à la zone Tracks : dans Logic, ce clic
    /// sélectionne aussi toutes les régions de la piste (réglage par défaut), et un « Delete » de l'utilisateur les effacerait.
    /// Un focus laissé au tableau est ce que fait Logic quand on choisit un son à la main (ses flèches parcourent alors les sons).
    static func restoreFocus13(main: AXUIElement, _ session: Browser13Session) async {
        guard let now = browser13FocusedInside(), str(now, kAXRoleAttribute) == "AXTextField" else { return }
        if let before = session.focusBefore, CFEqual(before, now) { return }   // l'utilisateur était lui-même dans le champ
        guard browser13Zone(main) != nil,
              let button = controlBar(main, "Library", roles: ["AXCheckBox"]) ?? controlBar(main, "Browser", roles: ["AXCheckBox"]) else { return }
        press(button)
        for _ in 0..<10 { try? await Task.sleep(for: .milliseconds(80)); if browser13Zone(main) == nil { break } }
        guard browser13Zone(main) == nil else { return }
        press(button)
        for _ in 0..<15 { try? await Task.sleep(for: .milliseconds(80)); if browser13Zone(main) != nil { break } }
    }

    // MARK: - Étiquettes (panneau « All Filters »)

    static func browser13FilterToggle(_ zone: AXUIElement) -> AXUIElement? {
        descendant(zone, maxDepth: 5, where: { str($0, kAXRoleAttribute) == "AXCheckBox" && str($0, kAXDescriptionAttribute) == "Display all filters" })
    }

    static func browser13FilterGroups(_ toggle: AXUIElement) -> [AXUIElement] {
        guard let popover = descendant(toggle, maxDepth: 2, where: { str($0, kAXRoleAttribute) == "AXPopover" }),
              let area = descendant(popover, maxDepth: 3, where: { str($0, kAXRoleAttribute) == "AXScrollArea" }) else { return [] }
        return children(area).filter { str($0, kAXRoleAttribute) == "AXGroup" }
    }

    static func browser13GroupTags(_ group: AXUIElement) -> [(name: String, button: AXUIElement)] {
        children(group).filter { str($0, kAXRoleAttribute) == "AXButton" }.map { (str($0, kAXDescriptionAttribute), $0) }.filter { !$0.name.isEmpty }
    }

    /// Parcourt les étiquettes du panneau « All Filters ». Un groupe replié n'en montre qu'une partie (Genre : 12 sur 54) :
    /// il est déplié le temps de la lecture puis replié. Avec `wanted`, s'arrête à cette étiquette et appuie dessus (dans `group`
    /// si donné). Le panneau est refermé à la fin s'il était fermé. Rend les étiquettes lues et si l'appui a eu lieu.
    static func browser13Tags(_ zone: AXUIElement, wanted: String? = nil, group wantedGroup: String? = nil) async -> (groups: [(group: String, tags: [String])], pressed: String?) {
        guard let toggle = browser13FilterToggle(zone) else { return ([], nil) }
        let wasOpen = str(toggle, kAXValueAttribute) == "1"
        if !wasOpen {
            press(toggle)
            for _ in 0..<15 { try? await Task.sleep(for: .milliseconds(100)); if !browser13FilterGroups(toggle).isEmpty { break } }
        }
        func group(_ name: String) -> AXUIElement? { browser13FilterGroups(toggle).first { str($0, kAXDescriptionAttribute) == name } }
        func triangle(_ g: AXUIElement) -> AXUIElement? { children(g).first { str($0, kAXRoleAttribute) == "AXDisclosureTriangle" } }
        func match(_ tags: [(name: String, button: AXUIElement)]) -> (name: String, button: AXUIElement)? {
            guard let wanted else { return nil }
            return tags.first { $0.name.caseInsensitiveCompare(wanted) == .orderedSame }
        }
        var read: [(group: String, tags: [String])] = []
        var pressed: String? = nil   // l'étiquette pressée, écrite comme Logic l'affiche (« bass » demandé → « Bass »)
        let names = browser13FilterGroups(toggle).map { str($0, kAXDescriptionAttribute) }
            .filter { wantedGroup == nil || $0.caseInsensitiveCompare(wantedGroup!) == .orderedSame }
        // D'abord ce qui se voit sans rien déplier.
        if wanted != nil {
            for name in names where pressed == nil {
                if let g = group(name), let hit = match(browser13GroupTags(g)) { press(hit.button); pressed = hit.name }
            }
        }
        for name in names where pressed == nil {
            guard let g = group(name) else { continue }
            var tags = browser13GroupTags(g)
            var expanded = false
            if let tri = triangle(g), str(tri, kAXValueAttribute) != "1" {
                press(tri)
                expanded = true
                try? await Task.sleep(for: .milliseconds(350))
                if let again = group(name) { tags = browser13GroupTags(again) }
            }
            read.append((name, tags.map(\.name)))
            if let hit = match(tags) { press(hit.button); pressed = hit.name; try? await Task.sleep(for: .milliseconds(300)) }
            if expanded, let again = group(name), let tri = triangle(again), str(tri, kAXValueAttribute) == "1" {
                press(tri)
                try? await Task.sleep(for: .milliseconds(150))
            }
        }
        if !wasOpen, str(toggle, kAXValueAttribute) == "1" {
            if let popover = descendant(toggle, maxDepth: 2, where: { str($0, kAXRoleAttribute) == "AXPopover" }),
               let close = descendant(popover, maxDepth: 3, where: { str($0, kAXRoleAttribute) == "AXButton" && str($0, kAXDescriptionAttribute) == "Close" }) {
                press(close)
            } else {
                press(toggle)
            }
            try? await Task.sleep(for: .milliseconds(250))
        }
        return (read, pressed)
    }

    /// Pose un filtre-étiquette (« Bass », « House »…) et attend la table. Rend le texte du filtre tel que Logic l'affiche
    /// (c'est lui qu'on attend, qu'on retire, qu'on rend), ou nil. Relecture du 15/11/2026 : « bass » pressait « Bass » puis
    /// attendait un filtre « bass » qui n'apparaissait jamais, et le filtre restait posé.
    static func browser13ApplyTag(_ zone: AXUIElement, _ tag: String, group: String?) async -> String? {
        let before = browser13Signature(browser13Parts(zone))
        guard let shown = await browser13Tags(zone, wanted: tag, group: group).pressed else { return nil }
        if await browser13WaitFilter(zone: zone, shown, before: before) { return shown }
        // Pressé mais pas relu : on le retire s'il est là, pour ne pas le laisser derrière nous.
        await browser13RemoveFilter(zone: zone, shown)
        return nil
    }

    // MARK: - Choisir un son

    /// La ligne dont le nom est exactement `name` parmi la table filtrée (un son d'instrument, pas une boucle).
    static func browser13ExactRow(_ zone: AXUIElement, _ name: String) -> (row: AXUIElement?, seen: [String]) {
        let rows = (browser13Parts(zone).table.flatMap { attr($0, kAXRowsAttribute) as? [AXUIElement] }) ?? []
        var seen: [String] = []
        for row in rows {
            let quick = browser13QuickName(row)
            if quick.isEmpty { continue }
            if seen.count < 25 { seen.append(quick) }
            guard quick.caseInsensitiveCompare(name) == .orderedSame else { continue }
            let info = browser13Row(row)   // lecture complète seulement pour le candidat : nature du son
            if info.kind.isEmpty || info.kind.contains("Patch") { return (row, seen) }
        }
        return (nil, seen)
    }

    /// Des noms proches quand rien ne porte `name` : recherches sur ses mots, du plus long au plus court (trois au plus) ;
    /// « Funky Lo-Fi » : « Funky » ne rend rien, « Lo-Fi » rend 52 sons (mesuré le 15/11/2026). Chaque filtre posé est retiré.
    static func browser13CloseNames(app: AXUIElement, zone: AXUIElement, _ name: String) async -> [String] {
        let words = name.split(separator: " ").map(String.init).filter { $0.count >= 3 && $0.caseInsensitiveCompare(name) != .orderedSame }
        for word in words.sorted(by: { $0.count > $1.count }).prefix(3) {
            guard await browser13NameFilter(app: app, zone: zone, word) else { continue }
            let near = browser13Names(zone, limit: 25)
            await browser13RemoveFilter(zone: zone, word)
            if !near.isEmpty { return near }
        }
        return []
    }

    /// Sélectionne la ligne `name` (avec « Replace on selection », cela charge le son sur la piste sélectionnée) puis relit la
    /// marque « Focused ». La ligne est relue FRAÎCHE à chaque contrôle : la table se redessine peu après un filtre (patches de
    /// l'utilisateur surtout), et une ligne gardée de la lecture précédente ne répondait plus (15/11/2026 : « NB Essai L13 Patch »
    /// choisi deux fois sans effet, chargé du premier coup avec une ligne relue). Une seule nouvelle sélection après 1,5 s.
    /// Une question de Logic (pack de sons manquant…) est rendue telle quelle, jamais répondue.
    static func browser13Choose(app: AXUIElement, zone: AXUIElement, name: String, command: String) async -> (focused: Bool, report: CallTool.Result?) {
        func select() -> Bool {
            guard let table = browser13Parts(zone).table, let row = browser13ExactRow(zone, name).row else { return false }
            return AXUIElementSetAttributeValue(table, kAXSelectedRowsAttribute as CFString, [row] as CFArray) == .success
        }
        guard select() else { return (false, nil) }
        for i in 0..<70 {
            try? await Task.sleep(for: .milliseconds(100))
            if let report = alertReport(app, stage: "after_sound_chosen", command: command, extra: ["requested": name]) { return (false, report) }
            if let row = browser13ExactRow(zone, name).row, browser13Row(row).focused { return (true, nil) }
            if i == 15 { _ = select() }
        }
        return (false, nil)
    }

    // MARK: - instrument

    /// instrument sur Logic 13 : la piste est déjà sélectionnée, seule (contrôlé par l'appelant). Filtre par nom parmi les sons
    /// d'instrument, sélection de la ligne exacte, puis relecture : la ligne choisie porte la marque « Focused ».
    static func instrumentBrowser13(app: AXUIElement, main: AXUIElement, name: String, trackBefore: String,
                                    selectedTrackNames: () -> [String]) async -> CallTool.Result {
        let begun = await beginBrowser13(main: main, needReplaceOnSelection: true)
        guard let session = begun.session else { return begun.failure ?? fail("library_unavailable", "the Logic 13 Browser could not be prepared") }
        let zone = session.zone
        guard await browser13NameFilter(app: app, zone: zone, name) else {
            await endBrowser13(main: main, session, ourFilters: [])
            return fail("library_unavailable", "the Logic 13 Browser did not offer its 'Name Contains' search for '\(name)'")
        }
        var found = browser13ExactRow(zone, name)
        var category = "Instruments"
        if found.row == nil {
            // Un patch AUDIO (« Natural Vocal », « Audio Patch ») n'est pas dans « Instruments » mais dans « Effects »
            // (mesuré le 15/11/2026 avec le template vocal-setup).
            await browser13RemoveFilter(zone: zone, name)
            if let effects = browser13Parts(zone).categories["Effects"] {
                press(effects)
                try? await Task.sleep(for: .milliseconds(400))
                if await browser13NameFilter(app: app, zone: zone, name) {
                    let again = browser13ExactRow(zone, name)
                    if again.row != nil { found = again; category = "Effects" } else { await browser13RemoveFilter(zone: zone, name) }
                }
                if category != "Effects", let instruments = browser13Parts(zone).categories["Instruments"] {
                    press(instruments)
                    try? await Task.sleep(for: .milliseconds(400))
                }
            }
        }
        guard found.row != nil else {
            let near = found.seen.isEmpty ? await browser13CloseNames(app: app, zone: zone, name) : found.seen
            await endBrowser13(main: main, session, ourFilters: [])
            let cleared = session.removedFilters.isEmpty ? "" : " (Browser filters removed before searching: " + session.removedFilters.joined(separator: ", ") + ")"
            return fail("patch_not_found", "no instrument sound named '\(name)' in the Logic 13 Browser. Closest results: " + near.joined(separator: ", ") + cleared)
        }
        // Le son voulu est DÉJÀ la sélection du Browser (il vient d'être chargé sur une autre piste) : Logic 13 ignore alors
        // qu'on le choisisse de nouveau, même après avoir vidé la sélection (mesuré le 04/12/2026 : « piano setup » deux fois de
        // suite, le deuxième piano restait sur le son par défaut). Un aller-retour de catégorie (Instruments → Effects →
        // Instruments) lui fait oublier ce choix ; le filtre par nom est retiré puis reposé. Rien n'est chargé pendant ce détour.
        var detour = false
        if let row = browser13ExactRow(zone, name).row, (attr(row, kAXSelectedAttribute) as? Bool) == true, !browser13Row(row).focused {
            let other = category == "Instruments" ? "Effects" : "Instruments"
            await browser13RemoveFilter(zone: zone, name)
            if let box = browser13Parts(zone).categories[other] { press(box); try? await Task.sleep(for: .milliseconds(400)) }
            if let back = browser13Parts(zone).categories[category] { press(back); try? await Task.sleep(for: .milliseconds(400)) }
            guard await browser13NameFilter(app: app, zone: zone, name), browser13ExactRow(zone, name).row != nil else {
                await endBrowser13(main: main, session, ourFilters: [])
                return fail("library_unavailable", "'\(name)' was already the Browser's selection; after switching category to make Logic forget it, the sound could not be found again: nothing loaded")
            }
            detour = true
        }
        let chosen = await browser13Choose(app: app, zone: zone, name: name, command: "instrument")
        if let report = chosen.report { return report }   // question de Logic ouverte : rendue telle quelle, on ne touche plus à rien
        let trackAfter = selectedTrackNames().first ?? ""
        await endBrowser13(main: main, session, ourFilters: [name])
        var o: [String: Any] = ["tool": toolName, "command": "instrument", "requested": name, "exact_matches": 1, "browser_category": category,
                                "track_before": trackBefore, "track_after": trackAfter, "logic": "13 (Browser)",
                                "verify_source": "browser_row_marked_focused"]
        if !session.removedFilters.isEmpty { o["browser_filters_removed"] = session.removedFilters }
        if detour { o["browser_note"] = "this sound was already the Browser's selection: a category round trip made Logic take it again" }
        return chosen.focused ? ok(o) : unverified(o.merging(["hint": "the sound was chosen in the Browser but its row did not read back as the track's sound"]) { $1 })
    }

    // MARK: - library

    /// library sur Logic 13 : pas de dossiers comme dans la Bibliothèque du 12, des ÉTIQUETTES (Instruments : Bass, Piano… ;
    /// Genre : House, Techno… ; Sound Packs…). Un chemin se lit donc ainsi : des étiquettes (précédées au besoin du nom de leur
    /// groupe, « Genre/House »), puis, en dernier, soit une étiquette (on liste les sons), soit le nom d'un son (on dit s'il existe,
    /// on le charge avec load: true et confirmed: true). Un segment qui n'est ni l'un ni l'autre (chemin du 12, « Synthesizer »)
    /// est ignoré et signalé. Tout filtre posé est retiré à la fin.
    static func library13Command(app: AXUIElement, main: AXUIElement, params: [String: Value], segments: [String],
                                 wantsLoad: Bool, scanMode: String?) async -> CallTool.Result {
        let readOnly = segments.isEmpty && scanMode == nil
        let begun = await beginBrowser13(main: main, needReplaceOnSelection: wantsLoad, clearFilters: !readOnly)
        guard let session = begun.session else { return begun.failure ?? fail("library_unavailable", "the Logic 13 Browser could not be prepared") }
        let zone = session.zone
        var ours: [String] = []
        var o: [String: Any] = ["tool": toolName, "command": "library", "logic": "13 (Browser)"]
        if !session.removedFilters.isEmpty { o["browser_filters_removed"] = session.removedFilters }
        if session.openedByUs { o["panel_note"] = "the Browser was hidden: it was shown for this call and hidden again" }
        func finish(_ result: CallTool.Result) async -> CallTool.Result {
            await endBrowser13(main: main, session, ourFilters: ours)
            return result
        }
        let limit = min(max(intParamOrNil(params, "limit") ?? 200, 1), 20000)

        // Inventaire : tous les noms, et l'arbre par étiquette du groupe « Instruments ».
        if let scanMode {
            var result = await library13Scan(zone: zone, limit: intParamOrNil(params, "limit") == nil ? 5000 : limit, params: params)
            if scanMode == "both" { result["disk"] = libraryDiskScan(params: params) }
            if boolParamOrNil(params, "save") == true { result["saved_to"] = saveLibraryInventory(result, name: "library-panel.json") ?? NSNull() }
            return await finish(ok(o.merging(result) { $1 }.merging(["scan": scanMode]) { $1 }))
        }

        // Lecture simple : le nombre de sons, les premiers, et les étiquettes disponibles.
        if segments.isEmpty {
            let groups = await browser13Tags(zone).groups
            let parts = browser13Parts(zone)
            return await finish(ok(o.merging([
                "category": "Instruments", "items": browser13Count(parts) ?? NSNull(), "first": browser13Names(zone, limit: min(limit, 50)),
                "active_filters": parts.filters.map(\.text),   // ceux de l'utilisateur, laissés en place : items et first sont filtrés par eux
                "tags": groups.map { ["group": $0.group, "tags": $0.tags] as [String: Any] },
                "note": "read only. Logic 13 files sounds by tags, not folders: library {path: 'Bass'} or {path: 'Genre/House'} lists the sounds with that tag (several tags combine: 'Bass/House'); a last segment that is a sound name tells whether it exists, and with load: true, confirmed: true loads it on the selected track",
            ]) { $1 }))
        }

        // Chemin : étiquettes, puis une étiquette ou un nom.
        o["requested"] = segments.joined(separator: "/")
        var group: String? = nil
        var ignored: [String] = []
        var soundName: String? = nil
        for (i, segment) in segments.enumerated() {
            let isLast = i == segments.count - 1
            if let g = browser13GroupNames.first(where: { $0.caseInsensitiveCompare(segment) == .orderedSame }) {
                if isLast {
                    // Le nom d'un groupe seul : ses étiquettes.
                    let tags = await browser13Tags(zone, group: g).groups.first?.tags ?? []
                    return await finish(ok(o.merging(["kind": "tag_group", "group": g, "tags": tags, "filters_applied": ours]) { $1 }))
                }
                group = g
                continue
            }
            // Le dernier segment est d'abord cherché comme NOM exact (une seconde) : le chercher d'abord comme étiquette dépliait
            // les huit groupes (7,5 s pour « Bass/Deep Sub Bass », mesuré le 15/11/2026).
            if isLast, group == nil, await browser13NameFilter(app: app, zone: zone, segment) {
                if browser13ExactRow(zone, segment).row != nil { soundName = segment; ours.append(segment); break }
                await browser13RemoveFilter(zone: zone, segment)
            }
            if let shown = await browser13ApplyTag(zone, segment, group: group) {
                ours.append(shown)
                group = nil
                continue
            }
            group = nil
            if isLast { soundName = segment } else { ignored.append(segment) }
        }
        if !ignored.isEmpty { o["ignored_segments"] = ignored; o["path_note"] = "not tags of the Logic 13 Browser (Logic 12 folder names?): ignored" }
        o["filters_applied"] = ours

        // Que des étiquettes : on liste les sons.
        guard let name = soundName else {
            if wantsLoad { return await finish(fail("not_a_patch", "'\(segments.joined(separator: "/"))' names tags, not a sound: nothing loaded")) }
            let parts = browser13Parts(zone)
            let names = browser13Names(zone, limit: limit)
            let count = browser13Count(parts) ?? names.count
            var r = o.merging(["kind": "tag", "count": count, "contents": names.map { ["name": $0, "kind": "patch"] }]) { $1 }
            if count > names.count { r["truncated"] = "\(count) sounds, \(names.count) listed: raise limit or add a tag" }
            return await finish(ok(r))
        }

        // Un nom de son, sous les étiquettes posées (déjà filtré si la boucle l'a trouvé tel quel).
        if ours.last != name {
            guard await browser13NameFilter(app: app, zone: zone, name) else {
                return await finish(fail("library_unavailable", "the Logic 13 Browser did not offer its 'Name Contains' search for '\(name)'"))
            }
            ours.append(name)
        }
        let found = browser13ExactRow(zone, name)
        guard found.row != nil else {
            await browser13RemoveFilter(zone: zone, name)
            ours.removeLast()
            let near = found.seen.isEmpty ? await browser13CloseNames(app: app, zone: zone, name) : found.seen
            let under = ours.isEmpty ? "" : " with the tags " + ours.joined(separator: ", ")
            let skipped = ignored.isEmpty ? "" : " (ignored, not Browser tags: " + ignored.joined(separator: ", ") + ")"
            return await finish(fail("path_not_found", "no sound named '\(name)'\(under) in the Logic 13 Browser\(skipped). Close names: " + near.joined(separator: ", ")))
        }
        guard wantsLoad else {
            return await finish(ok(o.merging(["kind": "patch", "name": name, "exists": true, "loadable": true, "loaded": false,
                                              "note": "the sound exists; it was not selected (selecting it would load it). Add load: true and confirmed: true to load it on the selected track"]) { $1 }))
        }
        let selected = Logic.trackHeaders(main).filter { (attr($0, kAXSelectedAttribute) as? Bool) ?? false }
            .map { Logic.trackName(fromLabel: str($0, kAXDescriptionAttribute)) }
        guard selected.count == 1 else {
            return await finish(fail("selection_not_single", "\(selected.count) tracks are selected: select exactly one (track_select) before loading a sound"))
        }
        let chosen = await browser13Choose(app: app, zone: zone, name: name, command: "library")
        if let report = chosen.report { return report }   // question de Logic ouverte : rendue telle quelle, on ne touche plus à rien
        let trackNow = Logic.trackHeaders(main).filter { (attr($0, kAXSelectedAttribute) as? Bool) ?? false }
            .map { Logic.trackName(fromLabel: str($0, kAXDescriptionAttribute)) }.first ?? ""
        o.merge(["kind": "patch", "name": name, "loaded": chosen.focused, "track_before": selected[0], "track_after": trackNow,
                 "verify_source": "browser_row_marked_focused",
                 "note": "the sound replaced the instrument and plug-ins of the selected track; Logic renames the track after the sound when it still had its default name"]) { $1 }
        return await finish(chosen.focused ? ok(o) : unverified(o.merging(["hint": "the sound was chosen in the Browser but its row did not read back as the track's sound: check the track"]) { $1 }))
    }

    /// Inventaire du Browser : tous les noms de sons d'instrument (environ 16 s pour 4 109 sons) et les étiquettes disponibles.
    /// Avec `tags` (ou `by_tag: true` pour toutes celles du groupe « Instruments »), les sons de chaque étiquette
    /// (« Bass/Deep Sub Bass »). Aucun son n'est sélectionné. Mesuré le 15/11/2026 : 88 étiquettes d'instruments à 2 s chacune,
    /// trois minutes en tout, d'où l'arbre seulement sur demande.
    static func library13Scan(zone: AXUIElement, limit: Int, params: [String: Value]) async -> [String: Any] {
        let all = browser13Names(zone, limit: 20000)
        let groups = await browser13Tags(zone).groups
        var asked: [String] = params["tags"]?.arrayValue?.compactMap(\.stringValue) ?? []
        if asked.isEmpty, boolParamOrNil(params, "by_tag") == true { asked = groups.first { $0.group == "Instruments" }?.tags ?? [] }
        var o: [String: Any] = ["source": "panel", "category": "Instruments", "sounds": all.count, "names": Array(all.prefix(limit)),
                                "tags": groups.map { ["group": $0.group, "tags": $0.tags] as [String: Any] }]
        if all.count > limit { o["truncated"] = "\(all.count) sounds, \(limit) names listed: raise limit" }
        guard !asked.isEmpty else {
            o["note"] = "read in the Logic 13 Browser, never selecting a sound: nothing was loaded. Add tags: ['Bass', 'Piano'] (or by_tag: true for every tag of the 'Instruments' group, about 3 minutes) to list the sounds of each tag"
            return o
        }
        var tree: [String: Any] = [:]
        var paths: [String] = []
        var failed: [String] = []
        var truncated = false
        for tag in asked {
            if Task.isCancelled { truncated = true; break }
            guard let shown = await browser13ApplyTag(zone, tag, group: nil) else { failed.append(tag); continue }
            let names = browser13Names(zone, limit: 20000)
            await browser13RemoveFilter(zone: zone, shown)
            tree[shown] = ["patches": names.count]
            for n in names { if paths.count < limit { paths.append(shown + "/" + n) } else { truncated = true } }
        }
        o["tree"] = tree
        o["patch_paths"] = paths
        o["complete"] = !truncated && failed.isEmpty
        o["note"] = "read in the Logic 13 Browser tag by tag, never selecting a sound: nothing was loaded. A sound can carry several tags"
        if truncated { o["truncated"] = "stopped at limit \(limit) paths: raise it to read more" }
        if !failed.isEmpty { o["tags_not_applied"] = failed }
        return o
    }
}
