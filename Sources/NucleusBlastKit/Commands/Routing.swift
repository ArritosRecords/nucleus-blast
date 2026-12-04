import AppKit
import ApplicationServices
import Foundation
import MCP

/// Envois (Sends) et sortie (Output) d'une tranche du mixer.
///
/// Mesures faites en direct le 08/11/2026 (Logic Pro Creator Studio 12.3.1, tranche « Robot Vocal ») :
///   - un emplacement d'envoi VIDE est un AXButton desc « send button » ; un envoi OCCUPÉ est un AXGroup
///     desc « send button » (case « bypass » + bouton « list ») ACCOMPAGNÉ d'un AXSlider desc « send knob »
///     à la même hauteur. Les emplacements sont empilés du haut (envoi 1) vers le bas ;
///   - le nom du bus n'est dans AUCUN attribut : on le lit dans le menu de l'emplacement, dont le 1er élément
///     coché est la destination (« Bus 2 → Small Room/Studio A »), puis on referme le menu ;
///   - menu d'un envoi : modes (Independent Pan, Post Pan, Post Fader, Pre Fader), « No Send », « Bus ▸ »
///     (Bus 1 à 32, puis sous-menus « 33 - 64 »…) ; un bus pris par une pile de sommation y apparaît sous le
///     nom de la pile (sous-menu), pas « Bus N » ;
///   - le bouton de niveau expose le niveau en dB dans AXValueDescription (« -25,0 », « -∞ ») ; chaque
///     écriture ou AXIncrement n'avance que d'UN cran (taille variable) : réglage en boucle avec relecture ;
///   - menu de sortie : 1er élément coché = sortie actuelle (« Stereo Output »), « No Output »,
///     « Output ▸ » (Stereo Output, Surround, Mono ▸), « Bus ▸ », puis le mode de panoramique ;
///   - le menu d'ENTRÉE (avec champ de recherche) n'est PAS exposé à l'Accessibilité. Mesuré ensuite : sa
///     structure est fixe ([champ Search], entrée actuelle cochée si c'est un bus, « No Input », « Bus ▸ ») ;
///     la description du bouton = son libellé (« Input » = No Input, « Bus 3 ») : relecture possible. On le
///     pilote donc au CLAVIER envoyé AU PROCESSUS Logic (postToPid, jamais à l'app au premier plan), et
///     seulement quand une fenêtre de menu de Logic est ouverte (CGWindowList) : flèches à la racine,
///     flèche droite pour « Bus ▸ », sélection par frappe dans le sous-menu (la frappe à la racine part
///     parfois dans le champ de recherche), Retour. Testé : No Input → Bus 5 → Bus 7 → No Input.
extension Nucleus {
    static let sendModes = ["Independent Pan", "Post Pan", "Post Fader", "Pre Fader"]
    static let panModes = ["Stereo Pan", "Balance", "Binaural Panner"]

