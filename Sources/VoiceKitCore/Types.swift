import Foundation

/// The response of `POST /v1/tenants/{tenant_id}/agents/{external_user_id}/sdk-token`.
///
/// Your backend calls that endpoint with its VoiceKit API key (never the app) and passes the JSON
/// to the app. Decode it with `SdkToken.decode(_:)`, which also accepts `{ "token": { ... } }`.
public struct SdkToken: Codable, Equatable, Sendable {
    /// "<expires>:<extension>", the SIP authorization user.
    public var sipUsername: String
    /// Short-lived password (HMAC), valid until `expiresAt`.
    public var sipPassword: String
    /// The tenant's SIP domain, e.g. "t739cc564aa8c.sip.voicekit.cloud".
    public var sipDomain: String
    /// The agent's extension number, e.g. "1000".
    public var `extension`: String
    /// WebSocket URL, e.g. "wss://edge.voicekit.cloud/ws".
    public var wsUrl: String
    public var expiresAt: Date
    /// The country (ISO 3166 alpha-2) the tenant's local numbers are read in, when known.
    public var dialCountry: String?

    public init(sipUsername: String, sipPassword: String, sipDomain: String, extension: String, wsUrl: String,
                expiresAt: Date, dialCountry: String? = nil) {
        self.sipUsername = sipUsername
        self.sipPassword = sipPassword
        self.sipDomain = sipDomain
        self.extension = `extension`
        self.wsUrl = wsUrl
        self.expiresAt = expiresAt
        self.dialCountry = dialCountry
    }

    enum CodingKeys: String, CodingKey {
        case sipUsername = "sip_username", sipPassword = "sip_password", sipDomain = "sip_domain"
        case `extension`, wsUrl = "ws_url", expiresAt = "expires_at", dialCountry = "dial_country"
    }

    private struct Wrapped: Decodable { var token: SdkToken }

    /// Decodes the sdk-token JSON as your backend returned it.
    public static func decode(_ data: Data) throws -> SdkToken {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .custom { d in
            let text = try d.singleValueContainer().decode(String.self)
            if let date = SdkToken.parseDate(text) { return date }
            throw DecodingError.dataCorrupted(.init(codingPath: d.codingPath, debugDescription: "Not an RFC 3339 time: \(text)"))
        }
        if let wrapped = try? decoder.decode(Wrapped.self, from: data) { return wrapped.token }
        return try decoder.decode(SdkToken.self, from: data)
    }

    static func parseDate(_ text: String) -> Date? {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let d = f.date(from: text) { return d }
        f.formatOptions = [.withInternetDateTime]
        return f.date(from: text)
    }
}

/// Where the phone is in its life.
public enum RegistrationState: String, Sendable {
    /// Not started, or stopped.
    case idle
    /// Fetching a token, opening the WebSocket, registering.
    case connecting
    /// Ready to make and take calls.
    case registered
    /// The connection dropped or registration lapsed; retrying by itself.
    case reconnecting
    /// Gave up (bad credentials, or the token provider keeps failing). Call `start()` again.
    case failed
}

public enum CallDirection: String, Sendable {
    case inbound, outbound
}

public enum CallStatus: String, Sendable {
    /// Incoming, not answered yet.
    case ringing
    /// Outgoing, no answer from the network yet.
    case calling
    /// Outgoing and ringing at the far end, or an answer being set up.
    case connecting
    case talking
    /// Put on hold by this phone.
    case hold
    case ended
}

public struct CallQuality: Equatable, Sendable {
    /// Seconds.
    public var jitter: Double?
    /// 0-100 percent of inbound packets lost.
    public var packetLoss: Double?
    /// Round-trip time in seconds.
    public var rtt: Double?
    /// Estimated MOS, 1-4.5. Below 3.5 people start to notice.
    public var mos: Double?
    public var codec: String?

    public init(jitter: Double? = nil, packetLoss: Double? = nil, rtt: Double? = nil, mos: Double? = nil, codec: String? = nil) {
        self.jitter = jitter
        self.packetLoss = packetLoss
        self.rtt = rtt
        self.mos = mos
        self.codec = codec
    }

    /// E-model approximation (ITU-T G.107, simplified), the same as the web SDK.
    public static func mos(rtt: Double?, jitter: Double?, packetLoss: Double?) -> Double? {
        guard rtt != nil || jitter != nil || packetLoss != nil else { return nil }
        let latency = (rtt ?? 0) * 1000 / 2 + (jitter ?? 0) * 1000 * 2 + 10
        var r = latency < 160 ? 93.2 - latency / 40 : 93.2 - (latency - 120) / 10
        r -= (packetLoss ?? 0) * 2.5
        r = max(0, min(100, r))
        let mos = 1 + 0.035 * r + 0.000007 * r * (r - 60) * (100 - r)
        return (max(1, min(4.5, mos)) * 100).rounded() / 100
    }
}

