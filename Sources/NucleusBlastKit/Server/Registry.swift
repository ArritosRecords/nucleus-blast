import Foundation
import MCP

// Nucleus Blast · le registre des commandes.
// Une seule table dit tout d'une commande : son domaine, ce qu'elle fait en une ligne, ses paramètres, si elle modifie
// le projet, si elle doit attendre un clavier calme, et quelle fonction la sert. La description de l'outil, la commande
// `help` et l'aiguillage en sortent : rien n'est écrit deux fois.

/// Les familles de commandes, dans l'ordre où un producteur les rencontre.
enum CommandDomain: String, CaseIterable {
    case start, transport, tracks, mixer, plugins, files, menus

    var title: String {
        switch self {
        case .start: return "Start here"
        case .transport: return "Transport, time and view"
        case .tracks: return "Tracks and regions"
        case .mixer: return "Mixer and routing"
        case .plugins: return "Plug-ins"
        case .files: return "Import, bounce, export"
        case .menus: return "Any menu, dialog, key command, gesture"
        }
    }
}

struct CommandSpec {
    let name: String
    let domain: CommandDomain
    /// Ce que fait la commande, en une ligne.
    let summary: String
    /// Ses paramètres et ce qu'il faut savoir pour s'en servir.
    let usage: String
    /// Vrai si la commande peut modifier le projet ou écrire un fichier (elle demande alors `confirmed: true`, sauf mention).
    let changes: Bool
    /// Vrai si elle ouvre un menu de Logic : un menu ouvert capte le clavier de l'utilisateur, on attend donc qu'il soit calme.
    let waitsForQuietKeyboard: Bool
    let run: (_ command: String, _ params: [String: Value]) async -> CallTool.Result
    /// Quand `confirmed: true` est exigé. Appliqué à l'entrée des appels pour `.always` et `.whenGiven` ; les commandes
    /// `.inCommand` le contrôlent elles-mêmes (elles savent distinguer leur lecture de leur écriture).
    let confirmation: Confirmation

    enum Confirmation {
        /// Jamais : la commande lit, ou ne règle que l'affichage, le transport, la sélection.
        case never
        /// Toujours.
        case always
        /// Quand l'un de ces paramètres est donné (sans eux la commande lit).
        case whenGiven([String])
        /// Contrôlé par la commande elle-même, pour ses écritures.
        case inCommand
    }

    var needsConfirmation: Bool { if case .never = confirmation { return false }; return true }

    init(_ name: String, _ domain: CommandDomain, _ summary: String, changes: Bool = false, quiet: Bool = false,
         confirm: Confirmation? = nil, usage: String,
         run: @escaping (_ command: String, _ params: [String: Value]) async -> CallTool.Result) {
        // Par défaut : une commande qui peut modifier le projet contrôle elle-même sa confirmation ; une autre n'en veut pas.
        self.confirmation = confirm ?? (changes ? .inCommand : .never)
        self.name = name
        self.domain = domain
        self.summary = summary
        self.usage = usage
        self.changes = changes
        self.waitsForQuietKeyboard = quiet
        self.run = run
    }
}

extension Nucleus {
    /// Nom de l'outil annoncé aux clients MCP.
    static let toolName = "logic"
    /// Anciens noms encore acceptés à l'appel (documents et scripts d'avant le serveur natif).
    static let toolAliases: Set<String> = ["logic_fx"]
    /// Anciens noms de commandes, servis par la commande d'aujourd'hui.
    static let commandAliases: [String: String] = ["presets": "preset_menu"]

    // Les fonctions qui servent chaque famille.
    private static let project: (String, [String: Value]) async -> CallTool.Result = { await projectCommand(command: $0, params: $1) }
    private static let generic: (String, [String: Value]) async -> CallTool.Result = { await genericCommand(command: $0, params: $1) }
    private static let arrange: (String, [String: Value]) async -> CallTool.Result = { await arrangeCommand(command: $0, params: $1) }
    private static let production: (String, [String: Value]) async -> CallTool.Result = { await productionCommand(command: $0, params: $1) }
    private static let control: (String, [String: Value]) async -> CallTool.Result = { await controlCommand(command: $0, params: $1) }
    private static let routing: (String, [String: Value]) async -> CallTool.Result = { await routingCommand(command: $0, params: $1) }
    private static let plugin: (String, [String: Value]) async -> CallTool.Result = { await pluginCommand(command: $0, params: $1) }
    private static let strip: (String, [String: Value]) async -> CallTool.Result = { await stripSettingCommand(command: $0, params: $1) }