    static func routingCommand(command: String, params: [String: Value]) async -> CallTool.Result {
        let stripNameParam = stringParam(params, "name", "strip_name")
        var resolvedTrack = intParamOrNil(params, "track", "strip", "index")
        if resolvedTrack == nil, !stripNameParam.isEmpty {
            let names = fastMixerStrips().map { str($0, kAXDescriptionAttribute) }
            let hits = names.indices.filter { names[$0].caseInsensitiveCompare(stripNameParam) == .orderedSame }
            guard hits.count == 1 else {
                return fail(hits.isEmpty ? "strip_not_found" : "strip_name_ambiguous",
                            "strip '\(stripNameParam)' matches \(hits.count) strips; visible strips: " + names.enumerated().map { "\($0.offset)=\($0.element)" }.joined(separator: ", "))
            }
            resolvedTrack = hits[0]
        }
        guard let track = resolvedTrack, track >= 0 else {
            return fail("invalid_params", "\(command) requires `track` (mixer strip index, Int >= 0) or `name` (strip name)")
        }
        let confirmed: Bool = { if case .value(true) = strictBoolParam(params, "confirmed") { return true }; return false }()
        let slot = intParamOrNil(params, "slot", "send")

        // ---- Validation AVANT toute action d'interface
        var busNumber: Int?
        var removeSend = false
        var mode = ""
        var targetDb: Double?
        var outputPath: [String] = []
        switch command {
        case "send":
            guard let s = slot, s >= 0 else { return fail("invalid_params", "send requires `slot` (send slot, 0 = top)") }
            _ = s
            let rawBus = stringParam(params, "bus", "destination")
            let rawInt = intParamOrNil(params, "bus", "destination")
            mode = stringParam(params, "mode")
            if !mode.isEmpty, !sendModes.contains(mode) {
                return fail("invalid_params", "mode must be one of: " + sendModes.joined(separator: ", "))
            }
            if let n = rawInt { busNumber = n } else if !rawBus.isEmpty {
                let low = rawBus.lowercased().trimmingCharacters(in: .whitespaces)
                if ["none", "no send", "off"].contains(low) { removeSend = true }
                else if let n = Int(low.replacingOccurrences(of: "bus", with: "").trimmingCharacters(in: .whitespaces)) { busNumber = n }
                else { return fail("invalid_params", "bus must be a number (3), 'Bus 3', or 'none'") }
            }
            if let n = busNumber, !(1...256).contains(n) { return fail("invalid_params", "bus number out of range") }
            guard busNumber != nil || removeSend || !mode.isEmpty else {
                return fail("invalid_params", "send needs `bus` (number, 'Bus N' or 'none') and/or `mode`")
            }
            guard confirmed else {
                return fail("confirmation_required", "send changes the routing of strip \(track) (choosing a bus may create an Aux strip): call again with confirmed: true")
            }
        case "send_level":
            guard let s = slot, s >= 0 else { return fail("invalid_params", "send_level requires `slot` (send slot, 0 = top)") }
            _ = s
            let rawDb = stringParam(params, "db", "level").lowercased()
            if ["-inf", "-∞", "off", "inf"].contains(rawDb) { targetDb = -.infinity }
            else if let d = doubleParamOrNil(params, "db", "level"), d <= 6.0, d >= -96 { targetDb = d }
            else { return fail("invalid_params", "send_level needs `db` between -96 and +6 (or '-inf')") }
        case "output":
            outputPath = stringParam(params, "path", "destination").split(separator: ">")
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
            if outputPath.count == 1, outputPath[0].lowercased().hasPrefix("bus "), outputPath[0].count > 4 {
                outputPath = ["Bus", outputPath[0]]
            }
            if !outputPath.isEmpty {
                let first = outputPath[0]
                guard first == "Output" || first == "Bus" || (first == "No Output" && outputPath.count == 1) else {
                    return fail("invalid_params", "output path must start with 'Output' or 'Bus' (e.g. 'Bus > Bus 5', 'Output > Stereo Output'), or be 'No Output'")
                }
                guard first == "No Output" || outputPath.count >= 2 else {
                    return fail("invalid_params", "output path needs a destination after '\(first)' (e.g. '\(first) > …')")
                }
                guard confirmed else {
                    return fail("confirmation_required", "output changes where strip \(track) is routed: call again with confirmed: true")
                }
            }
        case "input":
            outputPath = stringParam(params, "path", "source").split(separator: ">")
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
            if outputPath.count == 1, outputPath[0].lowercased().hasPrefix("bus ") { outputPath = ["Bus", outputPath[0]] }
            if !outputPath.isEmpty {
                let okNoInput = outputPath.count == 1 && outputPath[0].caseInsensitiveCompare("No Input") == .orderedSame
                let okBus = outputPath.count == 2 && outputPath[0] == "Bus"
                    && Int(outputPath[1].lowercased().replacingOccurrences(of: "bus", with: "").trimmingCharacters(in: .whitespaces)).map { (1...256).contains($0) } == true
                guard okNoInput || okBus else {
                    return fail("invalid_params", "input path must be 'No Input' or 'Bus N' / 'Bus > Bus N' (hardware inputs are not supported)")
                }
                guard confirmed else {
                    return fail("confirmation_required", "input changes the input of strip \(track): call again with confirmed: true")
                }
            }
        default:
            break
        }

        // ---- Logic et la tranche
        guard let app = Logic.app() else {
            return fail("logic_not_running", "Logic Pro is not running or not reachable through Accessibility")
        }
        AXUIElementSetMessagingTimeout(app, 1.5)
        if let alert = windows(app).first(where: { str($0, kAXSubroleAttribute) == "AXDialog" && str($0, kAXDescriptionAttribute) == "alert" }) {
            let texts = children(alert).filter { str($0, kAXRoleAttribute) == "AXStaticText" }.map { str($0, kAXValueAttribute) }
            return fail("logic_dialog_open", "A Logic alert dialog is open: " + texts.joined(separator: " / "))
        }
        guard let strip = freshStrip(track) else {
            return fail("mixer_not_visible", "strip \(track) not found: the Mixer must be visible (panel {name: 'Mixer', on: true})")
        }
        var out: [String: Any] = ["tool": toolName, "command": command, "track": track,
                                  "strip_name": str(strip, kAXDescriptionAttribute)]

        switch command {
        case "sends":
            let slots = sendSlots(strip)
            var rows: [[String: Any]] = []
            for (i, s) in slots.enumerated() {
                var row: [String: Any] = ["slot": i, "occupied": s.occupied]
                if s.occupied {
                    row["level_db"] = s.knob.map { str($0, "AXValueDescription") } ?? NSNull()
                    row["bypass_checkbox"] = s.bypass.map { str($0, kAXValueAttribute) } ?? NSNull()
                    if let info = await readMenu(s.menuButton, app: app) {
                        row["destination"] = info.current ?? NSNull()
                        row["mode"] = info.checked.first { sendModes.contains($0) } ?? NSNull()
                    } else { row["destination"] = "unreadable (menu did not open)" }
                }
                rows.append(row)
            }
            out["sends"] = rows
            out["note"] = "slot 0 = top send slot; Logic adds a new empty slot below the last occupied one"
            return ok(out)

        case "send":
            let slots = sendSlots(strip)
            guard slot! < slots.count else { return fail("slot_out_of_range", "strip \(track) shows \(slots.count) send slots (0…\(slots.count - 1))") }
            let s = slots[slot!]
            if s.occupied { out["before"] = (await readMenu(s.menuButton, app: app))?.current ?? "?" } else { out["before"] = "none" }
            if removeSend {
                guard s.occupied else { out["note"] = "slot was already empty"; return ok(out) }
                guard let picked = await pickInMenu(s.menuButton, app: app, path: [], leaf: { menu in menuItem(in: menu, titled: "No Send") }) else {
                    return fail("menu_failed", "could not choose 'No Send'")
                }
                out["chosen"] = picked
            } else if let n = busNumber {
                let path = n > 32 ? ["Bus", rangeTitle(for: n)] : ["Bus"]
                guard let picked = await pickInMenu(s.menuButton, app: app, path: path, leaf: { menu in busItem(in: menu, number: n) }) else {
                    return fail("bus_not_found", "Bus \(n) is not offered in this send menu (a bus used by a summing stack shows the stack name instead)")
                }
                out["chosen"] = picked
            }
            if !mode.isEmpty {
                try? await Task.sleep(for: .milliseconds(400))
                guard let fresh = freshStrip(track), slot! < sendSlots(fresh).count, sendSlots(fresh)[slot!].occupied else {
                    return fail("send_not_occupied", "mode needs an occupied send slot")
                }
                _ = await pickInMenu(sendSlots(fresh)[slot!].menuButton, app: app, path: [], leaf: { menu in menuItem(in: menu, titled: mode) })
            }
            // Relecture à neuf (Logic reconstruit la tranche, et crée parfois une tranche Aux)
            try? await Task.sleep(for: .milliseconds(500))
            guard let fresh = freshStrip(track) else { return unverified(out.merging(["error": "strip_lost"]) { $1 }) }
            let after = sendSlots(fresh)
            guard slot! < after.count else { return unverified(out.merging(["error": "slot_lost"]) { $1 }) }
            let a = after[slot!]
            var info: MenuInfo?
            if a.occupied { info = await readMenu(a.menuButton, app: app) }
            out["after"] = a.occupied ? (info?.current ?? "?") : "none"
            out["mode_after"] = info?.checked.first { sendModes.contains($0) } ?? NSNull()
            out["level_db"] = a.knob.map { str($0, "AXValueDescription") } ?? NSNull()
            var verified = true
            if removeSend { verified = !a.occupied }
            if let n = busNumber { verified = verified && (info?.current.map { titleIsBus($0, n) } ?? false) }
            if !mode.isEmpty { verified = verified && info?.checked.contains(mode) == true }
            out["verified"] = verified
            if busNumber != nil, verified, (a.knob.map { str($0, "AXValueDescription") } ?? "") == "-∞" {
                out["note"] = "new send level is -∞ dB: set it with send_level"
            }
            return verified ? ok(out) : unverified(out)

        case "send_level":
            let slots = sendSlots(strip)
            guard slot! < slots.count, slots[slot!].occupied, let knob = slots[slot!].knob else {
                return fail("send_not_occupied", "send slot \(slot!) of strip \(track) has no destination: route it first with send {bus}")
            }
            out["before_db"] = str(knob, "AXValueDescription")
            let reached = await turnKnob(knob, to: targetDb!)
            out["requested_db"] = targetDb!.isInfinite ? "-∞" : targetDb!
            out["after_db"] = str(knob, "AXValueDescription")
            out["steps"] = reached.steps
            let got = dbValue(str(knob, "AXValueDescription"))
            let verified: Bool = {
                guard let g = got else { return false }
                if targetDb!.isInfinite { return g.isInfinite }
                return abs(g - targetDb!) <= max(0.6, reached.lastStep / 2 + 0.05)
            }()
            out["verified"] = verified
            if !verified { out["note"] = "closest reachable value kept (the knob moves by steps)" }
            return verified ? ok(out) : unverified(out)

        case "output":
            guard let button = outputButton(strip) else {
                return fail("output_slot_missing", "no Output slot on strip \(track)")
            }
            let before = await readMenu(button, app: app)
            out["output"] = before?.current ?? "unreadable"
            out["pan_mode"] = before?.checked.first { panModes.contains($0) } ?? NSNull()
            guard !outputPath.isEmpty else { return ok(out) }
            let leafTitle = outputPath.last!
            var walk = Array(outputPath.dropLast())
            var leafFinder: (AXUIElement) -> AXUIElement? = { menu in menuItem(in: menu, titled: leafTitle) }
            if outputPath[0] == "Bus", let n = Int(leafTitle.lowercased().replacingOccurrences(of: "bus", with: "").trimmingCharacters(in: .whitespaces)) {
                if n > 32 { walk.append(rangeTitle(for: n)) }
                leafFinder = { menu in busItem(in: menu, number: n) }
            }
            guard let picked = await pickInMenu(button, app: app, path: outputPath[0] == "No Output" ? [] : walk, leaf: leafFinder) else {
                return fail("destination_not_found", "'\(outputPath.joined(separator: " > "))' is not offered in the Output menu")
            }
            out["chosen"] = picked
            try? await Task.sleep(for: .milliseconds(500))
            guard let fresh = freshStrip(track),
                  let b2 = outputButton(fresh),
                  let after = await readMenu(b2, app: app) else {
                return unverified(out.merging(["error": "readback_failed"]) { $1 })
            }
            out["output_after"] = after.current ?? NSNull()
            let cur = after.current ?? ""
            // Égalité, ou titre abrégé par Logic — mais jamais « Bus 12 » pris pour « Bus 1 » (relecture du 11/11/2026).
            let verified = sameOrAbbreviated(cur, picked)
            out["verified"] = verified
            return verified ? ok(out) : unverified(out)

        case "input":
            guard let button = inputButton(strip) else {
                return fail("input_slot_missing", "no Input slot on strip \(track) (an instrument track has an instrument slot instead)")
            }
            let label = str(button, kAXDescriptionAttribute)
            let before = label.lowercased() == "input" ? "No Input" : label
            out["input"] = before
            guard !outputPath.isEmpty else { return ok(out) }
            let wantNoInput = outputPath.count == 1
            let busN = wantNoInput ? 0 : Int(outputPath[1].lowercased().replacingOccurrences(of: "bus", with: "").trimmingCharacters(in: .whitespaces))!
            let wanted = wantNoInput ? "No Input" : "Bus \(busN)"
            if before == wanted { out["note"] = "already set"; return ok(out) }
            // Relecture du 11/11/2026 : le nombre de flèches dépend de la disposition du menu, connue seulement quand l'entrée
            // actuelle est « No Input » ou un bus. Une entrée matérielle donne un autre menu : on ne touche à rien.
            let beforeIsBus = before.hasPrefix("Bus ") && Int(before.dropFirst(4)) != nil
            guard before == "No Input" || beforeIsBus else {
                return fail("unsupported_current_input", "the current input is '\(before)' (a hardware input): its menu is laid out differently, so no key is sent. Set it in Logic")
            }
            var pid: pid_t = 0
            guard AXUIElementGetPid(app, &pid) == .success else { return fail("pid_unavailable", "Logic pid unreadable") }
            if await userBusy() { return fail("user_busy", "the user is typing or clicking: Logic was not brought to the front, nothing sent") }
            // Un menu NOUVEAU doit apparaître après la pression (une fenêtre de menu déjà là ne prouve rien).
            let menusBefore = logicMenuWindowCount(pid)
            await focusLogic(app)
            press(button)
            var opened = false
            for _ in 0..<20 { try? await Task.sleep(for: .milliseconds(100)); if logicMenuWindowCount(pid) > menusBefore { opened = true; break } }
            guard opened else { return fail("menu_not_opened", "the Input menu did not open: no key was sent") }
            let menusOpen = logicMenuWindowCount(pid)
            // racine : [actuelle si bus], No Input, Bus ▸
            let rootItems = before == "No Input" ? ["No Input", "Bus"] : [before, "No Input", "Bus"]
            let index = rootItems.firstIndex(of: wantNoInput ? "No Input" : "Bus")!
            for _ in 0...index { postKey(pid, 125); try? await Task.sleep(for: .milliseconds(150)) }
            if wantNoInput {
                postKey(pid, 36)
            } else {
                postKey(pid, 124)
                try? await Task.sleep(for: .milliseconds(400))
                guard logicMenuWindowCount(pid) > menusOpen else { postKey(pid, 53); return fail("submenu_not_opened", "the Bus submenu did not open (the menu was closed)") }
                if busN > 32 {
                    let level = logicMenuWindowCount(pid)
                    postText(pid, rangeTitle(for: busN)); try? await Task.sleep(for: .milliseconds(250))
                    postKey(pid, 124); try? await Task.sleep(for: .milliseconds(400))
                    guard logicMenuWindowCount(pid) > level else { postKey(pid, 53); postKey(pid, 53); return fail("submenu_not_opened", "the range submenu did not open (the menus were closed)") }
                }
                postText(pid, "Bus \(busN)")
                try? await Task.sleep(for: .milliseconds(250))
                postKey(pid, 36)
            }
            try? await Task.sleep(for: .milliseconds(900))
            if logicMenuWindowOpen(pid) { postKey(pid, 53); try? await Task.sleep(for: .milliseconds(300)) }
            let afterLabel = freshStrip(track).flatMap(inputButton).map { str($0, kAXDescriptionAttribute) } ?? "?"
            let after = afterLabel.lowercased() == "input" ? "No Input" : afterLabel
            out["input_after"] = after
            out["method"] = "keyboard posted to the Logic process only, while its menu window was open"
            let verified = after == wanted
            out["verified"] = verified
            return verified ? ok(out) : unverified(out)

        default:
            return fail("unknown_command", command)
        }
    }

