import Foundation

/// One SIP request or response, with headers kept in order and as written.
///
/// Values are stored raw (no unfolding of commas): `Via`, `Route` and `Record-Route` may appear
/// several times or carry several comma-separated values, and `values(_:)` splits those.
struct SipMessage {
    enum StartLine: Equatable {
        case request(method: String, uri: String)
        case response(code: Int, reason: String)
    }

    var start: StartLine
    var headers: [(name: String, value: String)] = []
    var body: String = ""

    init(request method: String, uri: String) {
        start = .request(method: method, uri: uri)
    }

    init(response code: Int, reason: String) {
        start = .response(code: code, reason: reason)
    }

    var isRequest: Bool {
        if case .request = start { return true }
        return false
    }

    var method: String {
        switch start {
        case let .request(method, _): return method
        case .response: return cseq?.method ?? ""
        }
    }

    var requestUri: String {
        if case let .request(_, uri) = start { return uri }
        return ""
    }

    var statusCode: Int {
        if case let .response(code, _) = start { return code }
        return 0
    }

    var reason: String {
        if case let .response(_, reason) = start { return reason }
        return ""
    }

    // MARK: Headers

    static let compact: [String: String] = [
        "v": "via", "f": "from", "t": "to", "i": "call-id", "m": "contact", "l": "content-length",
        "c": "content-type", "k": "supported", "r": "refer-to", "b": "referred-by", "o": "event",
        "x": "session-expires", "e": "content-encoding", "s": "subject", "u": "allow-events",
    ]

    static func canonical(_ name: String) -> String {
        let lower = name.lowercased()
        return compact[lower] ?? lower
    }

    /// The first value of a header (case-insensitive, compact forms understood).
    func header(_ name: String) -> String? {
        let key = SipMessage.canonical(name)
        return headers.first { SipMessage.canonical($0.name) == key }?.value
    }

    /// Every value of a header, comma-separated values split (outside quotes and angle brackets).
    func values(_ name: String) -> [String] {
        let key = SipMessage.canonical(name)
        return headers.filter { SipMessage.canonical($0.name) == key }.flatMap { SipMessage.splitList($0.value) }
    }

    mutating func add(_ name: String, _ value: String) {
        headers.append((name, value))
    }

    mutating func set(_ name: String, _ value: String) {
        remove(name)
        headers.append((name, value))
    }

    mutating func remove(_ name: String) {
        let key = SipMessage.canonical(name)
        headers.removeAll { SipMessage.canonical($0.name) == key }
    }

    var callId: String { header("call-id") ?? "" }
    var from: NameAddr? { header("from").flatMap(NameAddr.parse) }
    var to: NameAddr? { header("to").flatMap(NameAddr.parse) }
    var cseq: (number: Int, method: String)? {
        guard let raw = header("cseq") else { return nil }
        let parts = raw.split(whereSeparator: { $0 == " " || $0 == "\t" })
        guard parts.count >= 2, let n = Int(parts[0]) else { return nil }
        return (n, String(parts[1]).uppercased())
    }

    /// Branch of the top Via.
    var topBranch: String? {
        guard let via = values("via").first else { return nil }
        return SipMessage.param(via, "branch")
    }

    var contentType: String? { header("content-type")?.split(separator: ";").first.map { $0.trimmingCharacters(in: .whitespaces).lowercased() } }

    var hasSdp: Bool { contentType == "application/sdp" && !body.isEmpty }

    // MARK: Serialize

    func serialized() -> String {
        var out: String
        switch start {
        case let .request(method, uri): out = "\(method) \(uri) SIP/2.0\r\n"
        case let .response(code, reason): out = "SIP/2.0 \(code) \(reason)\r\n"
        }
        for h in headers where SipMessage.canonical(h.name) != "content-length" {
            out += "\(h.name): \(h.value)\r\n"
        }
        out += "Content-Length: \(body.utf8.count)\r\n\r\n"
        out += body
        return out
    }

    // MARK: Parse

