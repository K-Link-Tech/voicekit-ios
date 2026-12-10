import Foundation
@testable import VoiceKitCore
import XCTest

final class FakeTransport: SipTransport {
    var onOpen: (() -> Void)?
    var onClose: ((Error?) -> Void)?
    var onMessage: ((String) -> Void)?
    private(set) var queue: DispatchQueue?
    private(set) var url: URL?
    private let lock = NSLock()
    private var _sent: [SipMessage] = []
    var closed = false
    var autoOpen = true

    var sent: [SipMessage] {
        lock.lock()
        defer { lock.unlock() }
        return _sent
    }

    func connect(url: URL, queue: DispatchQueue) {
        self.url = url
        self.queue = queue
        if autoOpen { queue.async { self.onOpen?() } }
    }

    func send(_ text: String) {
        guard let m = SipMessage.parse(text) else { return XCTFail("unparsable message sent:\n\(text)") }
        // Every message we send must survive a round trip unchanged.
        XCTAssertEqual(SipMessage.parse(m.serialized())?.serialized(), m.serialized())
        lock.lock()
        _sent.append(m)
        lock.unlock()
    }

    func close() { closed = true }

    func deliver(_ text: String) {
        queue?.async { self.onMessage?(text) }
    }

    func drop() {
        queue?.async { self.onClose?(nil) }
    }

    func requests(_ method: String) -> [SipMessage] { sent.filter { $0.isRequest && $0.method == method } }
    func responses(_ code: Int) -> [SipMessage] { sent.filter { !$0.isRequest && $0.statusCode == code } }
}

final class FakeMediaSession: MediaSession {
    var offers = 0
    var answersSet: [String] = []
    var offersAnswered: [String] = []
    var held = false
    var muted = false
    var closed = false
    var rolledBack = 0
    var iceRestarts = 0
    var dtmf: [String] = []
    var dtmfWorks = true

    func createOffer(iceRestart: Bool, _ done: @escaping (Result<String, Error>) -> Void) {
        offers += 1
        if iceRestart { iceRestarts += 1 }
        let sdp = "v=0\r\no=- 1 \(offers) IN IP4 0.0.0.0\r\ns=offer\r\na=\(held ? "sendonly" : "sendrecv")\r\n"
        DispatchQueue.global().async { done(.success(sdp)) }
    }

    func createAnswer(offer: String, _ done: @escaping (Result<String, Error>) -> Void) {
        offersAnswered.append(offer)
        DispatchQueue.global().async { done(.success("v=0\r\ns=answer\r\n")) }
    }

    func setAnswer(_ sdp: String, _ done: @escaping (Error?) -> Void) {
        answersSet.append(sdp)
        DispatchQueue.global().async { done(nil) }
    }

    func rollback() { rolledBack += 1 }
    func setHold(_ held: Bool) { self.held = held }
    func setMuted(_ muted: Bool) { self.muted = muted }
    func sendDtmf(_ tones: String) -> Bool {
        dtmf.append(tones)
        return dtmfWorks
    }
    func quality(_ done: @escaping (CallQuality?) -> Void) { done(CallQuality(jitter: 0.01, packetLoss: 0, rtt: 0.05, mos: 4.3, codec: "opus")) }
    func close() { closed = true }
}

final class FakeMediaEngine: MediaEngine {
    var sessions: [FakeMediaSession] = []
    func makeSession() -> MediaSession {
        let s = FakeMediaSession()
        sessions.append(s)
        return s
    }
}

final class RecordingDelegate: PhoneDelegate {
    private let lock = NSLock()
    private var _events: [String] = []
    var events: [String] {
        lock.lock()
        defer { lock.unlock() }
        return _events
    }
    var incoming: [Call] = []
    func add(_ e: String) {
        lock.lock()
        _events.append(e)
        lock.unlock()
    }
    func phone(_ phone: Phone, registrationChanged state: RegistrationState) { add("reg:\(state.rawValue)") }
    func phone(_ phone: Phone, incomingCall call: Call) {
        lock.lock()
        incoming.append(call)
        lock.unlock()
        add("incoming:\(call.info.number)")
    }
    func phone(_ phone: Phone, callEnded call: Call, info: CallEndInfo) { add("ended:\(info.originator.rawValue):\(info.cause)") }
    func phone(_ phone: Phone, call: Call, transferSucceeded succeeded: Bool, statusCode: Int?) { add("transfer:\(succeeded)") }
    func phone(_ phone: Phone, error: PhoneError) { add("error:\(error.code.rawValue)") }
    func phone(_ phone: Phone, pushRegistered ready: Bool) { add("push:\(ready)") }
}

let testToken = SdkToken(sipUsername: "1999999999:1000", sipPassword: "secret", sipDomain: "t1.sip.example.com",
                         extension: "1000", wsUrl: "wss://edge.example.com/ws", expiresAt: Date().addingTimeInterval(3600))

/// Waits (up to `timeout`) until `condition` holds, checking it on the phone's queue.
func waitUntil(_ phone: Phone, timeout: TimeInterval = 3, file: StaticString = #filePath, line: UInt = #line,
               _ condition: @escaping () -> Bool) {
    let deadline = Date().addingTimeInterval(timeout)
    while Date() < deadline {
        if phone.queue.sync(execute: condition) { return }
        Thread.sleep(forTimeInterval: 0.01)
    }
    XCTFail("condition not met in \(timeout)s", file: file, line: line)
}

/// A response to `req` as the edge would send it.
func reply(to req: SipMessage, _ code: Int, _ reason: String, toTag: String? = nil, extra: [(String, String)] = [],
           body: String = "") -> String {
    var res = SipMessage(response: code, reason: reason)
    for v in req.values("via") { res.add("Via", v + ";received=203.0.113.5") }
    res.add("From", req.header("from")!)
    var to = req.header("to")!
    if let tag = toTag, !to.contains("tag=") { to += ";tag=\(tag)" }
    res.add("To", to)
    res.add("Call-ID", req.callId)
    res.add("CSeq", req.header("cseq")!)
    for (k, v) in extra { res.add(k, v) }
    if !body.isEmpty {
        res.add("Content-Type", "application/sdp")
        res.body = body
    }
    return res.serialized()
}

final class FakePushHTTP: PushHTTP, @unchecked Sendable {
    private let lock = NSLock()
    private var _sent: [(method: String, url: URL, auth: String, body: [String: Any])] = []
    var status = 200
    var reply = #"{"push_ready":true}"#
    var sent: [(method: String, url: URL, auth: String, body: [String: Any])] {
        lock.lock(); defer { lock.unlock() }
        return _sent
    }
    func send(method: String, url: URL, authorization: String, body: Data, completion: @escaping (Int, Data?) -> Void) {
        let o = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any] ?? [:]
        lock.lock(); _sent.append((method, url, authorization, o)); lock.unlock()
        completion(status, Data(reply.utf8))
    }
}