    // MARK: - Side chain (menu de l'en-tête de la fenêtre du plug-in ; mesuré le 08/11/2026 sur Compressor :
    // AXPopUpButton d'aide « Side Chain pop-up menu », valeur « Internal », menu Internal / Audio ▸ / Inst ▸ / Bus ▸,
    // pistes nommées « Nom (Audio N) »)

    static func sidechain(window: AXUIElement, app: AXUIElement, target: Target, params: [String: Value]) async -> CallTool.Result {
        guard let pop = children(window).first(where: {
            str($0, kAXRoleAttribute) == "AXPopUpButton" && str($0, kAXHelpAttribute).hasPrefix("Side Chain")
        }) else {
            return fail("no_sidechain", "this plug-in has no Side Chain input")
        }
        var out = base(target, window: window)
        out["sidechain"] = str(pop, kAXValueAttribute)
        let path = stringParam(params, "path", "source").split(separator: ">")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        func items(_ m: AXUIElement) -> [AXUIElement] { children(m).filter { str($0, kAXRoleAttribute) == "AXMenuItem" && !str($0, kAXTitleAttribute).isEmpty } }
        await focusLogic(app)
        press(pop)
        var menu: AXUIElement?
        for _ in 0..<20 {
            try? await Task.sleep(for: .milliseconds(100))
            if let m = children(pop).first(where: { str($0, kAXRoleAttribute) == "AXMenu" && isOnScreen($0) }) { menu = m; break }
        }
        guard let root = menu else { return fail("menu_not_opened", "the Side Chain menu did not open") }
        if path.isEmpty {
            var sources: [String: Any] = [:]
            for cat in ["Audio", "Inst"] {
                guard let it = menuItem(in: root, titled: cat), let sub = await openSubmenu(it) else { continue }
                sources[cat] = items(sub).map { str($0, kAXTitleAttribute) }
            }
            sources["Bus"] = "Bus 1 … (use 'Bus > Bus N')"
            _ = AXUIElementPerformAction(root, kAXCancelAction as CFString)
            out["sources"] = sources
            return ok(out)
        }
        var current = root
        var segments = path
        if segments.count == 1, segments[0].lowercased().hasPrefix("bus ") { segments = ["Bus", segments[0]] }
        for seg in segments.dropLast() {
            guard let it = menuItem(in: current, titled: seg), let sub = await openSubmenu(it) else {
                _ = AXUIElementPerformAction(root, kAXCancelAction as CFString)
                return fail("segment_not_found", "'\(seg)' is not offered. Offered: " + items(current).map { str($0, kAXTitleAttribute) }.joined(separator: ", "))
            }
            current = sub
        }
        let leaf = segments.last!
        let all = items(current).filter { !children($0).contains { str($0, kAXRoleAttribute) == "AXMenu" } }
        var hits = all.filter { str($0, kAXTitleAttribute) == leaf }
        if hits.isEmpty { hits = all.filter { str($0, kAXTitleAttribute).hasPrefix(leaf + " (") || str($0, kAXTitleAttribute).hasPrefix(leaf + " →") } }
        guard hits.count == 1 else {
            let offered = all.map { str($0, kAXTitleAttribute) }
            _ = AXUIElementPerformAction(root, kAXCancelAction as CFString)
            return fail(hits.isEmpty ? "source_not_found" : "source_ambiguous",
                        "'\(leaf)' matches \(hits.count) entries; give the exact title. Offered: " + offered.joined(separator: ", "))
        }
        let chosen = str(hits[0], kAXTitleAttribute)
        press(hits[0])
        try? await Task.sleep(for: .milliseconds(500))
        let after = str(pop, kAXValueAttribute)
        out["chosen"] = chosen
        out["sidechain_after"] = after
        // le menu affiche la forme courte : « My Song (Drums) (Audio 6) » → « Audio 6 »
        let verified = !after.isEmpty && (after == chosen || chosen.hasSuffix("(\(after))") || chosen.hasPrefix(after + " ") || after == leaf)
        out["verified"] = verified
        return verified ? ok(out) : unverified(out)
    }

