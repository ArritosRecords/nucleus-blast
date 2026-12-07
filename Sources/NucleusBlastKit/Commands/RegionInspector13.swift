import AppKit
import ApplicationServices
import Foundation
import MCP

/// Logic Pro 13.0 (15/11/2026) : l'inspecteur de région du 13 n'a plus de tableau (AXOutline) mais un groupe à plat :
///  - « Region: » puis le nom de la région (deux AXStaticText) ;
///  - des en-têtes de section (AXButton dont la valeur est « Expanded » / « Collapsed » : Region, General, More, Quantize,
///    More, Details) ;
///  - des cases (AXCheckBox « Mute », « Loop », « Clip Length », « Lock Time Position ») ;
///  - des paramètres en AXButton décrits « Libellé, valeur » (« Transpose, 0 semitones », « Quantize, Off ») ; certains ouvrent
///    un menu ordinaire (Quantize, Q-Algorithm, Pitch Source, Dynamics, Gate Time, Score), les champs NUMÉRIQUES (Transpose,
///    Velocity Offset, Delay, Q-Swing…) ne répondent ni à l'appui, ni au clic, ni au glisser, ni aux flèches (essayé le 15/11) ;
///  - sous « Details », position et longueur en AXStaticText qui acceptent AXIncrement / AXDecrement (Bar, Beat, Division, Tick,
///    Bars, Beats, Divisions, Ticks).
extension Nucleus {
    struct Inspector13Row { let label: String; let kind: String; let control: AXUIElement; let value: String }

    /// Le groupe « Region: » de l'inspecteur Logic 13, ou nil.
    static func regionGroup13(_ main: AXUIElement) -> AXUIElement? {
        guard let insp = inspectorGroup(main) else { return nil }
        return collectLimited(insp, maxDepth: 6) { e in
            str(e, kAXRoleAttribute) == "AXGroup" && children(e).contains { str($0, kAXRoleAttribute) == "AXStaticText" && str($0, kAXValueAttribute) == "Region:" }
        }.first
    }

    /// « Transpose, 0 semitones » → (« Transpose », « 0 semitones »).
    static func splitLabel13(_ description: String) -> (label: String, value: String)? {
        guard let comma = description.range(of: ", ") else { return nil }
        return (String(description[..<comma.lowerBound]), String(description[comma.upperBound...]).trimmingCharacters(in: .whitespaces))
    }

    /// Le titre (nom de la région affichée), les lignes, et les en-têtes de section repliés.
    static func regionInspector13(_ main: AXUIElement) -> (title: String, rows: [Inspector13Row], collapsed: [AXUIElement])? {
        guard let group = regionGroup13(main) else { return nil }
        var title = ""
        var rows: [Inspector13Row] = []
        var collapsed: [AXUIElement] = []
        var afterRegionLabel = false
        func visit(_ e: AXUIElement, _ depth: Int) {
            let role = str(e, kAXRoleAttribute)
            let desc = str(e, kAXDescriptionAttribute)
            let value = str(e, kAXValueAttribute)
            switch role {
            case "AXStaticText":
                if value == "Region:" { afterRegionLabel = true; return }
                if afterRegionLabel, title.isEmpty, desc.isEmpty { title = value; afterRegionLabel = false; return }
                // Détails : Bar, Beat… (réglables pas à pas) ; Position / Length (résumés) en lecture seule.
                if !desc.isEmpty {
                    var actions: CFArray?
                    AXUIElementCopyActionNames(e, &actions)
                    let steps = ((actions as? [String]) ?? []).contains(kAXIncrementAction)
                    rows.append(Inspector13Row(label: desc, kind: steps ? "stepper" : "readonly", control: e, value: value))
                }
            case "AXCheckBox":
                rows.append(Inspector13Row(label: desc, kind: "checkbox", control: e, value: value))
            case "AXButton":
                if value == "Expanded" || value == "Collapsed" {
                    if value == "Collapsed" { collapsed.append(e) }
                    return
                }
                if let parts = splitLabel13(desc) {
                    rows.append(Inspector13Row(label: parts.label, kind: "button", control: e, value: parts.value))
                } else if !desc.isEmpty {
                    rows.append(Inspector13Row(label: desc, kind: "readonly", control: e, value: value))   // Color
                }
            case "AXGroup":
                if depth < 3 { for c in children(e) { visit(c, depth + 1) } }
            default:
                break
            }
        }
        for c in children(group) { visit(c, 1) }
        return (title, rows, collapsed)
    }