    static func parse(_ text: String) -> SipMessage? {
        // Header block and body are split at the first empty line.
        let normalized: String
        let separator: String
        if let range = text.range(of: "\r\n\r\n") {
            normalized = String(text[..<range.lowerBound])
            separator = String(text[range.upperBound...])
        } else if let range = text.range(of: "\n\n") {
            normalized = String(text[..<range.lowerBound])
            separator = String(text[range.upperBound...])
        } else {
            normalized = text
            separator = ""
        }
        var lines = normalized.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n")
        // Unfold continuation lines.
        var unfolded: [String] = []
        for line in lines {
            if let first = line.first, first == " " || first == "\t", !unfolded.isEmpty {
                unfolded[unfolded.count - 1] += " " + line.trimmingCharacters(in: .whitespaces)
            } else {
                unfolded.append(line)
            }
        }
        lines = unfolded.filter { !$0.isEmpty }
        guard let first = lines.first else { return nil }
        var msg: SipMessage
        if first.hasPrefix("SIP/2.0 ") {
            let rest = first.dropFirst(8)
            let parts = rest.split(separator: " ", maxSplits: 1, omittingEmptySubsequences: false)
            guard let code = Int(parts[0]) else { return nil }
            msg = SipMessage(response: code, reason: parts.count > 1 ? String(parts[1]) : "")
        } else {
            let parts = first.split(separator: " ")
            guard parts.count == 3, parts[2] == "SIP/2.0" else { return nil }
            msg = SipMessage(request: String(parts[0]).uppercased(), uri: String(parts[1]))
        }
        for line in lines.dropFirst() {
            guard let colon = line.firstIndex(of: ":") else { continue }
            let name = line[..<colon].trimmingCharacters(in: .whitespaces)
            let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            msg.headers.append((name, value))
        }
        if let lenText = msg.header("content-length"), let len = Int(lenText), len >= 0 {
            let bytes = Array(separator.utf8)
            msg.body = String(decoding: bytes.prefix(len), as: UTF8.self)
        } else {
            msg.body = separator
        }
        return msg
    }

    // MARK: Helpers

    /// Splits a header value on commas that are outside quotes and `<...>`.
    static func splitList(_ value: String) -> [String] {
        var out: [String] = []
        var current = ""
        var inQuotes = false
        var inAngle = false
        var escaped = false
        for ch in value {
            if escaped {
                current.append(ch)
                escaped = false
                continue
            }
            switch ch {
            case "\\" where inQuotes:
                escaped = true
                current.append(ch)
            case "\"":
                inQuotes.toggle()
                current.append(ch)
            case "<" where !inQuotes:
                inAngle = true
                current.append(ch)
            case ">" where !inQuotes:
                inAngle = false
                current.append(ch)
            case "," where !inQuotes && !inAngle:
                let t = current.trimmingCharacters(in: .whitespaces)
                if !t.isEmpty { out.append(t) }
                current = ""
            default:
                current.append(ch)
            }
        }
        let t = current.trimmingCharacters(in: .whitespaces)
        if !t.isEmpty { out.append(t) }
        return out
    }

    /// A `;name=value` parameter of a header value (after any `<...>` part), case-insensitive.
    static func param(_ value: String, _ name: String) -> String? {
        var tail = Substring(value)
        if let close = value.lastIndex(of: ">") { tail = value[value.index(after: close)...] }
        for piece in tail.split(separator: ";").dropFirst(tail.hasPrefix(";") ? 0 : 1) {
            let kv = piece.split(separator: "=", maxSplits: 1)
            guard let key = kv.first else { continue }
            if key.trimmingCharacters(in: .whitespaces).lowercased() == name.lowercased() {
                guard kv.count > 1 else { return "" }
                var v = kv[1].trimmingCharacters(in: .whitespaces)
                if v.hasPrefix("\""), v.hasSuffix("\""), v.count >= 2 { v = String(v.dropFirst().dropLast()) }
                return v
            }
        }
        return nil
    }
}

/// `"Display Name" <sip:user@host;params>;tag=abc` or `sip:user@host;tag=abc`.
struct NameAddr: Equatable {
    var displayName: String
    /// The URI as written, without angle brackets.
    var uri: String
    /// Header parameters after the URI (`tag`, `expires`, ...), keys lower-cased, order kept.
    var params: [(String, String?)]

    static func == (a: NameAddr, b: NameAddr) -> Bool {
        a.displayName == b.displayName && a.uri == b.uri && a.params.map { $0.0 } == b.params.map { $0.0 }
            && a.params.map { $0.1 } == b.params.map { $0.1 }
    }