    static let registry: [CommandSpec] = [
        // MARK: Start here
        CommandSpec("help", .start, "List the commands, or explain one.",
                    usage: "help {} lists every command by domain with one line each. help {command: 'bounce'} gives its parameters. help {domain: 'mixer'} details a whole domain (start | transport | tracks | mixer | plugins | files | menus). help {topic: 'recipes'} lists the usual sequences of calls (first look, audit and tidy, bounce, export, record a take…); help {topic: 'recipes', recipe: 'bounce_ready'} gives the steps of one.",
                    run: { _, params in helpCommand(params: params) }),
        CommandSpec("batch", .start, "Run several commands in a row, stopping at the first one that does not succeed.", changes: true,
                    usage: "batch {steps: [{command: 'name', params: {…}}, …], dry_run?: false, continue_on_error?: false}. 30 steps at most. Every step is checked before the first one runs (known command, confirmed: true where its command needs it, given in that step's params). dry_run: true only returns the plan. A step that fails, or changes the project without reading its result back, stops the batch; the steps after it are not run and nothing is undone automatically.",
                    run: { _, params in await batchCommand(params: params) }),
        CommandSpec("trace", .start, "Show what the server did lately: each call, its parameters, result and duration.",
                    usage: "trace {limit?: 20, failures?: false} is read-only; newest last. trace {clear: true, confirmed: true} erases the journal. The journal is also kept in a file on this Mac (its path is returned).",
                    run: { _, params in traceCommand(params: params) }),
        CommandSpec("support", .start, "Gather what to attach to a request for help: health, recent calls, recent failures.", changes: true,
                    usage: "support {} is read-only. save: true and confirmed: true also write the report to the Desktop. Read it before sharing: recent calls show their parameters.",
                    run: { _, params in supportCommand(params: params) }),
        CommandSpec("health", .start, "Check permissions, Logic's edition, version and language, and the project window.",
                    usage: "health {} is read-only. `ready: true` means every command can work; otherwise `problems` says what to fix (Accessibility permission, Logic not running, interface not in English, a Logic alert open).",
                    run: project),
        CommandSpec("project", .start, "Read the project, or create, open, save, close a project, or switch between open projects.", changes: true,
                    usage: "project {} reads: name, file, tempo, play state, visible tracks and regions, and the other open projects. project {action: 'new', type?: 'audio' | 'midi' | 'session_player', kind?, count?: 1..16, name?: 'Song', in?: '~/Desktop', confirmed: true} creates a project in ONE call: with type / count its first tracks are created (e.g. 12 audio tracks), with name it is saved as a project folder <in>/<name>/<name>.logicx (in defaults to the Desktop; an existing folder is never overwritten). Works from Logic's 'Choose a Project' window too. Without them Logic's New Track sheet is returned: fill it with new_tracks (which takes the open sheet), never Cancel it (Logic would close the new project). A new project is untitled: save it where it belongs with save_as. project {action: 'open', path: '/…/Song.logicx', confirmed: true} opens a project without any file panel. project {action: 'save', confirmed: true} saves and proves it by the file's write time. project {action: 'save_as', path: '/…/New Name.logicx', confirmed: true} saves under a new name and place, never over an existing file (when Logic's panel writes elsewhere, the project is closed, moved to path and reopened). project {action: 'close', name: 'exact current project name', unsaved?: 'save' | 'discard', confirmed: true} closes it; without unsaved, Logic's save question is returned. project {action: 'switch', name} makes another open project the one commands act on.",
                    run: project),
        CommandSpec("app", .start, "Tell whether Logic Pro is running, launch it, or quit it.", changes: true,
                    usage: "app {} reads: running, version, open projects. app {action: 'launch'} starts Logic Pro without taking the keyboard and waits until it answers. app {action: 'quit', confirmed: true} asks Logic to quit; if a project has unsaved changes, Logic's question is returned and never answered.",
                    run: project),
        CommandSpec("project_audit", .start, "Go round the project before a bounce or an export: what would go wrong, and what to tidy.",
                    usage: "project_audit {markers?: true} is read-only. Returns status (clean | attention | blocked), findings (code, severity info | warn | blocker, area, message, tracks) and cleanup steps: forgotten solos, armed tracks, duplicate or default track names, empty tracks, MIDI regions without an instrument, an open dialog, a project never saved, cycle on, no markers. Plug-ins and instruments are read only when the Mixer is shown. markers: true opens the Marker List for a moment to read it.",
                    run: { await analysisCommand(command: $0, params: $1) }),
        CommandSpec("project_cleanup", .start, "List the tidy-up steps of the project, or apply one.", changes: true,
                    usage: "project_cleanup {} (or action: 'plan') lists the steps the project needs now, read-only. project_cleanup {action: 'apply', step: '<id>', confirmed: true} applies one: clear_solo, clear_arm, show_mixer, rename_default_names and rename_duplicates_<name> (both with names: {\"<track index>\": \"new name\"}). The plan is rebuilt at each call, so only a step the project still needs can run; review_empty_tracks and plan_markers are decisions, returned with the command to run by hand.",
                    run: { await analysisCommand(command: $0, params: $1) }),
        CommandSpec("tracks", .start, "List the tracks: index, name, selected, mute, solo, regions with their bars.",
                    usage: "tracks {} is read-only. `index` is 0-based and is the `track_index` of regions. Only tracks shown in the track list are listed.",
                    run: project),
        CommandSpec("track_select", .start, "Select one track, or several, without bringing Logic to the front.", changes: false,
                    usage: "track_select {index: 0-based position in the track list | number: 1-based | name: exact track name}, or {indexes: [0, 2, 3]} | {names: ['Kick', 'Bass']} for several (e.g. before Track > Create Track Stack…). Selects those tracks and only them, then reads the selection back (index is not the mixer strip index that mixer commands call track). Several commands act on the selected track (instrument, import_audio).",
                    run: project),

        CommandSpec("track_stack", .start, "Read, open or close one Track Stack by its arrow.", changes: false,
                    usage: "track_stack {index | name} reads whether the stack is open. track_stack {index | name, open: true | false} shows or hides its subtracks (read back), without mouse and without bringing Logic to the front. A closed stack keeps tracks {} short: a Drum Machine Designer kit alone holds 16 to 29 subtracks. The main track of a stack is selected together with its subtracks (track_select says so).",
                    run: project),

        // MARK: Transport, time and view
        CommandSpec("transport", .transport, "Read the transport, play, stop, pause, or step the playhead, without bringing Logic to the front.", changes: false,
                    usage: "transport {} reads: playing, recording, position, tempo, cycle, metronome, count-in. transport {action: 'play' | 'stop' | 'pause'} presses the control-bar button and reads the play state back (Logic has no separate pause: stop leaves the playhead where it is). transport {action: 'rewind' | 'forward', bars?: 1} moves the playhead by whole bars; transport {action: 'start'} goes to bar 1.",
                    run: control),
        CommandSpec("record", .transport, "Start or stop recording, and tell what was recorded.", changes: true,
                    usage: "record {} reads: recording or not, armed tracks, selected track. record {action: 'start', confirmed: true} starts (Logic records on the armed tracks, or on the selected one; the song plays out loud; a count-in may run first; with Cycle on it starts at the cycle start, not at the playhead). record {action: 'stop'} stops and lists the new regions. A Logic question before recording is returned, never answered.",
                    run: control),
        CommandSpec("control_bar", .transport, "List or set the control-bar switches: metronome, count-in, replace, autopunch, solo…",
                    usage: "control_bar {} lists every control shown in the control bar with its state. control_bar {name: 'Metronome Click' | 'Count In' | 'Replace' | 'Autopunch' | 'Solo' | …} reads one. Add on: true | false (or toggle: true) to set it, without bringing Logic to the front; read back. Play, Record and Cycle have their own commands.",
                    run: control),
        CommandSpec("goto", .transport, "Move the playhead to a bar (and beat), or by a number of bars.",
                    usage: "goto {bar: 9, beat?: 1} or goto {bars: -4} (relative to the playhead). Steps the position display, no keystroke, read back.", run: control),
        CommandSpec("cycle", .transport, "Read or set the cycle (loop) range.", changes: true,
                    usage: "cycle {} reads on/off and its bars. cycle {on: true | false} | {selection: true} (locators from the selected regions) | {start: 5, end: 13} (drags the cycle edges in the ruler), each with confirmed: true.",
                    run: arrange),
        CommandSpec("tempo", .transport, "Read or set the project tempo.", changes: true,
                    usage: "tempo {} reads. tempo {bpm: 124, confirmed: true} writes the tempo display without bringing Logic to the front. From 5 to 990. A decimal tempo (bpm: 123.63, up to 4 decimals) is written digit by digit in the Tempo List, opened and closed for the call, and read back there.",
                    run: arrange),
        CommandSpec("tempo_event", .transport, "List, create, change, move or delete tempo changes along the song.", changes: true,
                    usage: "tempo_event {} lists. {action: 'create' | 'set', bar, bpm} | {action: 'move', bar, to_bar} | {action: 'delete', bar}, each with confirmed: true. bpm from 5 to 990, up to 4 decimals. The bar-1 event is the project tempo: use tempo.",
                    run: production),
        CommandSpec("marker", .transport, "List, create, rename, move, delete markers, or jump to one.", changes: true,
                    usage: "marker {} lists (bar, name). {action: 'create', bar?, name?} | {action: 'create', markers: [{bar: 1, name: 'Intro'}, {bar: 9, name: 'Verse'}]} (several in one call, much faster than one call each) | {action: 'rename', marker | number | bar, to} | {action: 'move', marker, to_bar} | {action: 'delete', marker}, each with confirmed: true. {action: 'goto', marker} is free. Rename writes the name field without any keystroke; Logic comes to the front for a second.",
                    run: production),
        CommandSpec("zoom", .transport, "Read or set the zoom of the Tracks area, or fit everything in view.",
                    usage: "zoom {} reads the horizontal and vertical zoom sliders with their min and max. zoom {horizontal?: value, vertical?: value} sets them, read back. zoom {fit: true} toggles Logic's zoom-to-fit (selection, or all contents).",
                    run: { await editingCommand(command: $0, params: $1) }),
        CommandSpec("panel", .transport, "Read, show or hide a panel of the main window.", changes: false,
                    usage: "panel {name: 'Mixer' | 'Library' | 'Inspector' | 'Editors' | 'Loop Browser' | 'Browsers' | 'Smart Controls' | 'List Editors' | 'Note Pads' | 'Toolbar' | 'Quick Help'} reads. Add on: true | false to show or hide (read back), or toggle: true to flip. Mixer and Editors share the bottom of the window.",
                    run: control),

        // MARK: Tracks and regions
        CommandSpec("new_tracks", .tracks, "Create tracks (audio, software instrument, Drummer and other Session Players, pattern).", changes: true,
                    usage: "new_tracks {type: 'audio' | 'midi' | 'pattern' | 'session_player', kind?: 'Software Instrument' | 'External MIDI' | 'Drummer' | 'Bass Player' | 'Keyboard Player' | 'Mic or Line' | 'Guitar or Bass', count?: 1..16, open_library?: false, load_default_patch?, confirmed: true}. Fills Track > New Tracks… and returns the created tracks, with created_track_index: the place of the first one in the track list, when Logic shows it selected (use it with arm {track_index}).",
                    run: production),
        CommandSpec("track_delete", .tracks, "Delete one track (and, if you say so, its regions).", changes: true,
                    usage: "track_delete {index: 0-based | number: 1-based | name: exact track name, with_regions?: false, confirmed: true}. Selects the track, presses Track > Delete Track and reads the track list back. A track that holds regions is only deleted with with_regions: true; otherwise Logic's question is cancelled and nothing is deleted.",
                    run: project),
        CommandSpec("track_rename", .tracks, "Rename a track.", changes: true,
                    usage: "track_rename {index | number | name, to: 'new name', confirmed: true}. Selects the track, opens Track > Rename Track and writes the name without any keystroke. Logic comes to the front for a second. The track list is read back.",
                    run: { await trackCommand(command: $0, params: $1) }),
        CommandSpec("track_duplicate", .tracks, "Duplicate a track, with or without its regions.", changes: true,
                    usage: "track_duplicate {index | number | name, with_content?: false, confirmed: true}. Creates a new track right below with the same channel strip settings; with_content: true also copies the regions. The new track is read back.",
                    run: { await trackCommand(command: $0, params: $1) }),
        CommandSpec("edit", .tracks, "Edit regions: cut, copy, paste, delete, split, join, duplicate, move to playhead, bounce in place, normalize.", changes: true,
                    usage: "edit {} lists the actions and the selected regions. edit {action: 'cut' | 'copy' | 'paste' | 'paste_at_original_position' | 'delete' | 'select_all' | 'split' | 'split_at_locators' | 'join' | 'join_per_track' | 'duplicate' | 'move_to_playhead' | 'bounce_in_place' | 'normalize' | 'step_input', regions?: ['exact name', …], confirmed: true}. Works on the selected regions (regions selects them first) and at the playhead (goto first for split, paste, move). Logic comes to the front for a moment. Read back: regions that appeared or disappeared, the selection, the clipboard. bounce_in_place and normalize open Logic's dialog, which is returned for you to fill with dialog. Splitting a MIDI region whose notes cross the split point makes Logic ask what to do with them: give crossing_notes: 'keep' | 'shorten' | 'split' to answer in advance, otherwise the question is returned. copy, select_all and step_input need no confirmed.",
                    run: { await editingCommand(command: $0, params: $1) }),
        CommandSpec("track_sort", .tracks, "Sort the tracks (by name, creation date, channel, used or unused…).", changes: true,
                    usage: "track_sort {by: 'Track Name' | 'Creation Date' | 'Used, Unused' | 'Instrument Name' | 'MIDI Channel' | 'Audio Channel' | 'Output Channel', confirmed: true}. The order before and after is returned; undo puts it back.",
                    run: { await editingCommand(command: $0, params: $1) }),
        CommandSpec("select", .tracks, "List the regions and the selection, or select regions.",
                    usage: "select {} lists visible regions and which are selected. select {regions: ['name', …] | region: 'name', index?, exclusive?: true, all_matches?} selects them (no editor opens), read back. select {none: true} clears the selection.",
                    run: generic),
        CommandSpec("region_get", .tracks, "Read the Region inspector of the selected (or named) region.",
                    usage: "region_get {region?: 'exact name', index?}. Lists every inspector parameter: Mute, Loop, Quantize, Q-Swing, Transpose, Velocity Offset, and Delay, Gain, fades under 'More'.",
                    run: arrange),
        CommandSpec("region_notes", .tracks, "Read the notes of a MIDI region: bar, beat, pitch, length, velocity.",
                    usage: "region_notes {region: 'Pad', index?: 0, limit?: 500}. Lists every note of ONE MIDI region (exact name; index when several regions share it, 0 = highest on screen): bar and beat counted from bar 1 of the project, pitch (60 is C3, as Logic shows it) and its name, length in beats, velocity, and the channel when the region uses several. Also the count, the lowest and highest note, the time signature and the tempo. The notes are read as they play: the region's Transpose and other playback parameters are applied (region_get reads them). Logic exports the region to a temporary MIDI file (File > Export > Selection as MIDI File…), which is read and removed: nothing in the project changes, the region stays selected. Use it before editing a part, or to check what sequence, import_midi or a Session Player wrote. To keep the file, use export_midi.",
                    run: control),
        CommandSpec("region_set", .tracks, "Write one Region inspector parameter (transpose, quantize, loop, gain…).", changes: true,
                    usage: "region_set {region?, index?, param: 'Transpose' | 'Quantize' | 'Loop' | 'Mute' | 'Q-Swing' | 'Velocity Offset' | 'Delay' | 'Gain' | …, value | on | option, confirmed: true}. Opens 'More' when needed. `option` is the item's exact title ('1/8 Triplet (1/12)', '1/16 Swing B'), or a path 'Submenu > Item' when the menu has submenus; region_set {region, param} without option lists the options. Read back.",
                    run: arrange),
        CommandSpec("region_move", .tracks, "Drag a region along the timeline (real, verified mouse gesture).", changes: true,
                    usage: "region_move {region, index?, bars: +2 | to_bar: 9, confirmed: true}. Logic comes to the front; refused while the user types or moves the mouse; the element under the pointer must be the named region. The region is read back. Needs one visible region with whole-bar boundaries to measure the timeline. Go back with undo, never with the opposite gesture (Logic snaps to the grid).",
                    run: arrange),
        CommandSpec("region_resize", .tracks, "Drag a region border (real, verified mouse gesture).", changes: true,
                    usage: "region_resize {region, index?, edge: 'end' | 'start', bars: -1, confirmed: true}. Same rules as region_move. Read back.",
                    run: arrange),
        CommandSpec("region_menu", .tracks, "Mute or unmute a region, or open Stem Splitter, from its right-click menu.", changes: true, quiet: true, confirm: .always,
                    usage: "region_menu {region: 'exact name', index?, item: 'Mute Regions/Cells' | 'Unmute Regions/Cells' | 'Stem Splitter…', confirmed: true}. On Logic 12.3.1 'Mute Regions/Cells' toggles (there is no Unmute item): give the name as shown, ', muted' included, to unmute. Read back on that region. Only these items are pressed. For any other item use context_menu.",
                    run: control),
        CommandSpec("stem_split", .tracks, "Split an audio region into stems (vocals, drums, bass, other…).", changes: true, quiet: true,
                    usage: "stem_split {region: 'exact name', confirmed: true}. Runs Stem Splitter with its current preset and reads back the stem regions it created.",
                    run: control),
        CommandSpec("automation_points", .tracks, "Create automation points at the borders of regions.", changes: true,
                    usage: "automation_points {regions: ['name', …], points?: 1 | 2, confirmed: true}. Selects the regions and creates the points. Sent, not read back.",
                    run: production),
        CommandSpec("session_player", .tracks, "Read or set a Session Player (Drummer, Bass, Keyboard): complexity, intensity, swing, kit pieces.", changes: true,
                    usage: "session_player {region?: 'exact name'} reads the editor: sliders with min and max, Swing Type, patterns, view. To write: {region?, param: 'Complexity' | 'Intensity' | 'Fill Amount' | 'Fill Complexity' | 'Swing', value, swing_type?: '8th' | '16th', view?: 'Main' | 'Details' | 'Manual', toggle?: 'Kick' | 'Snare' | 'Swing lock' | … with on, regenerate?: true, confirmed: true}. Everything is checked before the first write. Regenerate is never reported verified: listen to it. The editor is shown for the time of the command, then the bottom of the window is put back as it was (keep_editor: true leaves it shown).",
                    run: production),
        CommandSpec("library", .tracks, "Browse Logic's Library: categories, folders, patches; load a patch by its path.", changes: true,
                    usage: "library {} reads what the Library shows: filter, columns with their items (folder | patch), and the open path. library {path: 'Synthesizer/Pad'} opens that folder and lists its contents; on a patch it tells that it exists without selecting it (selecting a patch loads it). library {path: 'Synthesizer/Pad/Warm Pad', load: true, confirmed: true} loads the patch on the selected track (select exactly one with track_select): it REPLACES the track's instrument and plug-ins. library {scan: 'panel'} walks every folder of the Library and returns the tree with every patch path (max_folders?: 400, limit?: 1500 paths, save?: true writes it to a file); library {scan: 'disk', find?: 'organ', folder?: 'Instrument/Synthesizer', limit?: 200} lists the patch files on this Mac without Logic; scan: 'both' gives both. If the Library was hidden it is shown for the call and hidden again. The Library lists what fits the selected track. LOGIC 13 has no Library folders: its Browser files sounds by TAGS. library {} gives the sound count, the first names and every tag by group; {path: 'Bass'} or {path: 'Genre/House'} lists the sounds with those tags (tags combine: 'House/Bass'); a last segment that is a sound name checks it ('Bass/Deep Sub Bass'), and load: true, confirmed: true loads it on the selected track; scan: 'panel' lists every sound name and tag (tags: ['Bass'] or by_tag: true, about 3 minutes, for per-tag lists). Filters set by the call are removed afterwards; filters already set are removed and named (browser_filters_removed).",
                    run: { _, params in await libraryCommand(params: params) }),
        CommandSpec("instrument", .tracks, "Load a Library patch by name on the selected track.", changes: true, confirm: .always,
                    usage: "instrument {name: 'Warm Synth Pad', index?: track list position | number? | track_name?, confirmed: true}. REPLACES the track's instrument and patch. With index the track is selected and loaded in one call (nothing is loaded if the selection fails); without it, exactly one track must be selected. Uses the Library search field, no typing (Logic 13: the Browser's 'Name Contains' filter, removed afterwards; filters already set are removed and named in browser_filters_removed); read back on the track's name (Logic names the track after the patch) or the Library header. A drum kit (Drum Machine Designer) adds sub-tracks: track indexes after it shift, read tracks {} again. A Logic question after loading (missing sound pack) is returned, never answered.",
                    run: { _, params in await instrumentCommand(params: params) }),
        CommandSpec("patch_save", .tracks, "Save the sound of one track (instrument, effects, settings) as a Library patch.", changes: true, confirm: .always,
                    usage: "patch_save {name: 'My Pad', index?: track list position | track_name?: 'Pad', confirmed: true}. The track is selected alone, the Library's Save… button is pressed (Logic 13: the Browser's More (…) menu > Save Patch for Selected Track…), the name is written in 'Save Patch as…' and the patch is read back on disk (~/Music/Audio Music Apps/Patches/Instrument/<name>.patch). Nothing is ever overwritten: a name already taken is refused before anything opens. The project does not change; Logic 13 renames the track after the saved patch (reported in track_after). The patch then loads anywhere with instrument {name}. The answer lists the sample files the sound needs (needs).",
                    run: { _, params in await patchSaveCommand(params: params) }),

        // MARK: Mixer and routing
        CommandSpec("mixer", .mixer, "Read the whole mixer at once: level, pan, mute, solo, plug-ins and output of every strip.",
                    usage: "mixer {} is read-only. One row per strip, left to right: track (the mixer index other commands take), strip name, db, pan, mute, solo, armed, inserts with their slot, output, kind, and track_list_index when the strip belongs to a track.",
                    run: control),
        CommandSpec("fader", .mixer, "Read or set a channel strip level, in dB.", changes: true,
                    usage: "fader {strip: 'exact strip name' | track: mixer index} reads. Add db: -6 | '-inf' and confirmed: true to set it. Read back in dB.",
                    run: arrange),
        CommandSpec("pan", .mixer, "Read or set a channel strip pan.", changes: true,
                    usage: "pan {strip | track} reads. Add value: -64..63 (0 = centre) and confirmed: true to set it. Read back.", run: arrange),
        CommandSpec("mute", .mixer, "Read or set a channel strip's mute.", changes: true, confirm: .whenGiven(["on", "enabled", "toggle"]),
                    usage: "mute {track_index: position in the track list} reaches a track by its place in the track list (selected, pressed on its inspector strip, read back in its header), even when several tracks share a name or the Mixer is hidden; a hidden inspector is shown for the call and hidden again. mute {strip | track} reads (from the track header, always up to date). Add on: true | false (or toggle: true) and confirmed: true to set it; read back. When the strip's button is off screen the Mixer is opened in a separate window, used, and closed.",
                    run: generic),
        CommandSpec("solo", .mixer, "Read or set a channel strip's solo.", changes: true, confirm: .whenGiven(["on", "enabled", "toggle"]),
                    usage: "solo {track_index: position in the track list} reaches a track by its place in the track list (selected, pressed on its inspector strip, read back in its header), even when several tracks share a name or the Mixer is hidden; a hidden inspector is shown for the call and hidden again. solo {strip | track} reads. Add on: true | false (or toggle: true) and confirmed: true to set it; read back. Same rules as mute.", run: generic),
        CommandSpec("arm", .mixer, "Read or set a track's record-enable button.", changes: true, confirm: .whenGiven(["on", "enabled", "toggle", "only"]),
                    usage: "arm {track_index: position in the track list} reaches a track by its place in the track list (selected, pressed on its inspector strip, read back in its header), even when several tracks share a name or the Mixer is hidden; a hidden inspector is shown for the call and hidden again. arm {strip | track} reads (from the track header). Add on: true | false (or toggle: true) and confirmed: true to set it; read back. An audio track without an input cannot be armed: Logic's message is returned. arm {strip | track, only: true, confirmed: true} arms that track, then disarms every other one (read back in the track headers; if Logic refuses to arm it, the others are left as they were).",
                    run: generic),
        CommandSpec("input_monitoring", .mixer, "Read or set a track's input monitoring button.", changes: true, confirm: .whenGiven(["on", "enabled", "toggle"]),
                    usage: "input_monitoring {track_index: position in the track list} reaches a track by its place in the track list (selected, pressed on its inspector strip, read back in its header), even when several tracks share a name or the Mixer is hidden; a hidden inspector is shown for the call and hidden again. input_monitoring {strip | track} reads. Add on: true | false (or toggle: true) and confirmed: true to set it; read back.",
                    run: generic),
        CommandSpec("automation_mode", .mixer, "Read or set a strip's automation mode (Read, Touch, Latch, Write).", changes: true,
                    usage: "automation_mode {strip | track} reads. Add mode: 'Read' | 'Touch' | 'Latch' | 'Write' and confirmed: true to set it. Read back.",
                    run: arrange),
        CommandSpec("sends", .mixer, "List a strip's sends: destination, mode, level in dB.", quiet: true,
                    usage: "sends {track: mixer index}. Send slot 0 is the top one. Each destination is read from the slot menu, then the menu is closed.",
                    run: routing),
        CommandSpec("send", .mixer, "Route a send to a bus (or remove it).", changes: true, quiet: true,
                    usage: "send {track, slot, bus: 3 | 'Bus 3' | 'none', mode?: 'Post Fader' | 'Pre Fader' | 'Post Pan' | 'Independent Pan', confirmed: true}. Choosing a new bus may create an Aux strip. Read back.",
                    run: routing),
        CommandSpec("send_level", .mixer, "Set a send level, in dB.", changes: true, confirm: .always,
                    usage: "send_level {track, slot, db: -12 | '-inf', confirmed: true}. Turns the send knob step by step with readback. Range -inf to +6 dB.", run: routing),
        CommandSpec("output", .mixer, "Read or set a strip's output.", changes: true, quiet: true,
                    usage: "output {track} reads. Add path: 'Bus > Bus 5' | 'Bus 5' | 'Output > Stereo Output' | 'No Output' and confirmed: true to set it. Read back.",
                    run: routing),
        CommandSpec("input", .mixer, "Read or set a strip's input (buses only).", changes: true, quiet: true,
                    usage: "input {track | name} reads ('No Input', 'Bus 3'). Add path: 'Bus 3' | 'No Input' and confirmed: true to set it. Hardware inputs are not supported. Read back.",
                    run: routing),
        CommandSpec("strip_menu", .mixer, "Browse a strip's Setting menu (channel strip settings).", quiet: true,
                    usage: "strip_menu {track, path?: 'Vocal' | 'Vocal > <sub>'}. Lists the entries at that level (root when omitted) and closes the menu. Read-only.",
                    run: strip),
        CommandSpec("strip_setting", .mixer, "Load a channel strip setting (replaces the strip's plug-ins).", changes: true, quiet: true,
                    usage: "strip_setting {track, path: 'Vocal > <sub> > <setting>', confirmed: true}. REPLACES the strip's plug-ins. Reports the strip's inserts after loading.",
                    run: strip),

        // MARK: Plug-ins
        CommandSpec("insert", .plugins, "Add, replace or remove a plug-in on a strip (Apple or third-party).", changes: true, quiet: true,
                    usage: "insert {strip: 'exact strip name' | track: mixer index, path: 'Dynamics > Compressor' | 'Audio Units > Valhalla DSP, LLC > ValhallaDelay', configuration?: 'Stereo', slot?: Int, replace?: 'plug-in in place', confirmed: true}. Without slot it goes in the first empty slot below the strip's last plug-in (slot 0 = top). With replace it REPLACES that plug-in; path: 'No Plug-in' with replace REMOVES it. Works with Logic in the background. Read back on the strip.",
                    run: control),
        CommandSpec("plugin_list", .plugins, "List the plug-ins this Mac offers, read live from Logic's plug-in menu (Apple and third-party).", quiet: true,
                    usage: "plugin_list {} lists the root: Apple's categories and 'Audio Units'. plugin_list {path: 'Dynamics' | 'Audio Units > Valhalla DSP, LLC', deep?: false, track?} goes down; deep: true also reads one level below each entry (slower). Read-only: the menu is opened on an empty effect slot, read, and closed without choosing. A full path works with insert.",
                    run: { await inventoryCommand(command: $0, params: $1) }),
        CommandSpec("eq_band", .plugins, "Read or set one band of a Channel EQ in Hz, dB and Q.", changes: true,
                    usage: "eq_band {track, slot | window, band: 'low_cut' | 'low_shelf' | 'peak1' | 'peak2' | 'peak3' | 'peak4' | 'high_shelf' | 'high_cut' (or 1…8)} reads the band. Add on?: true | false, frequency?: Hz, gain?: dB, q?, slope?: '24 dB/Oct' (cuts only) and confirmed: true to set them; each value is read back as Logic displays it.",
                    run: { await inventoryCommand(command: $0, params: $1) }),
        CommandSpec("open", .plugins, "Open a plug-in window.",
                    usage: "open {track: mixer index, slot: 0 = top}. The window title is the track name. Every plug-in command also accepts {window: 'track name', plugin?: 'name'} to address a window that is already open, without the Mixer.",
                    run: plugin),
        CommandSpec("close", .plugins, "Close a plug-in window.", usage: "close {track, slot | window}.", run: plugin),
        CommandSpec("view", .plugins, "Switch a plug-in window between its editor and the generic Controls view.", quiet: true,
                    usage: "view {track, slot | window, mode: 'controls' | 'editor'}.", run: plugin),
        CommandSpec("params", .plugins, "List every parameter of a plug-in, with its value and range.",
                    usage: "params {track, slot | window, filter?: 'text'}. Switches the window to Controls view and lists each parameter: name, kind (slider | popup | checkbox | radio), raw value, min, max, displayed text ('45 %', '5000 Hz'). Works for any Apple or third-party plug-in.",
                    run: plugin),
        CommandSpec("set", .plugins, "Write one plug-in parameter and read it back.", changes: true, confirm: .always,
                    usage: "set {track, slot | window, param: 'name from params', value? | display? | option? | on?, confirmed: true}. Slider: value (raw units) or display (the number in the displayed unit: 2000 for 2000 Hz, 2.5 for 2.5 s). Pop-up or radio: option (exact title). Checkbox: on. Read back.",
                    run: plugin),
        CommandSpec("options", .plugins, "List the choices of a pop-up or radio parameter.", quiet: true,
                    usage: "options {track, slot | window, param}.", run: plugin),
        CommandSpec("preset_menu", .plugins, "Browse a plug-in's preset menu.", quiet: true,
                    usage: "preset_menu {track, slot | window, path?: 'Category'}. Lists the header preset menu (categories, then a category's presets) read live. Read-only.",
                    run: plugin),
        CommandSpec("preset", .plugins, "Load a plug-in preset.", changes: true, quiet: true, confirm: .always,
                    usage: "preset {track, slot | window, name: 'Category > Preset', confirmed: true} loads it straight from the menu. preset {name: 'Preset', confirmed: true} or {step: 'next' | 'previous', max_steps?, confirmed: true} steps the header buttons until the name shows. WARNING: loading a preset replaces unsaved tweaks. The name is read back in the header.",
                    run: plugin),
        CommandSpec("preset_save", .plugins, "Save a plug-in's current settings as a preset.", changes: true,
                    usage: "preset_save {track, slot | window, name, confirmed: true}. Uses the header menu > Save As…, so the preset appears in preset_menu and reloads with preset. Works for third-party Audio Units.",
                    run: plugin),
        CommandSpec("sidechain", .plugins, "Read or set a plug-in's side chain source.", changes: true, quiet: true, confirm: .whenGiven(["path", "source"]),
                    usage: "sidechain {track, slot | window} reads the source and lists the Audio and Inst sources. Add path: 'Audio > Drums' | 'Bus > Bus 3' | 'Internal' and confirmed: true to set it (a unique name prefix is enough). Read back.",
                    run: plugin),

        // MARK: Import, bounce, export
        CommandSpec("midi", .files, "Play live MIDI into Logic through a virtual port: notes, chords, controllers, program change, pitch bend, sequences, MMC.", changes: true,
                    usage: "midi {} lists the MIDI ports of this Mac and ours ('Nucleus Blast'). With confirmed: true: midi {action: 'note', pitch, velocity?: 100, duration_ms?: 500, channel?: 1} | {action: 'chord', pitches: [60, 64, 67], …} | {action: 'cc', controller, value} | {action: 'program', program} | {action: 'pitch_bend', value: -8192…8191} | {action: 'aftertouch', pressure, pitch?} | {action: 'sysex', bytes: [240, …, 247]} | {action: 'play', notes: 'pitch,offsetMs,durMs[,velocity[,channel]];…'} (played in real time, 2 minutes at most) | {action: 'mmc', mmc: 'play' | 'stop' | 'record' | 'pause' | 'rewind' | 'fast_forward' | 'locate', seconds?, start_hours?: 1} | {action: 'panic'} | {action: 'step', pitch | pitches: [60, 62, 64], velocity?} (step input: each pitch is written into the region open in the Piano Roll at the playhead, which moves one step; 'MIDI In (Step Record)' is turned on for the call; each note is read back). Logic receives the port like a keyboard: what is sent is played by the selected or armed software instrument track, can be heard, and is recorded when Logic records. Sound cannot be read back: verified stays false, except for MMC play and stop.",
                    run: { _, params in await midiCommand(params: params) }),
        CommandSpec("import_audio", .files, "Add an audio file to the arrangement, at the playhead on the selected track.", changes: true,
                    usage: "import_audio {path: absolute file (wav, aif, caf, mp3, m4a, flac), tempo?: 'import' | 'keep', confirmed: true}. No keystroke: the menu and the file panel are driven by Accessibility. The file must be reachable from the panel's sidebar (home, Desktop, Downloads, Documents, Music, Applications, a volume). Position the playhead (goto) and select the track (track_select) first. tempo answers ONLY the 'contains tempo information' dialog ('import' for a new song, 'keep' for a song already set up); any other dialog is returned, never answered. The new region is read back.",
                    run: { _, params in await importAudioCommand(params: params) }),
        CommandSpec("import_stems", .files, "Turn a set of stems (a .zip, a folder, or files) into a session: one named audio track per stem, all at the same bar, project tempo set, sections as markers.", changes: true,
                    usage: "import_stems {path: a .zip of stems or a folder of audio files | paths: ['/…/Drums.wav', …], dry_run?: true, confirmed: true}. For the stems of a song made elsewhere (an AI music service, another DAW, a stem splitter). It reads files of this Mac only and contacts nothing: what the song's service knows is passed as is in analysis: {bpm, beats: [{time_s, bar_position}], time_signature, key, sections: [{start_s, label}]} (each of them can also be given at the top level). A .zip is unpacked once into a folder next to it (into: '/another/folder' chooses the place; nothing is overwritten; Logic reads the files from there, so keep the folder). Tracks are named after the files, without the set's numbering ('2 Drums.wav' gives 'Drums') or a common prefix; they are created in the set's order, each file placed at bar (1 by default). Tempo: bpm, else the tempo measured from beats (least squares, decimals kept), else analysis.bpm, else a tempo written in the archive or folder name ('… (123BPM)'); the project takes it when it holds no region yet, or with tempo: 'set' (tempo: 'keep' never changes it). tempo: 'map' writes a tempo map from beats instead, for a song whose tempo moves or that does not start on its first downbeat: as few tempo events as keep every bar line within 10 ms of the song's downbeats (one or two for a steady song); what comes before the first downbeat is absorbed by the first bar; the answer's grid_note says when one tempo is not enough, and the end of each region is checked against the map (length_check). Sections become markers at the nearest bar (markers: false to skip; markers: [{bar | start_s, name}] to give your own); key is reported, not written. A new project's single empty audio track is used for the first stem. Each step is an ordinary command (tempo, tempo_event, new_tracks, goto, import_audio, track_rename, marker), read back; count about 10 s per stem. A stem already in (a track of that name holding its region) is skipped, so if max_seconds (110 by default) is reached the answer lists remaining and the same call finishes the job. dry_run: true shows the whole plan without Logic.",
                    run: { _, params in await importStemsCommand(params: params) }),
        CommandSpec("import_midi", .files, "Import an existing MIDI file as new tracks and regions.", changes: true,
                    usage: "import_midi {path: absolute .mid file, bar?: 1, confirmed: true}. The file is copied to a transit folder that Logic's panel can reach, imported from there at the given bar, and the copy is removed. Logic's tempo question is declined (the project keeps its tempo). The new region is read back.",
                    run: control),
        CommandSpec("export_midi", .files, "Write ONE MIDI region of the project to a .mid file.", changes: true,
                    usage: "export_midi {region: 'Pad', index?: 0, path: '/Users/me/Desktop/pad.mid', confirmed: true}. The region is selected alone (exact name; index when several regions share it, 0 = highest on screen), exported with File > Export > Selection as MIDI File…, then the file is read back (it is a MIDI file, with notes) and moved to path. Nothing is ever overwritten. The answer gives notes, pitches and the path. The region selection is left on that region.",
                    run: control),
        CommandSpec("template", .start, "Open a ready-made production setup (tracks, sounds, regions, bus) as a new project, in about two seconds.", changes: true,
                    usage: "template {} lists the templates (template {genre: 'afro house'} lists one family: its beat, its full track, its blocks). template {name: 'afro house beat'} previews one. A block of the open project's genre can be asked by its part alone: template {name: 'pad', confirmed: true} (or part: 'pad') adds the pad of the genre the open project was started from; give genre: 'techno' to choose another, and if the genre cannot be told the answer lists the choices. A block (a template with no project of its own) is always added to the open project. template {name, tempo?: 132, save_as?: 'My Song', in?: '~/Music/Logic', play?: true, unsaved?: 'save' | 'discard', confirmed: true} copies the template project under a new name (never over an existing project; the template itself is never opened), opens the copy, sets the tempo, starts playback, and answers with one line: tracks, seconds, verified. With into: 'current' (and bar?: 1) the template is ADDED to the open project instead: one region on a new track, then its sound loaded on that track (about 3 to 4 s; only for templates whose listing shows this mode). Without into it opens a NEW project: when Logic asks whether to save the current one, give unsaved ('save' or 'discard') and that answer is pressed; without it the question is returned, never answered.",
                    run: { await templateCommand(command: $0, params: $1) }),
        CommandSpec("sequence", .files, "Write notes as a MIDI region on a new track.", changes: true,
                    usage: "sequence {notes: 'pitch,offsetMs,durMs[,velocity[,channel]];…', bar?: 1, tempo?: project tempo, time_signature?: '4/4', confirmed: true}. Pitch 60 = middle C. Writes a MIDI file and imports it on a NEW track; the new region is read back. Bars are counted in time_signature (give it when the song is not in 4/4). Playback is stopped and the playhead is left at bar 1.",
                    run: control),
        CommandSpec("bounce", .files, "Bounce the project or a section to a file (WAV, AIFF, MP3, M4A).", changes: true,
                    usage: "Defaults: normalize 'On' and add_to_project true (the file is added to the project's audio files); give normalize: 'Off' | 'Overload Protection Only' or add_to_project: false to do otherwise. With add_to_project: true the save panel is driven to the destination folder and Logic writes the file there directly (no move afterwards), so the project's reference stays good. bounce {path: absolute file, format?: 'wave' | 'aiff' | 'mp3' | 'm4a', bit_depth?, sample_rate?, start_bar?, end_bar?, mode?: 'Offline' | 'Realtime', normalize?, tail?, add_to_project?: true, timeout_s?, confirmed: true}. Never overwrites. Default range = the cycle. Offline is silent; Realtime plays out loud. Waits for the file and reports its size and the settings Logic showed.",
                    run: production),
        CommandSpec("audio_analyze", .files, "Measure an audio file: duration, peak, RMS, loudness (LUFS), silence, spectrum, EQ suggestions; compare it with a reference file.",
                    usage: "audio_analyze {path} is read-only and needs no Logic: format, sample rate, channels, duration, peak and RMS per channel, crest, integrated loudness (LUFS, ITU-R BS.1770), clipped samples, silence at both ends, silence ratio. spectrum: true adds the energy per band (sub … air), the spectral centroid, resonances and the strongest frequencies, plus a coarse character guess. eq: true adds cuts to try (frequency, gain, Q, confidence) to apply with eq_band. reference: '/other file' compares the two files: the levels and the band balance of each, their difference (this file minus the reference), and the broad moves that would bring this file closer to the reference. Checks, each reported as passed or not (a failed check makes the call fail): min_duration_s, expected_duration_s (± max_duration_drift_s, default 0.5), min_file_size_bytes, max_peak_db, max_silence_ratio (blocks under near_silence_db, default -60), expected_sample_rate, expected_channels, min_lufs, max_lufs, no_clipping: true. within: '/folder' refuses a file outside it; max_seconds (default 900) bounds what is read. Use it after bounce or export_tracks to check what was written.",
                    run: { await analysisCommand(command: $0, params: $1) }),
        CommandSpec("export_tracks", .files, "Export every track as its own audio file.", changes: true,
                    usage: "export_tracks {folder: absolute destination folder, file_type?: 'WAVE' | 'AIFF', bit_depth?, range?, normalize?, bypass_effects?, automation?, tail?, timeout_s?, confirmed: true}. One file per track that has content, named after the track. Never overwrites. Two tracks with the same name give one file: rename them first. export_tracks {folder, dry_run: true} changes nothing and needs no confirmation: it lists the tracks with the file each would give, the files of the same name already in the folder, and what would spoil the export (solo, mute, empty tracks, shared names, an open dialog).",
                    run: production),

        // MARK: Any menu, dialog, key command, gesture
        CommandSpec("find", .menus, "Search an inventory of over 10,000 Logic menu items and key commands: where each one is and its shortcut.",
                    usage: "find {query: 'bounce in place', kind?: 'menu' | 'key_command', limit?}. Read-only. Tells which of menu, local_menu, context_menu or key_command reaches the command, and how many entries the inventory installed on this Mac holds (inventory_entries).",
                    run: production),
        CommandSpec("menu_list", .menus, "List the menu bar, or one menu or submenu.",
                    usage: "menu_list {path?: 'File > Export'}. Each entry: title, shortcut, enabled, checked, submenu. Read-only. An item can read disabled until its menu has been opened once.",
                    run: generic),
        CommandSpec("menu", .menus, "Press any menu-bar item by its path.", changes: true,
                    usage: "menu {path: 'File > Bounce > Regions in Place…', confirmed?, activate?}. Reports what appeared: windows, dialog or sheet (described), check mark before and after; verified is true only when a check mark flipped, since the effect of any other item cannot be known here. View, navigation and selection items are free; everything else needs confirmed: true. Never pressed: reset settings, key command initialisation or import, quit, share and mail, downloads, clean up, delete files. activate: true brings Logic to the front first (the Edit menu is only complete then).",
                    run: generic),
        CommandSpec("local_menu", .menus, "List or press the local menu bar of an area or editor (Edit, Functions, View…).", changes: true,
                    usage: "local_menu {menu: 'Edit' | 'Functions' | 'View' | 'Options' | 'Lanes' | 'Layout' | 'Audio File', area?: 'tracks' | 'mixer', window?: 'Piano Roll', index?, path?, confirmed?}. No path, or a path ending on a submenu, only lists.",
                    run: generic),
        CommandSpec("context_menu", .menus, "List or press a right-click menu (region, track, lane, strip, control-bar button).", changes: true,
                    usage: "context_menu {target: 'region' | 'track' | 'lane' | 'strip' | 'control', name, index?, path?, confirmed?}. name: exact region name, track name or number, strip name, or a control-bar button ('Play', 'Record', 'Cycle', 'Metronome Click', 'Control Bar'). Without path it lists; with path it presses ('Convert > Convert to MIDI Region').",
                    run: generic),
        CommandSpec("dialog", .menus, "Read, fill or answer the Logic dialog, sheet or alert that is open.", changes: true,
                    usage: "dialog {} reads it: texts, fields with labels and values, buttons. dialog {action: 'set', field, value | on | option} writes a field, checkbox, pop-up or slider (read back). dialog {action: 'press', button: 'exact title', confirmed: true} presses a NAMED button. dialog {action: 'close', confirmed: true} closes a settings window that has no OK or Cancel (Project Settings…); a question is never closed this way. A dialog is never answered by default: read it, decide, then press.",
                    run: generic),
        CommandSpec("key_command", .menus, "Send the shortcut of a Logic key command (last resort).", changes: true,
                    usage: "key_command {name: 'exact key command name', group?, confirmed: true}. For commands that have no menu item. The key goes to the Logic process only, with Logic in front, and only for view, navigation, selection and transport commands. Without confirmed it only shows the key it would send.",
                    run: production),
        CommandSpec("undo", .menus, "Tell what Undo would undo, or undo.", changes: true,
                    usage: "undo {} tells what Edit > Undo would undo. With Logic in the background its Edit menu can be out of date: add activate: true (Logic comes to the front, its Edit menu opens for a moment and closes) to read the exact name, e.g. 'Undo Load Patch'. undo {steps: 1..20, confirmed: true, activate?: true} undoes, each step read back. Read what a gesture did before undoing it.",
                    run: arrange),
        CommandSpec("redo", .menus, "Tell what Redo would redo, or redo.", changes: true,
                    usage: "redo {} | redo {steps: 1..20, confirmed: true}. Same rules as undo.", run: arrange),
        CommandSpec("mouse", .menus, "A real mouse gesture on a named element, checked before it acts.", changes: true,
                    usage: "mouse {action: 'click' | 'double_click' | 'drag', target: 'region' | 'track' | 'lane' | 'strip' | 'ruler' | 'cycle', name?, index?, fx?, fy?, bar?, and for drag: to_fx / to_fy | to_bar | bars | dx / dy, confirmed: true}. Logic comes to the front; refused while the user types or moves the mouse; nothing happens unless the element under the pointer is the named target; the pointer is put back. Reported verified: false, since the effect of a free gesture cannot be read: check with another command.",
                    run: arrange),
    ]

