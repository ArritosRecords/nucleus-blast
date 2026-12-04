import Foundation

// Nucleus Blast · les endroits du disque et les réglages d'environnement que le serveur utilise.
// Tout est ici pour qu'aucun chemin propre à un Mac ne traîne dans les commandes.

enum Places {
    private static func environment(_ names: String...) -> String? {
        for name in names {
            if let value = ProcessInfo.processInfo.environment[name], !value.isEmpty { return value }
        }
        return nil
    }

    /// Dossier de données du serveur : `NUCLEUS_BLAST_HOME`, sinon « Nucleus Blast » dans Application Support.
    static var home: URL {
        if let forced = environment("NUCLEUS_BLAST_HOME") { return URL(fileURLWithPath: forced, isDirectory: true) }
        return URL(fileURLWithPath: NSHomeDirectory() + "/Library/Application Support/Nucleus Blast", isDirectory: true)
    }

    /// Où `sequence` pose son fichier MIDI le temps que Logic l'importe. Le panneau de fichiers de Logic ne montre pas
    /// ~/Library, et un dossier neuf sous Musique n'y apparaît pas (mesuré le 11/11/2026) : on passe par le Bureau, seul
    /// emplacement vérifié. Le fichier puis le dossier sont retirés après l'import. `NUCLEUS_BLAST_TRANSIT` impose le sien.
    static var midiImport: URL {
        if let forced = environment("NUCLEUS_BLAST_TRANSIT") { return URL(fileURLWithPath: forced, isDirectory: true) }
        return URL(fileURLWithPath: desktop + "/Nucleus Blast (import)", isDirectory: true)
    }

    /// L'inventaire des commandes de Logic que lit `find` : `NUCLEUS_BLAST_MENUS_INDEX`, sinon `menus-index.json` dans le
    /// dossier de données (`install.sh` l'y pose depuis `Resources/`).
    static var menusIndex: String {
        if let forced = environment("NUCLEUS_BLAST_MENUS_INDEX", "NUCLE_MENUS_INDEX") { return forced }
        return home.appendingPathComponent("menus-index.json").path
    }

    /// Les projets modèles de `template` : `NUCLEUS_BLAST_TEMPLATES`, sinon « Templates » dans le dossier de données.
    /// Logic les reçoit du système (comme un double-clic) : aucun panneau de fichiers, donc ~/Library convient.
    static var templates: URL {
        if let forced = environment("NUCLEUS_BLAST_TEMPLATES") { return URL(fileURLWithPath: forced, isDirectory: true) }
        return home.appendingPathComponent("Templates", isDirectory: true)
    }

    /// Le Bureau : Logic y rend ses bounces et ses exports avant qu'on les range à leur vraie place.
    static var desktop: String { NSHomeDirectory() + "/Desktop" }

    /// Nom d'un dossier ou d'un fichier de dépôt provisoire sur le Bureau.
    static func stagingName(_ kind: String) -> String { "nucleus-\(kind)-\(Int(Date().timeIntervalSince1970))" }

    /// Fichier de journal de mise au point des gestes de souris, si l'utilisateur en demande un.
    static var debugLog: String? { environment("NUCLEUS_BLAST_DEBUG", "NUCLE_MOUSE_DEBUG") }

    /// Verrou qui empêche deux gestes de souris en même temps, entre appels et entre serveurs. Il garde le nom utilisé par
    /// l'ancien serveur tant que celui-ci peut encore tourner sur le même Mac : les deux s'excluent ainsi l'un l'autre.
    static var gestureLock: String { NSTemporaryDirectory() + "logic-pro-mcp-nucle-gesture.lock" }
}
