import Foundation

/// The little JSON the host writes by hand (its messages are small and fixed in shape).
enum Json {
    /// A JSON string literal, safe to embed in a message.
    static func str(_ s: String) -> String {
        var out = "\""
        for u in s.unicodeScalars {
            switch u {
            case "\"": out += "\\\""
            case "\\": out += "\\\\"
            case "\n": out += "\\n"
            case "\r": out += "\\r"
            case "\t": out += "\\t"
            case "\u{2028}": out += "\\u2028"
            case "\u{2029}": out += "\\u2029"
            default:
                if u.value < 0x20 { out += String(format: "\\u%04x", u.value) } else { out.unicodeScalars.append(u) }
            }
        }
        return out + "\""
    }

    /// A number with three decimals (0 for NaN or infinity, which JSON cannot hold).
    static func num(_ v: Double) -> String {
        guard v.isFinite else { return "0" }
        return String(format: "%.3f", v)
    }
}