    static let commandsByName: [String: CommandSpec] = Dictionary(uniqueKeysWithValues: registry.map { ($0.name, $0) })

    // MARK: - L'outil annoncé

    /// La description est courte : les règles, puis le nom des commandes par domaine. Les paramètres se demandent à `help`.
    static let tool: Tool = {
        var text = "Nucleus Blast · full-stack control of Logic Pro on this Mac, through macOS Accessibility. "
            + "Call \(toolName) {command, params}. Rules: every command reads its result back and answers verified: true only when "
            + "Logic showed the expected state; anything that changes the project needs confirmed: true in params (reading, transport, panels and selection are free); a Logic dialog "
            + "is never answered on its own (its text is returned: read it, then use dialog); indexes are 0-based (in mixer and plug-in "
            + "commands `track` is the mixer strip, 0 = leftmost; `slot` 0 = top insert; in track commands `index` is the position "
            + "in the track list); most commands leave Logic in the background, a few bring it to the front for a moment, and the "
            + "app you were using is always put back in front. It does not compose. "
            + "For the parameters of a command call help {command: 'name'}; help {} gives one line per command. Commands"
        for domain in CommandDomain.allCases {
            let names = registry.filter { $0.domain == domain }.map(\.name).joined(separator: ", ")
            text += " · \(domain.title): \(names)"
        }
        text += "."
        return commandTool(name: toolName, description: text,
                           commandDescription: "One of: " + registry.map(\.name).joined(separator: " | "))
    }()