    static func inputButton(_ strip: AXUIElement) -> AXUIElement? {
        children(strip).first {
            str($0, kAXRoleAttribute) == "AXButton"
                && (str($0, kAXHelpAttribute).hasPrefix("Input slot") || str($0, kAXDescriptionAttribute).lowercased() == "input")
        }
    }

    /// Une fenêtre de menu (niveau ≥ 101) appartenant à Logic est-elle à l'écran ?
    /// Deux libellés désignent la même chose : égaux, ou l'un est l'autre abrégé (au moins 3 caractères), sans que la suite du
    /// plus long commence par un chiffre (« Bus 1 » n'est pas l'abrégé de « Bus 12 »).
    static func sameOrAbbreviated(_ a: String, _ b: String) -> Bool {
        if a.caseInsensitiveCompare(b) == .orderedSame { return true }
        let (short, long) = a.count < b.count ? (a, b) : (b, a)
        let trimmed = short.hasSuffix("…") ? String(short.dropLast()) : short
        guard trimmed.count >= 3, long.lowercased().hasPrefix(trimmed.lowercased()) else { return false }
        let next = long.dropFirst(trimmed.count).first
        return !(next?.isNumber ?? false)
    }

    /// Nombre de fenêtres de menu de Logic à l'écran (niveau des menus).
    static func logicMenuWindowCount(_ pid: pid_t) -> Int {
        let info = (CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]]) ?? []
        return info.filter { ($0[kCGWindowOwnerPID as String] as? Int32) == pid && (($0[kCGWindowLayer as String] as? Int) ?? 0) >= 101 }.count
    }

    static func logicMenuWindowOpen(_ pid: pid_t) -> Bool {
        let info = (CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]]) ?? []
        return info.contains { ($0[kCGWindowOwnerPID as String] as? Int32) == pid && (($0[kCGWindowLayer as String] as? Int) ?? 0) >= 101 }
    }

    /// Touche envoyée AU PROCESSUS (jamais à l'app au premier plan).
    static func postKey(_ pid: pid_t, _ code: CGKeyCode, _ unicode: String? = nil) {
        for down in [true, false] {
            guard let e = CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: down) else { continue }
            if let u = unicode { let arr = Array(u.utf16); e.keyboardSetUnicodeString(stringLength: arr.count, unicodeString: arr) }
            e.postToPid(pid)
            usleep(20_000)
        }
    }

    static func postText(_ pid: pid_t, _ text: String) {
        for ch in text { postKey(pid, 0, String(ch)) }
    }

    // MARK: - Emplacements d'envoi

    struct SendSlot {
        let element: AXUIElement
        let occupied: Bool
        let menuButton: AXUIElement
        let knob: AXUIElement?
        let bypass: AXUIElement?
    }

    /// Recherche RAPIDE des tranches du mixer (mesurée le 08/11/2026 : la recherche générique du serveur lit
    /// plusieurs attributs sur chaque élément de la fenêtre, régions et listes comprises, et a pris plus de
    /// 2 minutes sur un gros projet ; celle-ci ne lit que rôle + description et ne descend jamais dans
    /// une tranche, une région, ni une liste : moins d'une seconde). Même ordre que les enfants de la zone
    /// du mixer ; les 2 tranches de l'inspecteur sont exclues.
    static func fastMixerStrips() -> [AXUIElement] {
        guard let app = Logic.app() else { return [] }
        func height(_ e: AXUIElement) -> Double {
            var z = CGSize.zero
            z = sizeOf(e)
            return z.height
        }
        func isStrip(_ e: AXUIElement) -> Bool {
            str(e, kAXRoleAttribute) == "AXLayoutItem" && height(e) > 300
                && !str(e, kAXHelpAttribute).lowercased().contains("inspector channel strip")
        }
        var best: [AXUIElement] = []
        let skip: Set<String> = ["AXLayoutItem", "AXList", "AXOutline", "AXTable", "AXBrowser", "AXMenuBar", "AXTextArea"]
        func walk(_ e: AXUIElement, _ depth: Int) {
            let role = str(e, kAXRoleAttribute)
            let kids = children(e)
            if role == "AXLayoutArea" {
                let strips = kids.filter(isStrip)
                if strips.count > best.count { best = strips }
                if !strips.isEmpty { return }
            }
            guard depth < 12, !skip.contains(role) else { return }
            for c in kids { walk(c, depth + 1) }
        }
        // La fenêtre du projet d'abord : ce sont ses tranches que visent fader, pan, mute… (relecture du 11/11/2026 : prendre la
        // plus grande série de n'importe quelle fenêtre mélangeait un Mixer séparé ou un autre projet avec la fenêtre principale).
        // Sans tranche dans la fenêtre principale, une fenêtre Mixer du MÊME projet.
        let main = Logic.mainWindow()
        if let main { walk(main, 0); if !best.isEmpty { return best } }
        let project = main.map { Logic.projectName(of: $0) } ?? ""
        for w in windows(app) where str(w, kAXSubroleAttribute) == "AXStandardWindow" {
            if let main, CFEqual(w, main) { continue }
            if !project.isEmpty, !str(w, kAXTitleAttribute).hasPrefix(project + " - ") { continue }
            walk(w, 0)
        }
        return best
    }

    /// La tranche d'index `track`, relue à neuf (Logic reconstruit ses tranches après beaucoup d'actions).
    static func freshStrip(_ track: Int) -> AXUIElement? {
        let strips = fastMixerStrips()
        return track >= 0 && track < strips.count ? strips[track] : nil
    }

    static func yOf(_ e: AXUIElement) -> Double {
        var p = CGPoint.zero
        p = pointOf(e)
        return p.y
    }

    static func sendSlots(_ strip: AXUIElement) -> [SendSlot] {
        let kids = children(strip)
        let knobs = kids.filter { str($0, kAXDescriptionAttribute) == "send knob" }
        // Logic 13 (15/11/2026) : un envoi occupé est un AXGroup décrit par le nom du bus (« Bus 7 »), sans l'aide « Send slot » ;
        // il porte « bypass » et « list » mais pas « open » (ce qui le distingue d'un plug-in d'insert).
        func occupiedSend13(_ e: AXUIElement) -> Bool {
            guard str(e, kAXRoleAttribute) == "AXGroup" else { return false }
            let names = Set(children(e).map { str($0, kAXDescriptionAttribute) })
            return names.contains("bypass") && names.contains("list") && !names.contains("open")
        }
        return kids.filter { str($0, kAXDescriptionAttribute) == "send button" || str($0, kAXHelpAttribute).hasPrefix("Send slot") || occupiedSend13($0) }
            .sorted { yOf($0) < yOf($1) }
            .map { e in
                let occupied = str(e, kAXRoleAttribute) == "AXGroup"
                let list = occupied ? children(e).first { str($0, kAXDescriptionAttribute) == "list" } : nil
                let knob = occupied ? knobs.first { abs(yOf($0) - yOf(e)) < 4 } : nil
                let bypass = occupied ? children(e).first { str($0, kAXDescriptionAttribute) == "bypass" } : nil
                return SendSlot(element: e, occupied: occupied, menuButton: list ?? e, knob: knob, bypass: bypass)
            }
    }

    /// Le bouton de sortie : sa description vaut « output » OU le nom de la sortie actuelle (« Stereo Output »,
    /// vu le 08/11/2026 après une première ouverture du menu) ; son aide commence toujours par « Output slot ».
    static func outputButton(_ strip: AXUIElement) -> AXUIElement? {
        children(strip).first {
            str($0, kAXRoleAttribute) == "AXButton"
                && (str($0, kAXHelpAttribute).hasPrefix("Output slot") || str($0, kAXDescriptionAttribute) == "output")
        }
    }

    static func rangeTitle(for n: Int) -> String {
        let lo = ((n - 1) / 32) * 32 + 1
        return "\(lo) - \(lo + 31)"
    }

    static func titleIsBus(_ title: String, _ n: Int) -> Bool {
        title == "Bus \(n)" || title.hasPrefix("Bus \(n) ")
    }

    static func busItem(in menu: AXUIElement, number n: Int) -> AXUIElement? {
        children(menu).first {
            str($0, kAXRoleAttribute) == "AXMenuItem" && titleIsBus(str($0, kAXTitleAttribute), n)
                && !children($0).contains { str($0, kAXRoleAttribute) == "AXMenu" }
        }
    }

    // MARK: - Menus (ouvrir, lire, choisir, toujours refermer)

    struct MenuInfo { let current: String?; let checked: [String] }

    static func openMenu(_ button: AXUIElement, app: AXUIElement) async -> AXUIElement? {
        await focusLogic(app)
        press(button)
        if let m = await visibleMenu(near: button, app: app) { return m }
        await focusLogic(app)  // une autre app a pu passer devant : un seul nouvel essai
        press(button)
        return await visibleMenu(near: button, app: app)
    }

    /// Ouvre le menu, lit les éléments cochés (le 1er coché qui n'est ni un mode ni une catégorie = la
    /// destination actuelle), puis le referme sans rien choisir.
    static func readMenu(_ button: AXUIElement, app: AXUIElement) async -> MenuInfo? {
        guard let menu = await openMenu(button, app: app) else { return nil }
        defer { _ = AXUIElementPerformAction(menu, kAXCancelAction as CFString) }
        let items = children(menu).filter { str($0, kAXRoleAttribute) == "AXMenuItem" }
        let checked = items.filter { !str($0, "AXMenuItemMarkChar").isEmpty }.map { str($0, kAXTitleAttribute) }
        let current = items.first {
            let t = str($0, kAXTitleAttribute)
            return !str($0, "AXMenuItemMarkChar").isEmpty && !sendModes.contains(t) && !panModes.contains(t)
                && !children($0).contains { str($0, kAXRoleAttribute) == "AXMenu" }
        }.map { str($0, kAXTitleAttribute) }
        try? await Task.sleep(for: .milliseconds(150))
        return MenuInfo(current: current == "No Send" ? "none" : current, checked: checked)
    }

    /// Ouvre le menu, descend par les sous-menus de `path` (seuls les éléments qui PORTENT un sous-menu sont
    /// pressés pendant la descente), puis presse la feuille trouvée par `leaf` (jamais un élément à sous-menu).
    /// Referme le menu en cas d'échec. Retourne le titre choisi.
    static func pickInMenu(_ button: AXUIElement, app: AXUIElement, path: [String], leaf: (AXUIElement) -> AXUIElement?) async -> String? {
        guard let root = await openMenu(button, app: app) else { return nil }
        var menu = root
        for segment in path {
            guard let item = menuItem(in: menu, titled: segment), let sub = await openSubmenu(item) else {
                _ = AXUIElementPerformAction(root, kAXCancelAction as CFString)
                return nil
            }
            menu = sub
        }
        guard let item = leaf(menu), !children(item).contains(where: { str($0, kAXRoleAttribute) == "AXMenu" }),
              str(item, kAXEnabledAttribute) != "0" else {
            _ = AXUIElementPerformAction(root, kAXCancelAction as CFString)
            return nil
        }
        let title = str(item, kAXTitleAttribute)
        press(item)
        return title
    }

    // MARK: - Bouton de niveau

    static func dbValue(_ text: String) -> Double? {
        if text.contains("∞") { return -.infinity }
        return parseNumber(text)
    }

    /// Réglage en boucle fermée, relu à chaque pas (mesures du 08/11/2026 sur le bouton d'envoi) :
    ///   - AXIncrement / AXDecrement = GRAND cran (~10 dB ; le tout premier parfois 1 dB), quel que soit le rythme ;
    ///   - une écriture d'AXValue un peu au-dessus / au-dessous de la valeur brute = PETIT cran vers elle
    ///     (1 dB vers -25 dB, 2 dB vers -55 dB : la taille dépend de la plage).
    /// Grands crans tant que l'écart dépasse 9 dB, puis petits crans ; arrêt à moins de 0,25 dB, sur une
    /// oscillation autour de la cible (3 changements de sens) ou si plus rien ne bouge.
    static func turnKnob(_ knob: AXUIElement, to target: Double) async -> (steps: Int, lastStep: Double) {
        var steps = 0, flips = 0, stuck = 0, lastDir = 0
        var lastStep = 1.0
        for _ in 0..<250 {
            guard let cur = dbValue(str(knob, "AXValueDescription")) else { break }
            if target.isInfinite {
                if cur.isInfinite { break }
                _ = AXUIElementPerformAction(knob, kAXDecrementAction as CFString)
                steps += 1
                try? await Task.sleep(for: .milliseconds(150))
                continue
            }
            let c = cur.isInfinite ? -200.0 : cur
            let diff = target - c
            if abs(diff) < 0.25 { break }
            let dir = diff > 0 ? 1 : -1
            if lastDir != 0, dir != lastDir { flips += 1; if flips >= 3 { break } }
            lastDir = dir
            if abs(diff) > 9 {
                _ = AXUIElementPerformAction(knob, (dir > 0 ? kAXIncrementAction : kAXDecrementAction) as CFString)
            } else {
                let raw = num(knob, kAXValueAttribute) ?? 0
                let v = dir > 0 ? max(raw * 1.1, raw + 1_000_000) : raw * 0.9
                _ = AXUIElementSetAttributeValue(knob, kAXValueAttribute as CFString, NSNumber(value: v))
            }
            steps += 1
            try? await Task.sleep(for: .milliseconds(150))
            if let now = dbValue(str(knob, "AXValueDescription")) {
                if now == cur { stuck += 1; if stuck >= 3 { break } } else { stuck = 0 }
                if now.isFinite, cur.isFinite, abs(diff) <= 9 { lastStep = abs(now - cur) }
            }
        }
        return (steps, lastStep)
    }
}