    var tag: String? { param("tag") }

    func param(_ name: String) -> String? {
        params.first { $0.0 == name.lowercased() }.map { $0.1 ?? "" }
    }

    var user: String { SipUri.user(of: uri) }

    static func parse(_ raw: String) -> NameAddr? {
        let s = raw.trimmingCharacters(in: .whitespaces)
        var display = ""
        var uri: String
        var rest: Substring
        if let lt = SipMessage.firstUnquoted(s, "<"), let gt = s[lt...].firstIndex(of: ">") {
            display = s[..<lt].trimmingCharacters(in: .whitespaces)
            if display.hasPrefix("\""), display.hasSuffix("\""), display.count >= 2 {
                display = String(display.dropFirst().dropLast()).replacingOccurrences(of: "\\\"", with: "\"")
                    .replacingOccurrences(of: "\\\\", with: "\\")
            }
            uri = String(s[s.index(after: lt)..<gt])
            rest = s[s.index(after: gt)...]
        } else {
            // addr-spec without brackets: params after the URI belong to the header.
            if let semi = s.firstIndex(of: ";") {
                uri = String(s[..<semi])
                rest = s[semi...]
            } else {
                uri = s
                rest = ""
            }
        }
        guard !uri.isEmpty else { return nil }
        var params: [(String, String?)] = []
        for piece in rest.split(separator: ";") {
            let kv = piece.split(separator: "=", maxSplits: 1)
            guard let k = kv.first?.trimmingCharacters(in: .whitespaces), !k.isEmpty else { continue }
            params.append((k.lowercased(), kv.count > 1 ? kv[1].trimmingCharacters(in: .whitespaces) : nil))
        }
        return NameAddr(displayName: display, uri: uri, params: params)
    }

    func serialized() -> String {
        var out = ""
        if !displayName.isEmpty {
            let escaped = displayName.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
            out = "\"\(escaped)\" "
        }
        out += "<\(uri)>"
        for (k, v) in params {
            out += ";\(k)"
            if let v = v { out += "=\(v)" }
        }
        return out
    }

    func with(tag: String) -> NameAddr {
        var copy = self
        copy.params.removeAll { $0.0 == "tag" }
        copy.params.append(("tag", tag))
        return copy
    }
}

enum SipUri {
    /// The user part of `sip:user@host`, unescaped; empty when there is none.
    static func user(of uri: String) -> String {
        var s = Substring(uri)
        if let colon = s.firstIndex(of: ":") { s = s[s.index(after: colon)...] }
        guard let at = s.firstIndex(of: "@") else { return "" }
        let user = s[..<at].split(separator: ";").first.map(String.init) ?? ""
        return user.removingPercentEncoding ?? user
    }

    /// The host part of `sip:user@host:port;params`.
    static func host(of uri: String) -> String {
        var s = Substring(uri)
        if let colon = s.firstIndex(of: ":") { s = s[s.index(after: colon)...] }
        if let at = s.firstIndex(of: "@") { s = s[s.index(after: at)...] }
        let end = s.firstIndex { $0 == ";" || $0 == "?" || $0 == ">" } ?? s.endIndex
        var host = s[..<end]
        if !host.hasPrefix("["), let colon = host.lastIndex(of: ":") { host = host[..<colon] }
        return String(host)
    }
}

extension SipMessage {
    static func firstUnquoted(_ s: String, _ ch: Character) -> String.Index? {
        var inQuotes = false
        var escaped = false
        var i = s.startIndex
        while i < s.endIndex {
            let c = s[i]
            if escaped {
                escaped = false
            } else if c == "\\" && inQuotes {
                escaped = true
            } else if c == "\"" {
                inQuotes.toggle()
            } else if c == ch && !inQuotes {
                return i
            }
            i = s.index(after: i)
        }
        return nil
    }
}

enum SipRandom {
    private static let alphabet = Array("abcdefghijklmnopqrstuvwxyz0123456789")

    static func token(_ length: Int) -> String {
        String((0..<length).map { _ in alphabet.randomElement()! })
    }

    static func branch() -> String { "z9hG4bK" + token(16) }
    static func tag() -> String { token(10) }
    static func callId() -> String { token(22) }
}
