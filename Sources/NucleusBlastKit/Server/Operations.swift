import Foundation
import MCP

/// L'inventaire des opérations (06/12/2026).
///
/// Une commande regroupe souvent plusieurs gestes : `marker` liste, crée, renomme, déplace, supprime et va à un marqueur.
/// Les autres serveurs comptent ces gestes un par un, et comptent à part la lecture d'un réglage et son écriture. Pour qu'un
/// chiffre puisse se comparer, chaque commande déclare ici ses opérations, avec la même règle :
///
/// - une opération = une demande distincte : une chose que Logic fait, ou une chose qu'il dit ;
/// - lire un réglage et le régler sont deux opérations (`fader` : read, set) ; l'opération s'appelle « read » quand elle lit
///   le réglage même que la commande écrit, ce qui permet de donner aussi le compte « une fois par réglage » ;
/// - une option qui change seulement la manière (dry_run, un format, un chemin, une valeur) n'ajoute rien ;
/// - une commande générique compte une fois, quel que soit le nombre de cibles qu'elle atteint (`panel`, `control_bar`,
///   `menu`, `region_set`, les messages MMC) : un nom de cible n'est jamais compté.
///
/// Le total est donné par `help {}` et la liste par `help {topic: 'operations'}` : il n'est écrit nulle part à la main, et un
/// test vérifie que le README dit le même nombre.
extension Nucleus {
    static let operations: [String: [String]] = [
        // Pour commencer
        "help": ["help"], "batch": ["run"], "trace": ["show", "clear"], "support": ["report", "save_report"], "health": ["check"],
        "project": ["describe", "new", "open", "save", "save_as", "close", "switch"],
        "app": ["state", "launch", "quit"],
        "project_audit": ["audit"], "project_cleanup": ["plan", "apply"],
        "tracks": ["list"], "track_select": ["select"], "track_stack": ["read", "open_close"],
        "template": ["list", "preview", "open", "add_to_project"],
        // Transport, temps, affichage
        "transport": ["state", "play", "stop", "pause", "rewind", "forward", "start"],
        "record": ["state", "start", "stop"], "control_bar": ["list", "switch"], "goto": ["goto"],
        "cycle": ["read", "on_off", "set_range", "from_selection"], "tempo": ["read", "set"],
        "tempo_event": ["list", "create", "set", "move", "delete"],
        "marker": ["list", "create", "rename", "move", "delete", "goto"],
        "zoom": ["read", "set", "fit"], "panel": ["read", "show_hide"],
        // Pistes et régions
        "new_tracks": ["audio", "software_instrument", "external_midi", "pattern", "session_player"],
        "track_delete": ["delete"], "track_rename": ["rename"], "track_duplicate": ["duplicate"],
        "edit": ["cut", "copy", "paste", "paste_at_original_position", "delete", "select_all", "split", "split_at_locators", "join",
                 "join_per_track", "duplicate", "move_to_playhead", "bounce_in_place", "normalize", "step_input"],
        "track_sort": ["sort"], "select": ["list", "select"],
        "region_get": ["inspect"], "region_notes": ["read_notes"], "region_set": ["write"], "region_move": ["move"], "region_resize": ["resize"],
        "region_menu": ["mute", "open_stem_splitter"], "stem_split": ["split"], "automation_points": ["create"],
        "session_player": ["read", "set", "regenerate"], "library": ["browse", "load", "scan"],
        "instrument": ["load"], "patch_save": ["save"],
        // Mixer et routage
        "mixer": ["overview"], "fader": ["read", "set"], "pan": ["read", "set"], "mute": ["read", "set"], "solo": ["read", "set"],
        "arm": ["read", "set", "only"], "input_monitoring": ["read", "set"], "automation_mode": ["read", "set"],
        "sends": ["list"], "send": ["route"], "send_level": ["set"],
        "output": ["read", "set"], "input": ["read", "set"], "strip_menu": ["browse"], "strip_setting": ["load"],
        // Plug-ins
        "insert": ["add", "replace", "remove"], "plugin_list": ["list"], "eq_band": ["read", "set"], "open": ["open"], "close": ["close"],
        "view": ["switch"], "params": ["list"], "set": ["write"], "options": ["list"], "preset_menu": ["browse"],
        "preset": ["load"], "preset_save": ["save"], "sidechain": ["read", "set"],
        // MIDI, import, bounce, export, mesure
        "midi": ["ports", "note", "chord", "cc", "program", "pitch_bend", "aftertouch", "sysex", "play", "step", "mmc", "panic"],
        "import_stems": ["import"], "import_audio": ["import"], "import_midi": ["import"], "export_midi": ["export"],
        "sequence": ["write"], "bounce": ["bounce"], "audio_analyze": ["measure", "spectrum", "eq_suggestions", "compare"],
        "export_tracks": ["export"],
        // Menus, dialogues, raccourcis, gestes
        "find": ["search"], "menu_list": ["list"], "menu": ["press"], "local_menu": ["list", "press"],
        "context_menu": ["list", "press"], "dialog": ["describe", "set", "press", "close"], "key_command": ["send"],
        "undo": ["read", "undo"], "redo": ["read", "redo"], "mouse": ["click", "double_click", "drag"],
    ]