    // MARK: - Entrée de tous les appels

    static func handle(arguments: [String: Value]) async -> CallTool.Result {
        let typed = (arguments["command"]?.stringValue ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        // `params` peut manquer : certains agents posent les paramètres à plat, à côté de `command`. On les accepte.
        var params = arguments["params"]?.objectValue ?? [:]
        if arguments["params"] == nil {
            params = arguments.filter { $0.key != "command" }
        } else if case .string(let text)? = arguments["params"] {
            // Des agents envoient `params` sous forme de texte JSON : on le lit, ou on le refuse en le disant.
            guard let decoded = try? JSONDecoder().decode([String: Value].self, from: Data(text.utf8)) else {
                return fail("invalid_params", "params must be an object like {\"track\": 0}, not a text")
            }
            params = decoded
        } else if arguments["params"]?.objectValue == nil, !(arguments["params"]?.isNull ?? false) {
            return fail("invalid_params", "params must be an object like {\"track\": 0}")
        }
        guard !typed.isEmpty else {
            return fail("invalid_params", "give command: one of the names listed in the tool description (help {} explains each one)")
        }
        let name = commandAliases[typed.lowercased()] ?? typed.lowercased()
        guard let spec = commandsByName[name] else {
            let close = suggestions(for: name)
            return fail("unknown_command", "no command named '\(typed)'."
                + (close.isEmpty ? "" : " Did you mean: " + close.joined(separator: ", ") + "?") + " help {} lists every command.")
        }
        // La règle de confirmation du registre, appliquée ici pour les commandes qui ne la contrôlent pas elles-mêmes.
        let confirmed: Bool = { if case .value(true) = strictBoolParam(params, "confirmed") { return true }; return false }()
        switch spec.confirmation {
        case .always where !confirmed:
            return fail("confirmation_required", "\(spec.name) changes the project: call again with confirmed: true (a real JSON true)")
        case .whenGiven(let keys) where !confirmed && keys.contains(where: { params[$0] != nil }):
            return fail("confirmation_required", "\(spec.name) with \(keys.filter { params[$0] != nil }.joined(separator: ", ")) changes the project: call again with confirmed: true (without them it only reads)")
        default: break
        }
        if spec.waitsForQuietKeyboard {
            // Un menu ouvert capterait les frappes de l'utilisateur : on attend un clavier calme, et on RENONCE s'il ne
            // s'est pas calmé (relecture du 11/11/2026 : après le délai, la commande ouvrait son menu quand même).
            let limit = 90.0
            if await waitKeyboardQuiet(timeout: limit) >= limit - 0.5 {
                return fail("user_busy", "the user has been typing for \(Int(limit)) s: \(spec.name) opens a Logic menu, which would capture the keyboard. Nothing was done; call again later")
            }
        }
        // Une fenêtre ouverte par un appel précédent et restée ouverte (une alerte bloquait) est refermée maintenant.
        await closeLeftoverWindows()
        prepareWalks(for: spec.name)
        defer { skippedSubtrees = [] }
        let result = await spec.run(spec.name, params)
        // Un paramètre que la notice de la commande ne nomme nulle part a sans doute été ignoré (12/11/2026 : cycle
        // {start_bar, end_bar} répondait « verified » sans toucher aux bornes, il fallait start / end). On le dit dans la réponse.
        let unknown = unknownParams(params, usage: spec.usage)
        guard !unknown.isEmpty, case .text(let text, _, _)? = result.content.first, let data = text.data(using: .utf8),
              var o = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return result }
        o["unknown_params"] = unknown
        o["unknown_params_note"] = "not named in this command's usage, so probably ignored: check help {command: '\(spec.name)'} for the right names"
        return toolTextResult(json(o), isError: result.isError ?? false)
    }