    /// Les en-têtes de section du bloc, dans l'ordre affiché.
    static func regionHeaders13(_ main: AXUIElement) -> [AXUIElement] {
        guard let group = regionGroup13(main) else { return [] }
        return collectLimited(group, maxDepth: 3) { str($0, kAXRoleAttribute) == "AXButton" && ["Expanded", "Collapsed"].contains(str($0, kAXValueAttribute)) }
    }

    /// Déplie toutes les sections repliées (plusieurs passes : une section dépliée en révèle d'autres). Rend chaque en-tête
    /// déplié par son nom et son rang parmi les en-têtes du même nom (« More » existe deux fois : General et Quantize).
    static func expandRegionSections13(_ main: AXUIElement) async -> [(name: String, rank: Int)] {
        var opened: [(name: String, rank: Int)] = []
        for _ in 0..<12 {   // une section par tour (au plus 6 relevées sur Logic 13.0)
            let headers = regionHeaders13(main)
            guard let header = headers.first(where: { str($0, kAXValueAttribute) == "Collapsed" }) else { break }
            let name = str(header, kAXDescriptionAttribute)
            let rank = headers.filter { str($0, kAXDescriptionAttribute) == name }.firstIndex { CFEqual($0, header) } ?? 0
            opened.append((name, rank))
            press(header)
            try? await Task.sleep(for: .milliseconds(250))
        }
        return opened
    }

    /// Replie ce qui a été déplié, du dernier au premier, en retrouvant chaque en-tête par son nom et son rang.
    static func collapseRegionSections13(_ main: AXUIElement, _ opened: [(name: String, rank: Int)]) async {
        for item in opened.reversed() {
            let same = regionHeaders13(main).filter { str($0, kAXDescriptionAttribute) == item.name }
            guard same.indices.contains(item.rank), str(same[item.rank], kAXValueAttribute) == "Expanded" else { continue }
            press(same[item.rank])
            try? await Task.sleep(for: .milliseconds(200))
        }
    }