public enum EndOriginator: String, Sendable {
    case local, remote, system
}

public struct CallEndInfo: Equatable, Sendable {
    public var originator: EndOriginator
    /// "Terminated", "Rejected", "Busy", "Unavailable", "Not Found", "No Answer", "Canceled",
    /// "Connection Error", ...
    public var cause: String
    /// SIP status code when the call failed before it was answered.
    public var statusCode: Int?
    /// Seconds the call was connected (0 if never answered).
    public var duration: Int
}

/// A call as plain data.
public struct CallInfo: Equatable, Sendable {
    /// SDK call id; pass it to `phone.call(id:)`.
    public var id: String
    /// VoiceKit call id (`X-VK-Call-Id`), once known. Use it with the Calls API.
    public var callId: String?
    public var direction: CallDirection
    public var status: CallStatus
    /// Number or extension, e.g. "+14155550123" or "1002".
    public var number: String
    public var name: String
    /// Queue name for queue calls, else nil.
    public var queue: String?
    /// The `X-*` headers of an incoming call (lower-case names).
    public var headers: [String: String]
    public var muted: Bool
    public var held: Bool
    public var answeredAt: Date?
    public var quality: CallQuality?
    public var end: CallEndInfo?

    /// Seconds since answer.
    public var duration: Int {
        guard let a = answeredAt else { return 0 }
        return max(0, Int(Date().timeIntervalSince(a).rounded()))
    }
}

public struct PhoneError: Error, Equatable, Sendable, CustomStringConvertible {
    public enum Code: String, Sendable {
        case tokenFailed = "token_failed"
        case tokenInvalid = "token_invalid"
        case registrationRefused = "registration_refused"
        case microphoneDenied = "microphone_denied"
        case notStarted = "not_started"
        case callFailed = "call_failed"
        case invalidTarget = "invalid_target"
    }

    public var code: Code
    /// Plain-language text you can show as is.
    public var message: String

    public init(_ code: Code, _ message: String) {
        self.code = code
        self.message = message
    }

    public var description: String { "\(code.rawValue): \(message)" }
}

/// A snapshot of the phone.
public struct PhoneState: Equatable, Sendable {
    public var registration: RegistrationState
    public var connected: Bool
    public var `extension`: String?
    /// Every call not yet ended, oldest first.
    public var calls: [CallInfo]
    /// The last error, cleared when the phone registers again.
    public var error: PhoneError?

    /// The newest ringing incoming call.
    public var incoming: CallInfo? { calls.last { $0.direction == .inbound && $0.status == .ringing } }
    /// The newest call that is not a ringing incoming one.
    public var active: CallInfo? { calls.last { !($0.direction == .inbound && $0.status == .ringing) } }
}

/// The audio side of one call. `VoiceKit` provides one built on WebRTC; tests use fakes.
///
/// Every callback may run on any thread.
public protocol MediaSession: AnyObject {
    /// Creates an offer, sets it as the local description, waits for ICE gathering and returns
    /// the complete SDP. `iceRestart` asks for new ICE credentials (after a network change).
    func createOffer(iceRestart: Bool, _ done: @escaping (Result<String, Error>) -> Void)
    /// Sets the remote offer, creates the answer, sets it locally, waits for ICE gathering and
    /// returns the complete SDP.
    func createAnswer(offer: String, _ done: @escaping (Result<String, Error>) -> Void)
    /// Sets the answer to our last offer. May be called twice for one offer (early media in a
    /// 183, then the 200): the session handles an answer arriving when it is already stable.
    func setAnswer(_ sdp: String, _ done: @escaping (Error?) -> Void)
    /// Drops a local offer that was not answered.
    func rollback()
    /// Direction for the next offer: hold (send only) or not.
    func setHold(_ held: Bool)
    func setMuted(_ muted: Bool)
    /// Sends RFC 4733 tones. Returns false when the media path cannot send them.
    func sendDtmf(_ tones: String) -> Bool
    func quality(_ done: @escaping (CallQuality?) -> Void)
    func close()
}

/// Makes media sessions and is told when calls come and go (to manage the audio session).
public protocol MediaEngine: AnyObject {
    func makeSession() -> MediaSession
}

public enum CallWaiting: Sendable {
    /// A second incoming call rings while one is in progress.
    case allow
    /// A second incoming call is refused with 486 Busy Here.
    case reject
}