    /// Les clés de `params` que la notice ne contient pas comme mot entier (`confirmed` mis à part).
    static func unknownParams(_ params: [String: Value], usage: String) -> [String] {
        let words = Set(usage.split(whereSeparator: { !($0.isLetter || $0.isNumber || $0 == "_") }).map(String.init))
        return params.keys.filter { $0 != "confirmed" && !words.contains($0) }.sorted()
    }

    /// Mots qu'un agent tape volontiers, et la commande qu'il cherchait.
    static let synonyms: [String: [String]] = [
        "play": ["transport"], "stop": ["transport"], "pause": ["transport"], "start": ["transport"],
        "volume": ["fader"], "level": ["fader", "send_level"], "gain": ["fader"], "balance": ["pan"],
        "mixer": ["panel"], "editor": ["panel"], "library": ["panel", "instrument"], "inspector": ["panel"],
        "metronome": ["control_bar"], "click": ["control_bar"], "count_in": ["control_bar"], "countin": ["control_bar"],
        "rename": ["track_rename", "marker"], "duplicate": ["track_duplicate"], "delete": ["track_delete"],
        "export": ["export_tracks", "bounce"], "render": ["bounce"], "mixdown": ["bounce"], "stems": ["import_stems", "stem_split", "export_tracks"], "stem": ["import_stems", "stem_split"], "suno": ["import_stems"], "zip": ["import_stems"], "import": ["import_audio", "import_stems", "import_midi"],
        "save": ["preset_save", "menu"], "load": ["preset", "strip_setting", "instrument"], "patch": ["instrument", "patch_save"],
        "plugin": ["insert", "params"], "plugins": ["insert", "params"], "effect": ["insert"], "eq": ["insert", "params"],
        "bus": ["send", "output"], "routing": ["sends", "output", "input"], "midi": ["sequence", "region_notes"], "notes": ["region_notes", "sequence"],
        "loop": ["cycle", "region_set"], "bpm": ["tempo"], "position": ["goto"], "playhead": ["goto"], "locate": ["goto"],
        "search": ["find"], "shortcut": ["key_command", "find"], "click_at": ["mouse"], "drag": ["mouse", "region_move"],
        "status": ["health", "project"], "info": ["project"], "list": ["tracks", "help"], "commands": ["help"],
        "drummer": ["session_player", "new_tracks"], "regions": ["select"], "quantize": ["region_set"], "transpose": ["region_set"],
    ]

