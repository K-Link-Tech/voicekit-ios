import CryptoKit
import Foundation

/// A `WWW-Authenticate` / `Proxy-Authenticate` Digest challenge (RFC 2617 / 3261, MD5 only).
struct DigestChallenge: Equatable {
    var realm: String
    var nonce: String
    var opaque: String?
    var algorithm: String?
    var qop: [String]
    var stale: Bool

    static func parse(_ header: String) -> DigestChallenge? {
        let trimmed = header.trimmingCharacters(in: .whitespaces)
        guard trimmed.lowercased().hasPrefix("digest") else { return nil }
        var fields: [String: String] = [:]
        for part in SipMessage.splitList(String(trimmed.dropFirst(6))) {
            let kv = part.split(separator: "=", maxSplits: 1)
            guard kv.count == 2 else { continue }
            var v = kv[1].trimmingCharacters(in: .whitespaces)
            if v.hasPrefix("\""), v.hasSuffix("\""), v.count >= 2 { v = String(v.dropFirst().dropLast()) }
            fields[kv[0].trimmingCharacters(in: .whitespaces).lowercased()] = v
        }
        guard let realm = fields["realm"], let nonce = fields["nonce"] else { return nil }
        let algorithm = fields["algorithm"]
        if let a = algorithm, a.uppercased() != "MD5" { return nil }
        let qop = (fields["qop"] ?? "").split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces).lowercased() }.filter { !$0.isEmpty }
        return DigestChallenge(realm: realm, nonce: nonce, opaque: fields["opaque"], algorithm: algorithm, qop: qop,
                               stale: fields["stale"]?.lowercased() == "true")
    }
}

enum Digest {
    static func md5(_ s: String) -> String {
        Insecure.MD5.hash(data: Data(s.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    /// The `Authorization` / `Proxy-Authorization` header value answering `challenge`.
    static func authorization(challenge c: DigestChallenge, method: String, uri: String, username: String,
                              password: String, nonceCount: Int = 1, cnonce: String = SipRandom.token(16)) -> String {
        let ha1 = md5("\(username):\(c.realm):\(password)")
        let ha2 = md5("\(method):\(uri)")
        var out = "Digest username=\"\(username)\", realm=\"\(c.realm)\", nonce=\"\(c.nonce)\", uri=\"\(uri)\""
        if c.qop.contains("auth") {
            let nc = String(format: "%08x", nonceCount)
            let response = md5("\(ha1):\(c.nonce):\(nc):\(cnonce):auth:\(ha2)")
            out += ", response=\"\(response)\", qop=auth, nc=\(nc), cnonce=\"\(cnonce)\""
        } else {
            out += ", response=\"\(md5("\(ha1):\(c.nonce):\(ha2)"))\""
        }
        out += ", algorithm=MD5"
        if let opaque = c.opaque { out += ", opaque=\"\(opaque)\"" }
        return out
    }
}