    /// Le nombre d'opérations de toutes les commandes du registre.
    static var operationCount: Int { registry.reduce(0) { $0 + (operations[$1.name]?.count ?? 0) } }

    /// Le même compte quand la lecture d'un réglage et son écriture ne font qu'un (la règle la plus sévère).
    static var operationCountOncePerControl: Int {
        operationCount - registry.filter { (operations[$0.name] ?? []).contains("read") }.count
    }

    /// L'inventaire des menus et des raccourcis de Logic livré avec le serveur : combien d'entrées, et où.
    static func inventoryCounts() -> (entries: Int, menuBar: Int, keyCommands: Int, otherMenus: Int) {
        let index = commandIndex()
        // L'inventaire livré nomme ses lieux en anglais ; celui de l'atelier garde les siens.
        let bar = index.filter { $0.place.hasPrefix("Logic Pro menu bar") || $0.place.hasPrefix("Barre de menus de Logic Pro") }.count
        let keys = index.filter { $0.place.hasPrefix("Key Commands") }.count
        return (index.count, bar, keys, index.count - bar - keys)
    }

    static let operationRule = "one operation is one distinct request: one thing Logic does, or one thing it tells. Reading a control and setting it are two operations, as in other servers; an option that only changes how (dry_run, a format, a path, a value) adds nothing; a generic command counts once whatever the number of targets it reaches (panel, control_bar, menu, region_set, MMC messages): the name of a target is never counted"

    /// `help {topic: 'operations'}` : chaque commande avec ses opérations, par domaine, et la règle de compte.
    static func operationsReport() -> CallTool.Result {
        let domains: [[String: Any]] = CommandDomain.allCases.map { domain in
            let specs = registry.filter { $0.domain == domain }
            return ["domain": domain.rawValue, "title": domain.title,
                    "operations": specs.reduce(0) { $0 + (operations[$1.name]?.count ?? 0) },
                    "commands": specs.map { ["command": $0.name, "operations": operations[$0.name] ?? []] as [String: Any] }]
        }
        let inventory = inventoryCounts()
        var o: [String: Any] = ["tool": toolName, "command": "help", "topic": "operations", "count": operationCount, "commands": registry.count,
                                "count_once_per_control": operationCountOncePerControl,
                                "domains": domains, "rule": operationRule,
                                "count_once_per_control_note": "the same list when reading a control and setting it are counted once",
                                "note": "an operation is called as \(toolName) {command, params}: help {command: 'name'} gives the parameters of each"]
        if inventory.entries > 0 {
            o["beyond"] = ["logic_inventory_entries": inventory.entries, "menu_bar_items": inventory.menuBar, "key_commands": inventory.keyCommands,
                           "local_and_right_click_menu_items": inventory.otherMenus,
                           "note": "what has no operation of its own is still within reach: find searches this inventory of Logic's menu items and key commands, and menu, local_menu, context_menu and key_command press one by its name. These are not counted as operations"] as [String: Any]
        }
        return ok(o)
    }
}
