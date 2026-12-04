import Foundation
import MCP

// Nucleus Blast · lecture des paramètres d'une commande.
// Un agent envoie parfois "3" pour 3 ou "true" pour true : on accepte ces formes, sauf pour les confirmations.

/// Texte du premier paramètre présent parmi `keys` (`fallback` si aucun, "" par défaut). Un nombre est rendu en texte.
func stringParam(_ params: [String: Value], _ keys: String..., default fallback: String = "") -> String {
    for key in keys {
        guard let value = params[key] else { continue }
        switch value {
        case .string(let s): return s
        case .int(let i): return String(i)
        case .double(let d): return d == d.rounded() && abs(d) < 1e15 ? String(Int(d)) : String(d)
        case .bool(let b): return b ? "true" : "false"
        default: continue
        }
    }
    return fallback
}

/// Entier du premier paramètre présent parmi `keys` (nombre entier, ou texte qui en est un).
func intParamOrNil(_ params: [String: Value], _ keys: String...) -> Int? {
    for key in keys {
        guard let value = params[key] else { continue }
        switch value {
        case .int(let i): return i
        case .double(let d): if d == d.rounded(), abs(d) < 1e15 { return Int(d) }
        case .string(let s): if let i = Int(s.trimmingCharacters(in: .whitespaces)) { return i }
        default: break
        }
    }
    return nil
}

/// Nombre du premier paramètre présent parmi `keys` (entier, décimal, ou texte ; la virgule décimale est acceptée).
func doubleParamOrNil(_ params: [String: Value], _ keys: String...) -> Double? {
    for key in keys {
        guard let value = params[key] else { continue }
        switch value {
        case .double(let d): return d
        case .int(let i): return Double(i)
        case .string(let s):
            if let d = Double(s.trimmingCharacters(in: .whitespaces).replacingOccurrences(of: ",", with: ".")) { return d }
        default: break
        }
    }
    return nil
}

/// Booléen du premier paramètre présent parmi `keys` : true / false, ou les textes true, false, on, off, yes, no, 1, 0.
func boolParamOrNil(_ params: [String: Value], _ keys: String...) -> Bool? {
    for key in keys {
        guard let value = params[key] else { continue }
        switch value {
        case .bool(let b): return b
        case .int(let i): if i == 0 || i == 1 { return i == 1 }
        case .string(let s):
            switch s.trimmingCharacters(in: .whitespaces).lowercased() {
            case "true", "on", "yes", "1": return true
            case "false", "off", "no", "0": return false
            default: break
            }
        default: break
        }
    }
    return nil
}

/// Lecture STRICTE d'un booléen : seul un vrai `true` / `false` JSON compte. Sert aux confirmations (`confirmed`) :
/// un texte "true" n'est pas un accord.
enum StrictBool: Equatable {
    case missing
    case value(Bool)
    case invalid
}

func strictBoolParam(_ params: [String: Value], _ keys: String...) -> StrictBool {
    for key in keys {
        guard let value = params[key] else { continue }
        if case .bool(let b) = value { return .value(b) }
        return .invalid
    }
    return .missing
}

/// Un entier exact tiré d'une valeur JSON (entier, ou nombre sans partie décimale dans les bornes d'Int), sinon nil.
/// `Int(Double)` fait tomber le programme sur 1e20 ou NaN : jamais utilisé directement (relecture du 11/11/2026).
func exactInt(_ value: Value) -> Int? {
    if let i = value.intValue { return i }
    guard let d = value.doubleValue, d.isFinite, abs(d) < 9.0e15 else { return nil }
    return Int(exactly: d)
}