    static func regionInspector13Command(app: AXUIElement, main: AXUIElement, command: String, params: [String: Value], shownByUs: Bool, regionName: String) async -> CallTool.Result {
        let setting = command == "region_set"
        let opened = await expandRegionSections13(main)
        func done(_ r: CallTool.Result) async -> CallTool.Result {
            await collapseRegionSections13(main, opened)
            return r
        }
        guard let insp = regionInspector13(main) else {
            return await done(fail("inspector_not_found", "the Region inspector is not readable (Inspector panel hidden, or no region selected)"))
        }
        // Revue du 10/11/2026 : l'inspecteur écrit dans TOUTE la sélection ; on n'écrit que si son titre est le nom demandé, seul.
        if setting, !regionName.isEmpty, insp.title != regionName {
            return await done(fail("selection_not_exclusive", "the Region inspector shows '\(insp.title)', not '\(regionName)' alone (other regions are still selected, perhaps outside the visible area): nothing written. Use select {none: true}, then try again."))
        }
        var base: [String: Any] = ["tool": toolName, "command": command, "inspected": insp.title, "logic": "13"]
        if shownByUs { base["note"] = "the Inspector panel was hidden: it is now shown" }
        if !setting {
            base["params"] = insp.rows.map { ["param": $0.label, "kind": $0.kind == "button" ? "menu_or_number" : $0.kind, "value": $0.value] as [String: Any] }
            base["note13"] = "Logic 13: checkboxes, menus (Quantize, Q-Algorithm, Pitch Source, Dynamics, Gate Time, Score) and position / length steps (Bar, Beat, Bars…) can be set; the number fields (Transpose, Velocity Offset, Delay, Q-Swing…) cannot be set by this server yet"
            return await done(ok(base))
        }
        let wanted = stringParam(params, "param", "name")
        guard !wanted.isEmpty else { return await done(fail("invalid_params", "region_set requires param (see region_get) and value | on | option")) }
        guard let row = insp.rows.first(where: { canon($0.label) == canon(wanted) }) else {
            return await done(fail("param_not_found", "no Region inspector parameter named '\(wanted)'. Parameters: " + insp.rows.map(\.label).joined(separator: ", ")))
        }
        base["param"] = row.label; base["before"] = row.value
        func reread() -> String { regionInspector13(main)?.rows.first { $0.label == row.label }?.value ?? "" }
        switch row.kind {
        case "checkbox":
            guard let on = boolParamOrNil(params, "on", "value") else { return await done(fail("invalid_params", "'\(row.label)' is a checkbox: give on: true | false")) }
            base["kind"] = "checkbox"
            if (row.value == "1") != on { press(row.control); try? await Task.sleep(for: .milliseconds(350)) }
            let after = reread()
            base["after"] = after
            return await done((after == "1") == on ? ok(base) : unverified(base.merging(["hint": "the checkbox did not read back the requested state"]) { $1 }))
        case "stepper":
            guard let target = intParamOrNil(params, "value") else { return await done(fail("invalid_params", "'\(row.label)' needs value (a whole number)")) }
            base["kind"] = "stepper"
            var current = Int(row.value) ?? Int.min
            var guardN = 0
            while current != Int.min, current != target, guardN < 400 {
                let step = target > current ? kAXIncrementAction : kAXDecrementAction
                guard let control = regionInspector13(main)?.rows.first(where: { $0.label == row.label })?.control else { break }
                _ = AXUIElementPerformAction(control, step as CFString)
                try? await Task.sleep(for: .milliseconds(40))
                let next = Int(reread()) ?? Int.min
                if next == current { break }   // butée : la valeur ne bouge plus
                current = next
                guardN += 1
            }
            let after = reread()
            base["after"] = after
            return await done(Int(after) == target ? ok(base) : unverified(base.merging(["hint": "the value stopped at \(after) (limit reached, or Logic refused the step)"]) { $1 }))
        case "button":
            // Un appui ouvre un menu (Quantize…) ; sur un champ numérique il ne se passe rien.
            if await keyboardBusy() { return await done(fail("user_busy", busyHint)) }
            press(row.control)
            guard let root = await visibleMenu(near: row.control, app: app) else {
                return await done(fail("not_settable_on_logic13", "'\(row.label)' is a number field of the Logic 13 Region inspector: it does not accept Accessibility, clicks or keys from this server yet. Set it by hand in the inspector (nothing was changed)"))
            }
            base["kind"] = "menu"
            let option = segments(stringParam(params, "option", "value"))
            let origin = MenuOrigin.local(menu: row.label, window: "Region inspector")
            let outcome = await walkOpenMenu(root: root, app: app, path: option, origin: origin, confirmed: true, listOnly: option.isEmpty)
            switch outcome {
            case let .failure(code, hint): return await done(fail(code, hint))
            case let .listed(entries): return await done(ok(base.merging(["options": entries]) { $1 }))
            case .pressed:
                try? await Task.sleep(for: .milliseconds(400))
                let after = reread()
                base["after"] = after
                // Logic 13 abrège certaines valeurs dans le champ (« Beats » pour « On + Align Bars and Beats », 07/12/2026) :
                // le menu rouvert dit quelle entrée est cochée, et c'est elle qui fait foi.
                if canon(after) != canon(option.last ?? ""), after != row.value, !(await keyboardBusy()),
                   let fresh = regionInspector13(main)?.rows.first(where: { $0.label == row.label })?.control {
                    press(fresh)
                    if let reopened = await visibleMenu(near: fresh, app: app),
                       case let .listed(entries) = await walkOpenMenu(root: reopened, app: app, path: [], origin: origin, confirmed: true, listOnly: true),
                       let checked = entries.first(where: { ($0["checked"] as? Bool) == true })?["title"] as? String,
                       canon(checked) == canon(option.last ?? "") {
                        return await done(ok(base.merging(["checked_in_menu": checked]) { $1 }))
                    }
                }
                return await done(canon(after) == canon(option.last ?? "") ? ok(base)
                    : unverified(base.merging(["hint": after == row.value ? "the menu still shows the previous value" : "the menu reads '\(after)', not '\(option.last ?? "")'"]) { $1 }))
            }
        default:
            return await done(fail("read_only", "'\(row.label)' is read only here (\(row.value))"))
        }
    }
}
