import AppKit
import ApplicationServices
import Foundation
import MCP

/// Vues d'ensemble et déplacements relatifs.
///
/// - `mixer {}` : toutes les tranches d'un coup (niveau en dB, pan, mute, solo, plug-ins, sortie).
/// - `transport {}` lit l'état ; `transport {action: pause | rewind | forward | start}` complète play et stop.
/// - `goto {bars: ±n}` déplace la tête de lecture par rapport à sa position.
extension Nucleus {
    /// Mesure où se trouve la tête de lecture, lue dans l'affichage de position.
    static func currentBar(_ main: AXUIElement) -> Int? {
        guard let bar = positionSlider(main, "bar") else { return nil }
        return Int(str(bar, kAXValueAttribute)) ?? (attr(bar, kAXValueAttribute) as? Int)
    }

    static func transportState(_ main: AXUIElement) -> [String: Any] {
        var o: [String: Any] = ["playing": isPlaying(main) ?? NSNull(), "recording": isRecording(main) ?? NSNull(), "position": positionText(main)]
        if let tempo = controlBar(main, "Tempo") {
            o["tempo"] = Double(str(tempo, kAXValueAttribute)) ?? (attr(tempo, kAXValueAttribute) as? Double) ?? NSNull()
        }
        if let cycle = controlBar(main, "Cycle", roles: ["AXCheckBox"]) { o["cycle_on"] = (attr(cycle, kAXValueAttribute) as? Int) == 1 }
        for name in ["Metronome Click", "Count In", "Replace", "Autopunch", "Solo"] {
            if let box = controlBar(main, name, roles: ["AXCheckBox"]), let v = attr(box, kAXValueAttribute) as? Int {
                o[name.lowercased().replacingOccurrences(of: " ", with: "_")] = v == 1
            }
        }
        return o
    }

    /// Déplacement relatif de la tête de lecture, en mesures entières, relu.
    static func moveBars(_ main: AXUIElement, by delta: Int, command: String, action: String) async -> CallTool.Result {
        guard let from = currentBar(main) else { return fail("position_unreadable", "the bar display could not be read in the control bar") }
        let target = min(max(from + delta, 1), 9999)
        let reached = await gotoBar(main, bar: target, beat: 1)
        let o: [String: Any] = ["tool": toolName, "command": command, "action": action, "from_bar": from, "requested": "\(target).1",
                                "position": reached.position, "playing": isPlaying(main) ?? NSNull()]
        return reached.ok ? ok(o) : unverified(o.merging(["hint": "the position display did not read back the requested bar"]) { $1 })
    }

    // MARK: - mixer

    static func mixerOverviewCommand(main: AXUIElement) -> CallTool.Result {
        let strips = fastMixerStrips()
        guard !strips.isEmpty else {
            return fail("mixer_not_visible", "the Mixer is not visible: call panel {name: 'Mixer', on: true} first")
        }
        let names = strips.map { str($0, kAXDescriptionAttribute) }
        let headers = Logic.trackHeaders(main)
        let ordersAgree = stripsFollowTrackOrder(stripNames: names, trackNames: headers.map { Logic.trackName(fromLabel: str($0, kAXDescriptionAttribute)) })
        var rows: [[String: Any]] = []
        var unread = 0
        for (index, strip) in strips.enumerated() {
            let name = names[index]
            var row: [String: Any] = ["track": index, "strip": name]
            let kids = children(strip)
            func child(_ description: String) -> AXUIElement? { kids.first { str($0, kAXDescriptionAttribute) == description } }
            // Niveau : la valeur du fader, traduite en dB par la loi mesurée.
            if let fader = child("volume fader"), let raw = num(fader, kAXValueAttribute), num(fader, kAXMaxValueAttribute) == Double(faderLaw.count - 1),
               raw >= 0, Int(raw) < faderLaw.count {
                let db = faderLaw[Int(raw)]
                row["db"] = db.isInfinite ? "-inf" as Any : (db * 10).rounded() / 10
            }
            if let pan = child("pan"), let value = num(pan, kAXValueAttribute) { row["pan"] = Int(value) }
            // Mute et solo : l'en-tête de piste du même nom et du même rang (toujours à jour), sinon le bouton s'il est visible.
            let sameStrips = strips.indices.filter { names[$0] == name }
            let sameHeaders = headers.filter { Logic.trackName(fromLabel: str($0, kAXDescriptionAttribute)) == name }
            let header: AXUIElement? = sameHeaders.count == sameStrips.count && (sameStrips.count == 1 || ordersAgree)
                ? sameStrips.firstIndex(of: index).map { sameHeaders[$0] } : nil
            for (key, box, button) in [("mute", "Mute", "mute"), ("solo", "Solo", "solo"), ("armed", "Record Enable", "record")] {
                if let header, let check = children(header).first(where: { str($0, kAXRoleAttribute) == "AXCheckBox" && str($0, kAXDescriptionAttribute) == box }),
                   let value = attr(check, kAXValueAttribute) as? Int {
                    row[key] = value == 1
                } else if let b = child(button), isVisibleInWindow(b) {
                    let v = str(b, kAXValueAttribute).lowercased()
                    if v == "on" || v == "1" { row[key] = true } else if v == "off" || v == "0" { row[key] = false }
                } else if key != "armed" {
                    unread += 1
                }
            }
            if let header, let i = Logic.trackIndex(fromLabel: str(header, kAXDescriptionAttribute)) { row["track_list_index"] = i }
            let slots = Logic.insertSlots(of: strip).filter(\.occupied)
            row["inserts"] = slots.map { ["slot": $0.index, "name": $0.name ?? "?"] as [String: Any] }
            if let output = outputButton(strip) { row["output"] = str(output, kAXDescriptionAttribute) }
            // Une tranche d'instrument se reconnaît à son emplacement d'effet MIDI ; son instrument est donné quand il est lu.
            let instrument = instrumentSlot(of: strip)
            switch instrument {
            case .loaded(let instrumentName): row["instrument"] = instrumentName
            case .empty: row["instrument"] = NSNull()
            case .unknown: row["instrument"] = "not read (out of view: make the Mixer taller)"
            case .notAnInstrument: break
            }
            row["kind"] = child("bounce") != nil ? "output" : (child("dim") != nil ? "master"
                : (instrument != .notAnInstrument || kids.contains { str($0, kAXRoleAttribute) == "AXGroup" && str($0, kAXDescriptionAttribute) == "input" } ? "instrument"
                : (child("record") != nil ? "audio" : "aux")))
            rows.append(row)
        }
        var o: [String: Any] = ["tool": toolName, "command": "mixer", "count": rows.count, "strips": rows]
        if !ordersAgree {
            o["order_warning"] = "the mixer strips are not in the order of the track list (seen after an undone track sort): strips that share a name are not matched to a track"
        }
        if unread > 0 {
            o["note"] = "\(unread) mute / solo states are not given: those strips have no track header and their buttons are off screen (make the mixer taller)"
        }
        return ok(o)
    }
}
