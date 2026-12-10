import Foundation

/// Which push service a phone's token belongs to.
public enum PushPlatform: String, Sendable {
    /// iOS VoIP push (PushKit).
    case apns
    /// Android, Firebase Cloud Messaging.
    case fcm
}

/// The phone's push token, as the app got it from PushKit (or Firebase on Android).
public struct PushRegistration: Equatable, Sendable {
    public var token: String
    /// The app's bundle id (iOS) or package name (Android): the app the push key is for.
    public var appId: String
    public var platform: PushPlatform
    /// A debug build: Apple's development push environment.
    public var sandbox: Bool

    public init(token: String, appId: String, platform: PushPlatform = .apns, sandbox: Bool = false) {
        self.token = token
        self.appId = appId
        self.platform = platform
        self.sandbox = sandbox
    }

    /// A PushKit token (binary) as the hex string VoiceKit expects.
    public static func hex(_ data: Data) -> String { data.map { String(format: "%02x", $0) }.joined() }
}

/// A push from VoiceKit. Pass the payload's dictionary to `parse`: iOS VoIP pushes carry the
/// fields under `vk`, Firebase data messages as `vk_` strings.
public struct PushMessage: Equatable, Sendable {
    /// "call" (ringing) or "cancel" (stopped ringing: answered elsewhere or the caller left).
    public var type: String
    /// The VoiceKit call id, the same as `CallInfo.callId` once the call arrives.
    public var callId: String
    /// Caller number.
    public var from: String
    /// Caller name, when known.
    public var name: String?
    /// The extension called.
    public var `extension`: String?
    /// The queue, for queue calls.
    public var queue: String?
    /// For cancels: "answered" or "ended".
    public var reason: String?
    /// When VoiceKit sent it.
    public var sentAt: Date?

    public var isCall: Bool { type == "call" }
    public var isCancel: Bool { type == "cancel" }

    public static func isVoiceKit(_ payload: [AnyHashable: Any]) -> Bool { parse(payload) != nil }

    public static func parse(_ payload: [AnyHashable: Any]) -> PushMessage? {
        var fields: [String: Any] = [:]
        if let vk = payload["vk"] as? [String: Any] {
            fields = vk
        } else {
            for (k, v) in payload {
                if let k = k as? String, k.hasPrefix("vk_") { fields[String(k.dropFirst(3))] = v }
            }
        }
        func text(_ k: String) -> String? {
            switch fields[k] {
            case let s as String: return s.isEmpty ? nil : s
            case let n as NSNumber: return n.stringValue
            default: return nil
            }
        }
        guard let type = text("type"), let callId = text("call_id") else { return nil }
        let sent = text("sent_at").flatMap(Double.init).map { Date(timeIntervalSince1970: $0 / 1000) }
        return PushMessage(type: type, callId: callId, from: text("from") ?? "", name: text("name"),
                           extension: text("extension"), queue: text("queue"), reason: text("reason"), sentAt: sent)
    }
}

/// HTTP for the push device API (tests replace it).
public protocol PushHTTP: Sendable {
    func send(method: String, url: URL, authorization: String, body: Data, completion: @escaping (Int, Data?) -> Void)
}

final class URLSessionPushHTTP: PushHTTP, @unchecked Sendable {
    private let session: URLSession = {
        let c = URLSessionConfiguration.ephemeral
        c.timeoutIntervalForRequest = 15
        return URLSession(configuration: c)
    }()

    func send(method: String, url: URL, authorization: String, body: Data, completion: @escaping (Int, Data?) -> Void) {
        var req = URLRequest(url: url)
        req.httpMethod = method
        req.setValue(authorization, forHTTPHeaderField: "Authorization")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = body
        session.dataTask(with: req) { data, res, _ in
            completion((res as? HTTPURLResponse)?.statusCode ?? 0, data)
        }.resume()
    }
}

enum PushBody {
    static func device(_ t: SdkToken, deviceId: String, _ p: PushRegistration?) -> Data {
        var o: [String: Any] = ["sip_domain": t.sipDomain, "device_id": deviceId]
        if let p {
            o["platform"] = p.platform.rawValue
            o["app_id"] = p.appId
            o["token"] = p.token
            o["sandbox"] = p.sandbox
        }
        return (try? JSONSerialization.data(withJSONObject: o, options: [.sortedKeys])) ?? Data()
    }

    /// HTTP Basic with the SIP credentials: the API checks them like the edge does.
    static func basic(_ t: SdkToken) -> String {
        "Basic " + Data("\(t.sipUsername):\(t.sipPassword)".utf8).base64EncodedString()
    }
}
