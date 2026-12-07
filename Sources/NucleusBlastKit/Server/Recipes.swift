import Foundation
import MCP

// Nucleus Blast · les enchaînements types (« recipes ») et les ressources MCP.
// Une recette ne fait rien : elle dit à l'agent dans quel ordre appeler les commandes, pourquoi, et quand s'arrêter.
// Les ressources offrent les lectures courantes sous une adresse `logic://…`, pour les clients qui lisent des ressources
// plutôt que d'appeler un outil. Elles passent par les mêmes commandes, donc par les mêmes règles.

struct Recipe {
    struct Step { let command: String; let params: String; let why: String }
    let id: String
    let title: String
    let when: String
    let steps: [Step]
    let stopIf: String

    var json: [String: Any] {
        ["id": id, "title": title, "when": when, "stop_if": stopIf,
         "steps": steps.enumerated().map { ["step": $0.offset + 1, "command": $0.element.command, "params": $0.element.params, "why": $0.element.why] as [String: Any] }]
    }
}

extension Nucleus {
    static let recipes: [Recipe] = [
        Recipe(id: "first_look", title: "First look at a session",
               when: "at the start of every session, before touching anything",
               steps: [.init(command: "health", params: "{}", why: "permissions, Logic's language, an alert left open"),
                       .init(command: "project", params: "{}", why: "which project, saved or not, tempo, what is visible"),
                       .init(command: "tracks", params: "{}", why: "the track list with mute, solo and regions"),
                       .init(command: "mixer", params: "{}", why: "levels, pans, plug-ins and outputs (show the Mixer first if it says so)")],
               stopIf: "health says ready: false, or a Logic dialog is open: fix that first"),
        Recipe(id: "audit_and_tidy", title: "Audit the project, then tidy it",
               when: "before a bounce, an export, or handing the project to someone",
               steps: [.init(command: "project_audit", params: "{}", why: "findings by severity, and the tidy-up steps"),
                       .init(command: "project_cleanup", params: "{action: 'apply', step: 'clear_solo', confirmed: true}", why: "one step at a time, each read back"),
                       .init(command: "project_audit", params: "{}", why: "confirm the status moved to clean or attention")],
               stopIf: "status is blocked: solve every blocker before going on; never apply a step the user did not agree to"),
        Recipe(id: "midi_sketch", title: "Sketch a MIDI idea",
               when: "to put notes on a new software instrument track",
               steps: [.init(command: "new_tracks", params: "{type: 'midi', kind: 'Software Instrument', confirmed: true}", why: "a track to hold the idea"),
                       .init(command: "library", params: "{path: 'Synthesizer/Pad'}", why: "see what patches exist; load one with load: true"),
                       .init(command: "sequence", params: "{notes: '60,0,480;64,480,480;67,960,960', bar: 1, confirmed: true}", why: "writes the notes as a region on a NEW track, read back"),
                       .init(command: "transport", params: "{action: 'play'}", why: "the user listens: the ears decide")],
               stopIf: "the region does not read back on the track"),
        Recipe(id: "marker_plan", title: "Lay out the song with markers",
               when: "to name the sections (intro, verse, drop…) so that 'go to the drop' works",
               steps: [.init(command: "marker", params: "{}", why: "what already exists"),
                       .init(command: "marker", params: "{action: 'create', bar: 1, name: 'Intro', confirmed: true}", why: "one marker per section, each read back in the Marker List"),
                       .init(command: "marker", params: "{action: 'goto', marker: 'Drop'}", why: "check that navigation by name works")],
               stopIf: "two markers start in the same bar: ask which name is right"),
        Recipe(id: "gain_staging", title: "Prepare gain staging",
               when: "before mixing: every fader at a known level, no clipping, headroom on the output",
               steps: [.init(command: "mixer", params: "{}", why: "the current levels"),
                       .init(command: "fader", params: "{track: n, db: -6, confirmed: true}", why: "each strip to the agreed level, read back in dB"),
                       .init(command: "bounce", params: "{path: '/…/check.wav', start_bar, end_bar, normalize: 'Off', confirmed: true}", why: "an offline bounce of the section, without normalizing: a normalized file always peaks at 0 dB"),
                       .init(command: "audio_analyze", params: "{path: '<the bounce>', max_peak_db: -1, no_clipping: true}", why: "measure peak and loudness on the file")],
               stopIf: "audio_analyze fails a check: lower the levels and bounce again"),
        Recipe(id: "session_plan", title: "Build a session skeleton",
               when: "to start a track: tempo, tracks, markers, a drummer",
               steps: [.init(command: "tempo", params: "{bpm: 124, confirmed: true}", why: "the project tempo, read back"),
                       .init(command: "new_tracks", params: "{type: 'session_player', kind: 'Drummer', confirmed: true}", why: "a drummer to play along"),
                       .init(command: "session_player", params: "{region, param: 'Intensity', value, confirmed: true}", why: "its complexity, intensity, fills"),
                       .init(command: "new_tracks", params: "{type: 'audio', count: 2, confirmed: true}", why: "tracks for recording"),
                       .init(command: "marker", params: "{action: 'create', bar, name, confirmed: true}", why: "the sections")],
               stopIf: "a New Tracks sheet stays open: read it with dialog {}"),
        Recipe(id: "plugin_chain", title: "Plan and build a plug-in chain",
               when: "to put an EQ, a compressor… on a strip in a chosen order",
               steps: [.init(command: "plugin_list", params: "{}", why: "what is installed, Apple and third party, read live"),
                       .init(command: "insert", params: "{track, path: 'EQ > Channel EQ', configuration: 'Stereo', confirmed: true}", why: "placed after the last plug-in, or in slot"),
                       .init(command: "params", params: "{track, slot}", why: "the plug-in's parameters and their ranges"),
                       .init(command: "set", params: "{track, slot, param, value, confirmed: true}", why: "each value read back as Logic displays it")],
               stopIf: "an insert does not read back in the slot"),
        Recipe(id: "insert_and_match_gain", title: "Insert a plug-in and check the level did not jump",
               when: "to compare with and without a plug-in at equal loudness",
               steps: [.init(command: "bounce", params: "{path: '/…/before.wav', normalize: 'Off', confirmed: true}", why: "a reference bounce before, without normalizing, so the file keeps the level of the mix"),
                       .init(command: "audio_analyze", params: "{path}", why: "its loudness (LUFS)"),
                       .init(command: "insert", params: "{track, path, confirmed: true}", why: "the plug-in"),
                       .init(command: "bounce", params: "{path: '/…/after.wav', normalize: 'Off', confirmed: true}", why: "the same range after, without normalizing either"),
                       .init(command: "audio_analyze", params: "{path, min_lufs: ref - 0.5, max_lufs: ref + 0.5}", why: "same loudness within half a dB")],
               stopIf: "loudness differs: adjust the plug-in's output gain with set, then measure again"),
        Recipe(id: "bounce_ready", title: "Bounce, and check what was written",
               when: "to render the song or a section to a file",
               steps: [.init(command: "project_audit", params: "{}", why: "no solo left on, nothing recording, no dialog"),
                       .init(command: "cycle", params: "{start, end, confirmed: true}", why: "the range to render, if not the whole song"),
                       .init(command: "bounce", params: "{path: '/…/song.wav', format: 'wave', confirmed: true}", why: "offline bounce of the cycle range; never overwrites"),
                       .init(command: "audio_analyze", params: "{path, min_duration_s, no_clipping: true}", why: "the file exists, lasts what it should, holds no clipped sample (a normalized bounce peaks at 0 dB by design, so a peak limit would always fail)")],
               stopIf: "project_audit says blocked"),
        Recipe(id: "export_stems", title: "Export every track as a file",
               when: "to hand the tracks to a mixer, or to archive",
               steps: [.init(command: "export_tracks", params: "{folder, dry_run: true}", why: "what would come out, name clashes, what would spoil it"),
                       .init(command: "project_cleanup", params: "{action: 'apply', step: 'rename_duplicates_…', names: {…}, confirmed: true}", why: "tracks sharing a name give one file"),
                       .init(command: "export_tracks", params: "{folder, file_type: 'WAVE', bit_depth: '24-bit', confirmed: true}", why: "the export; files are counted and listed"),
                       .init(command: "audio_analyze", params: "{path: '<one of the files>'}", why: "spot-check a file")],
               stopIf: "the dry run lists blockers"),
        Recipe(id: "record_take", title: "Record a take",
               when: "to record audio or MIDI on one track",
               steps: [.init(command: "arm", params: "{strip, only: true, confirmed: true}", why: "this track and no other"),
                       .init(command: "control_bar", params: "{name: 'Count In'}", why: "count-in and metronome as wanted"),
                       .init(command: "goto", params: "{bar}", why: "where the take starts (with the cycle on, recording starts at the cycle start)"),
                       .init(command: "record", params: "{action: 'start', confirmed: true}", why: "the song plays out loud"),
                       .init(command: "record", params: "{action: 'stop', confirmed: true}", why: "stops and tells which region was recorded")],
               stopIf: "Logic answers 'No input source selected!': the audio track has no input; choose one in Logic (hardware inputs are not set by this server)"),
        Recipe(id: "undo_safely", title: "Undo one step, knowing which",
               when: "after a gesture that should be taken back",
               steps: [.init(command: "undo", params: "{activate: true}", why: "reads exactly what Undo would undo (Logic comes to the front for a moment)"),
                       .init(command: "undo", params: "{confirmed: true}", why: "one step"),
                       .init(command: "tracks", params: "{}", why: "read the project to confirm")],
               stopIf: "the step named is not the one you meant: never chain undos blindly"),
        // Le pont avec Suno. Ce serveur ne contacte rien : les fichiers viennent du site de Suno ou du connecteur Suno que
        // l'agent tient à côté, et ce que Suno sait du morceau (tempo, temps, sections) est passé tel quel dans `analysis`.
        Recipe(id: "suno_to_logic", title: "Turn a Suno song into a Logic session",
               when: "a song made with Suno should become a Logic project: one named track per stem, the song's tempo, its sections as markers. The stems come from Suno (the site's stems download, or the Suno connector the same agent holds); this server reads the files on the Mac and contacts nothing",
               steps: [.init(command: "import_stems", params: "{path: '/…/Song Stems (123BPM).zip', dry_run: true}", why: "what would be done, nothing changed: the stems in order, the track names, the tempo found, where the zip would be unpacked"),
                       .init(command: "import_stems", params: "{path, analysis: {bpm, beats, time_signature, key, sections}, tempo: 'map', confirmed: true}", why: "analysis is what Suno's audio analysis returned, passed as is. tempo: 'map' writes a tempo map from its beats, so Logic's bar lines follow the song even when its tempo moves or it starts before its first downbeat; each section becomes a marker at its bar. Without beats, leave tempo out: one tempo is set"),
                       .init(command: "import_stems", params: "{the same call again}", why: "only when the answer says complete: false (the time budget was reached): stems already in are skipped, the rest follows"),
                       .init(command: "tempo_event", params: "{}", why: "read the tempo map that was written"),
                       .init(command: "tracks", params: "{}", why: "read the session: one region per stem, all starting at the same bar"),
                       .init(command: "marker", params: "{action: 'goto', marker: 'B'}", why: "jump to a section by its name")],
               stopIf: "the project already holds regions or tempo changes of its own: choose tempo: 'keep' yourself, or clear them first; the stems only line up with the grid at the song's own tempo"),
        Recipe(id: "logic_to_suno_and_back", title: "Hand a section to Suno, bring the result back in place",
               when: "an idea in the project should be extended, covered or sung by Suno, then returned to the same bars. Upload and generation are done with the Suno connector, on the user's own Suno account and credits; this server prepares the file and places what comes back",
               steps: [.init(command: "cycle", params: "{start: 9, end: 17, confirmed: true}", why: "the section to hand over"),
                       .init(command: "goto", params: "{bar: 9}", why: "the playhead at the start of the section: tempo {} reads the tempo where the playhead is, and a song with a tempo map has more than one"),
                       .init(command: "tempo", params: "{}", why: "the tempo of the section, to give Suno with the file and to compare with what comes back"),
                       .init(command: "bounce", params: "{path: '/…/idea.wav', format: 'wave', normalize: 'Overload Protection Only', add_to_project: false, confirmed: true}", why: "offline bounce of the cycle range; never overwrites; a full mix is brought under 0 dB instead of clipping"),
                       .init(command: "audio_analyze", params: "{path, min_duration_s: 6, no_clipping: true}", why: "check the file before it leaves: long enough, no clipped sample. Then upload it with the Suno connector and ask for the cover or the extension"),
                       .init(command: "new_tracks", params: "{type: 'audio', confirmed: true}", why: "a track for what Suno returned"),
                       .init(command: "goto", params: "{bar: 9}", why: "the bar the section started from"),
                       .init(command: "import_audio", params: "{path: '<the file downloaded from Suno>', tempo: 'keep', confirmed: true}", why: "placed at that bar on the new track; for a full set of stems use import_stems {path, bar: 9, tempo: 'keep'} instead")],
               stopIf: "Suno changed the tempo of what it returned, or the music does not start at the start of the file (compare its analysis with tempo {}: the bpm, and the time of the first beat): the result is late or drifts against the project, say so instead of placing it. Measured on 7 December 2026 on a 14-bar section: the cover came back 0.25 % faster, with its first downbeat 0.14 s into the file"),
        Recipe(id: "replace_suno_drums", title: "Replace the drum stem with a Logic Drummer",
               when: "after import_stems: keep the song, play the drums again with a Session Player that follows the same tempo",
               steps: [.init(command: "tracks", params: "{}", why: "find the drum stem and its place in the track list"),
                       .init(command: "mute", params: "{strip: 'Drums', on: true, confirmed: true}", why: "the drum stem is muted by its name, not deleted: it stays as the reference"),
                       .init(command: "new_tracks", params: "{type: 'session_player', kind: 'Drummer', confirmed: true}", why: "a Drummer track with its first region"),
                       .init(command: "session_player", params: "{region, param: 'Intensity', value, confirmed: true}", why: "complexity, intensity, fills and swing, checked before the first write"),
                       .init(command: "marker", params: "{action: 'goto', marker: 'B'}", why: "go to a section to compare"),
                       .init(command: "transport", params: "{action: 'play'}", why: "listen: regenerated patterns are never reported verified")],
               stopIf: "the project tempo is not the song's (the import_stems answer has tempo.kept or a grid_note): the Drummer follows the project grid and would drift against the stems. Import with tempo: 'map' first"),
        Recipe(id: "suno_midi_to_instruments", title: "Play Suno's MIDI with Logic instruments",
               when: "Suno's MIDI export of a song is on disk and its notes should be played by Logic's own instruments, next to the stems or in their place",
               steps: [.init(command: "tempo", params: "{}", why: "the project must already be at the song's tempo: import_midi keeps the project tempo"),
                       .init(command: "import_midi", params: "{path: '/…/song.mid', bar: 1, confirmed: true}", why: "new tracks and regions at the bar the stems start from"),
                       .init(command: "tracks", params: "{}", why: "the tracks the file created, and their place in the list"),
                       .init(command: "instrument", params: "{name: 'Warm Synth Pad', index: 9, confirmed: true}", why: "a Library patch on each MIDI track; it REPLACES the track's instrument"),
                       .init(command: "mute", params: "{strip: 'Bass', on: true, confirmed: true}", why: "mute the stem that part replaces, to hear the instrument alone")],
               stopIf: "the notes do not line up with the stems: check the bar given to import_midi against the bar given to import_stems"),
        Recipe(id: "stems_mix", title: "Balance imported stems and check the bounce",
               when: "after import_stems, to get from a set of stems to a mix that is measured, not guessed",
               steps: [.init(command: "project_audit", params: "{}", why: "forgotten solos, armed tracks, duplicate names, an open dialog"),
                       .init(command: "mixer", params: "{}", why: "every strip with its level, pan and plug-ins"),
                       .init(command: "fader", params: "{strip: 'Lead Vocals', db: -6, confirmed: true}", why: "each stem to its level, read back in dB"),
                       .init(command: "insert", params: "{strip: 'Lead Vocals', path: 'EQ > Channel EQ', confirmed: true}", why: "treatment where a stem needs it"),
                       .init(command: "bounce", params: "{path: '/…/mix.wav', format: 'wave', normalize: 'Off', confirmed: true}", why: "an offline bounce of the cycle range, without normalizing, so the measure is the mix"),
                       .init(command: "audio_analyze", params: "{path, max_peak_db: -1, no_clipping: true, spectrum: true}", why: "peak, loudness (LUFS) and balance of the file that was written")],
               stopIf: "audio_analyze fails a check: lower the levels and bounce again, never raise the limit to pass"),
    ]

