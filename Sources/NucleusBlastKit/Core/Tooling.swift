import Foundation
import MCP

// Nucleus Blast · forme des réponses et définition d'un outil à commandes.

/// Réponse d'outil faite d'un seul bloc de texte (du JSON chez nous).
func toolTextResult(_ text: String, isError: Bool = false) -> CallTool.Result {
    CallTool.Result(content: [.text(text: text, annotations: nil, _meta: nil)], isError: isError)
}

/// Un outil qui reçoit `command` (texte) et `params` (objet libre, propre à chaque commande).
func commandTool(name: String, description: String, commandDescription: String) -> Tool {
    Tool(
        name: name,
        description: description,
        inputSchema: .object([
            "type": .string("object"),
            "properties": .object([
                "command": .object(["type": .string("string"), "description": .string(commandDescription)]),
                "params": .object(["type": .string("object"), "description": .string("Command-specific parameters")]),
            ]),
            "required": .array([.string("command")]),
        ])
    )
}