    /// Les commandes proches de ce qui a été tapé : un synonyme connu, le même début, un mot en commun (5 lettres ou plus),
    /// ou une ou deux lettres d'écart sur un nom assez long. Rien pour un texte de moins de 3 lettres.
    static func suggestions(for typed: String) -> [String] {
        guard typed.count >= 3 else { return [] }
        let parts = typed.split(separator: "_").map(String.init)
        var scored: [String: Int] = [:]
        func propose(_ name: String, _ score: Int) { scored[name] = min(scored[name] ?? 9, score) }
        for word in [typed] + parts { for name in synonyms[word] ?? [] where commandsByName[name] != nil { propose(name, 0) } }
        for spec in registry {
            let n = spec.name
            let distance = editDistance(typed, n)
            if distance <= (min(typed.count, n.count) >= 5 ? 2 : 1) { propose(n, distance) }
            if typed.count >= 4, n.hasPrefix(typed) { propose(n, 1) }
            let shared = Set(parts.filter { $0.count >= 5 }).intersection(n.split(separator: "_").map(String.init))
            if !shared.isEmpty { propose(n, 2) }
        }
        return scored.sorted { $0.value != $1.value ? $0.value < $1.value : $0.key < $1.key }.prefix(5).map(\.key)
    }

    static func editDistance(_ a: String, _ b: String) -> Int {
        let x = Array(a), y = Array(b)
        if x.isEmpty { return y.count }
        if y.isEmpty { return x.count }
        var row = Array(0...y.count)
        for i in 1...x.count {
            var previous = row[0]
            row[0] = i
            for j in 1...y.count {
                let keep = row[j]
                row[j] = x[i - 1] == y[j - 1] ? previous : min(previous, row[j], row[j - 1]) + 1
                previous = keep
            }
        }
        return row[y.count]
    }