    static func recipesReport(id: String) -> CallTool.Result {
        if id.isEmpty {
            return ok(["tool": toolName, "command": "help", "topic": "recipes", "count": recipes.count,
                       "recipes": recipes.map { ["id": $0.id, "title": $0.title, "when": $0.when] as [String: Any] },
                       "note": "a recipe changes nothing: it is the order of calls for a common job. help {topic: 'recipes', recipe: '<id>'} gives its steps"])
        }
        guard let recipe = recipes.first(where: { $0.id == id.lowercased() }) else {
            return fail("unknown_recipe", "no recipe '\(id)'. Recipes: " + recipes.map(\.id).joined(separator: ", "))
        }
        return ok(["tool": toolName, "command": "help", "topic": "recipes"].merging(recipe.json) { $1 })
    }

    // MARK: - Ressources MCP

    struct ResourceSpec { let uri: String; let name: String; let description: String; let command: String; let params: [String: Value] }

    /// Les lectures offertes comme ressources. Toutes sont des commandes de lecture : aucune ne modifie le projet.
    static let resourceSpecs: [ResourceSpec] = [
        .init(uri: "logic://health", name: "Health", description: "Permissions, Logic's edition, version and language, project window.", command: "health", params: [:]),
        .init(uri: "logic://project", name: "Project", description: "Name, file, tempo, play state, what is visible.", command: "project", params: [:]),
        .init(uri: "logic://tracks", name: "Tracks", description: "The track list: name, selected, mute, solo, regions with their bars.", command: "tracks", params: [:]),
        .init(uri: "logic://transport", name: "Transport", description: "Playing, recording, position, tempo, cycle, metronome, count-in.", command: "transport", params: [:]),
        .init(uri: "logic://control-bar", name: "Control bar", description: "Every control-bar switch with its state.", command: "control_bar", params: [:]),
        .init(uri: "logic://mixer", name: "Mixer", description: "Every strip: level in dB, pan, mute, solo, plug-ins, instrument, output.", command: "mixer", params: [:]),
        .init(uri: "logic://markers", name: "Markers", description: "The markers (opens the Marker List for a moment).", command: "marker", params: [:]),
        .init(uri: "logic://project/audit", name: "Project audit", description: "What would spoil a bounce or an export, read-only.", command: "project_audit", params: ["markers": .bool(false)]),
        .init(uri: "logic://project/cleanup-plan", name: "Cleanup plan", description: "The tidy-up steps the project needs now.", command: "project_cleanup", params: ["action": .string("plan"), "markers": .bool(false)]),
        .init(uri: "logic://midi/ports", name: "MIDI ports", description: "The server's virtual MIDI port and the MIDI destinations of this Mac.", command: "midi", params: [:]),
        .init(uri: "logic://library", name: "Library", description: "What the Library shows: filter, columns, open path.", command: "library", params: [:]),
        .init(uri: "logic://library/disk", name: "Library on disk", description: "Patch files on this Mac, counted by folder (no Logic needed).", command: "library", params: ["scan": .string("disk")]),
        .init(uri: "logic://plugins", name: "Plug-ins", description: "The plug-in menu read live: Apple and third party (opens a menu for a moment).", command: "plugin_list", params: ["track": .int(0)]),
        .init(uri: "logic://session-players", name: "Session Players", description: "The Session Player editor of the selected region, if any.", command: "session_player", params: [:]),
        .init(uri: "logic://commands", name: "Commands", description: "Every command by domain, with one line each.", command: "help", params: [:]),
        .init(uri: "logic://recipes", name: "Recipes", description: "The order of calls for common jobs (audit, bounce, export, record…).", command: "help", params: ["topic": .string("recipes")]),
        .init(uri: "logic://trace", name: "Recent calls", description: "What the server did lately.", command: "trace", params: [:]),
    ]

    static var resources: [Resource] {
        resourceSpecs.map { Resource(name: $0.name, uri: $0.uri, description: $0.description, mimeType: "application/json") }
    }

    /// Les arguments de la commande qui sert une ressource, ou nil si l'adresse est inconnue.
    static func resourceArguments(uri: String) -> [String: Value]? {
        let wanted = uri.trimmingCharacters(in: .whitespaces).lowercased()
        if wanted.hasPrefix("logic://recipes/"), wanted.count > "logic://recipes/".count {
            return ["command": .string("help"), "params": .object(["topic": .string("recipes"), "recipe": .string(String(wanted.dropFirst("logic://recipes/".count)))])]
        }
        guard let spec = resourceSpecs.first(where: { $0.uri == wanted || $0.uri + "/" == wanted }) else { return nil }
        return ["command": .string(spec.command), "params": .object(spec.params)]
    }
}