    // MARK: - help

    static func helpCommand(params: [String: Value]) -> CallTool.Result {
        let wantedCommand = stringParam(params, "command", "name").lowercased()
        let wantedDomain = stringParam(params, "domain", "topic").lowercased()
        // Les enchaînements types : help {topic: 'recipes'}, puis help {topic: 'recipes', recipe: 'bounce_ready'}.
        if ["recipes", "recipe", "workflows"].contains(wantedDomain) || params["recipe"] != nil {
            return recipesReport(id: stringParam(params, "recipe", "id"))
        }
        // Le compte des opérations et sa règle : help {topic: 'operations'}.
        if wantedDomain == "operations" { return operationsReport() }
        func row(_ spec: CommandSpec, full: Bool) -> [String: Any] {
            var o: [String: Any] = ["command": spec.name, "summary": spec.summary, "changes_project": spec.changes,
                                    "needs_confirmed": spec.needsConfirmation]
            if full { o["usage"] = spec.usage; o["operations"] = operations[spec.name] ?? [] }
            return o
        }
        if !wantedCommand.isEmpty {
            let name = commandAliases[wantedCommand] ?? wantedCommand
            guard let spec = commandsByName[name] else {
                let close = suggestions(for: name)
                return fail("unknown_command", "no command named '\(wantedCommand)'." + (close.isEmpty ? "" : " Did you mean: " + close.joined(separator: ", ") + "?"))
            }
            return ok(["tool": toolName, "command": "help", "domain": spec.domain.rawValue].merging(row(spec, full: true)) { $1 })
        }
        if !wantedDomain.isEmpty {
            guard let domain = CommandDomain(rawValue: wantedDomain) else {
                return fail("invalid_params", "domain must be one of: " + CommandDomain.allCases.map(\.rawValue).joined(separator: " | "))
            }
            return ok(["tool": toolName, "command": "help", "domain": domain.rawValue, "title": domain.title,
                       "commands": registry.filter { $0.domain == domain }.map { row($0, full: true) }])
        }
        let domains: [[String: Any]] = CommandDomain.allCases.map { domain in
            ["domain": domain.rawValue, "title": domain.title, "commands": registry.filter { $0.domain == domain }.map { row($0, full: false) }]
        }
        return ok([
            "tool": toolName, "command": "help", "count": registry.count, "operations": operationCount, "domains": domains,
            "rules": [
                "call \(toolName) {command: 'name', params: {…}}; help {command: 'name'} gives the parameters",
                "verified: true means Logic showed the expected state after the action",
                "commands marked needs_confirmed take confirmed: true (a real JSON true) for anything that changes the project; their plain reads stay free",
                "what stays free: reading, transport, playhead, panels, control-bar switches, selection, plug-in windows",
                "a Logic dialog is never answered automatically: read it with dialog {}, then press a named button",
                "indexes are 0-based: track 0 is the first track, slot 0 the top insert slot",
                "start with health {}, then project {} and tracks {}",
                "help {topic: 'recipes'} gives the usual order of calls for common jobs",
                "help {topic: 'operations'} lists what each command can do, one name per operation, and how they are counted",
            ],
        ])
    }
}
