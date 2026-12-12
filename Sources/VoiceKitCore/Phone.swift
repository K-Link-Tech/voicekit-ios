import Foundation
#if canImport(Network)
import Network
#endif

/// Receives phone and call events on `Phone.Configuration.callbackQueue` (main by default).
/// Every method has an empty default.
public protocol PhoneDelegate: AnyObject {
    func phone(_ phone: Phone, registrationChanged state: RegistrationState)
    func phone(_ phone: Phone, incomingCall call: Call)
    /// Status, mute, hold or call id changed.
    func phone(_ phone: Phone, callChanged call: Call)
    func phone(_ phone: Phone, callEnded call: Call, info: CallEndInfo)
    func phone(_ phone: Phone, call: Call, quality: CallQuality)
    /// A blind or attended transfer finished: `succeeded` false when the far end refused it.
    func phone(_ phone: Phone, call: Call, transferSucceeded succeeded: Bool, statusCode: Int?)
    func phone(_ phone: Phone, error: PhoneError)
    /// Any change at all, with the new snapshot. Handy for UI state.
    func phone(_ phone: Phone, stateChanged state: PhoneState)
    /// The push token reached VoiceKit. `ready` false: the account has no push key for this app yet.
    func phone(_ phone: Phone, pushRegistered ready: Bool)
}

public extension PhoneDelegate {
    func phone(_ phone: Phone, registrationChanged state: RegistrationState) {}
    func phone(_ phone: Phone, incomingCall call: Call) {}
    func phone(_ phone: Phone, callChanged call: Call) {}
    func phone(_ phone: Phone, callEnded call: Call, info: CallEndInfo) {}
    func phone(_ phone: Phone, call: Call, quality: CallQuality) {}
    func phone(_ phone: Phone, call: Call, transferSucceeded succeeded: Bool, statusCode: Int?) {}
    func phone(_ phone: Phone, error: PhoneError) {}
    func phone(_ phone: Phone, stateChanged state: PhoneState) {}
    func phone(_ phone: Phone, pushRegistered ready: Bool) {}
}

/// A VoiceKit softphone: registers one extension over secure WebSocket and makes and takes
/// calls. Thread-safe: call it from any thread.
public final class Phone: @unchecked Sendable {
    public static let sdkVersion = "0.1.0"

    public struct Configuration {
        /// Gets a fresh sdk-token from your backend. Called on `start()`, before each expiry and
        /// after the edge refuses the credentials.
        public var tokenProvider: () async throws -> SdkToken
        /// Display name sent with outgoing calls.
        public var displayName: String?
        /// Extra User-Agent text.
        public var userAgent: String?
        /// Registration lifetime in seconds.
        public var registerExpires: Int = 300
        public var callWaiting: CallWaiting = .allow
        /// Reconnect delays grow from `reconnectMinDelay` to `reconnectMaxDelay` seconds.
        public var reconnectMinDelay: TimeInterval = 2
        public var reconnectMaxDelay: TimeInterval = 30
        /// Seconds between quality samples on a connected call; 0 turns them off.
        public var qualityInterval: TimeInterval = 5
        /// Seconds before expiry at which the token is refreshed. Default: 20% of its lifetime,
        /// at least 30 seconds.
        public var refreshBeforeExpiry: TimeInterval?
        /// Called with every SIP message sent and received, and other diagnostics.
        public var logger: ((String) -> Void)?
        public var callbackQueue: DispatchQueue = .main
        /// The VoiceKit API, where the phone registers its push token.
        public var apiURL = URL(string: "https://api.voicekit.cloud")!

        public init(tokenProvider: @escaping () async throws -> SdkToken) {
            self.tokenProvider = tokenProvider
        }
    }

    public weak var delegate: PhoneDelegate?

    private struct WeakObserver { weak var value: PhoneDelegate? }
    private let observerLock = NSLock()
    private var observers: [WeakObserver] = []

    /// More delegates besides `delegate`, held weakly (the SDK's CallKit support uses one).
    public func addObserver(_ o: PhoneDelegate) {
        observerLock.lock()
        defer { observerLock.unlock() }
        observers.removeAll { $0.value == nil || $0.value === o }
        observers.append(WeakObserver(value: o))
    }

    public func removeObserver(_ o: PhoneDelegate) {
        observerLock.lock()
        defer { observerLock.unlock() }
        observers.removeAll { $0.value == nil || $0.value === o }
    }

    /// HTTP for the push device API (tests replace it).
    var pushHTTP: PushHTTP = URLSessionPushHTTP()
    private var push: PushRegistration?
    /// What was last registered with VoiceKit: token, extension and domain.
    private var pushSent: String?
    public let configuration: Configuration

    // Everything below is confined to `queue`.
    let queue = DispatchQueue(label: "cloud.voicekit.phone")
    let media: MediaEngine
    private let makeTransport: () -> SipTransport
    private var transport: SipTransport?
    private(set) var token: SdkToken?
    private var stopped = true
    private var generation = 0
    private var connected = false
    private var registration: RegistrationState = .idle
    private var lastError: PhoneError?
    var calls: [Call] = []
    private var transactions: [String: ClientTransaction] = [:]

    // Registration.
    private let instanceId: String
    let viaHost = SipRandom.token(12) + ".invalid"
    let contactUser = SipRandom.token(8)
    private var regCallId = SipRandom.callId()
    private var regCSeq = 0
    private var regTimer: DispatchWorkItem?
    private var retryTimer: DispatchWorkItem?
    private var refreshTimer: DispatchWorkItem?
    private var reconnectAttempt = 0
    private var refreshAttempt = 0
    private var authRetried = false
    private var registeredOnce = false
    private var registerInFlight = false
    #if canImport(Network)
    private var pathMonitor: NWPathMonitor?
    private var lastPath: String?
    #endif

    private let snapshotLock = NSLock()
    private var _state = PhoneState(registration: .idle, connected: false, extension: nil, calls: [], error: nil)

    /// - Parameters:
    ///   - media: the audio engine (`WebRTCMediaEngine` in the `VoiceKit` module).
    ///   - transport: makes the SIP transport; the default is secure WebSocket.
    public init(configuration: Configuration, media: MediaEngine, transport: @escaping () -> SipTransport = { WebSocketTransport() }) {
        self.configuration = configuration
        self.media = media
        self.makeTransport = transport
        let key = "cloud.voicekit.instance-id"
        if let saved = UserDefaults.standard.string(forKey: key) {
            instanceId = saved
        } else {
            instanceId = UUID().uuidString.lowercased()
            UserDefaults.standard.set(instanceId, forKey: key)
        }
    }

    deinit {
        let transport = self.transport
        transport?.close()
    }

    // MARK: Public API

    /// The current state. Safe from any thread.
    public var state: PhoneState {
        snapshotLock.lock()
        defer { snapshotLock.unlock() }
        return _state
    }

    /// Calls not yet ended, oldest first.
    public var activeCalls: [Call] { queue.sync { calls } }

    public func call(id: String) -> Call? { queue.sync { calls.first { $0.id == id } } }

    /// Fetches a token, connects and registers. Safe to call again to reconnect at once.
    public func start() {
        queue.async { self.startLocked() }
    }

    /// Connects now unless the phone is registered or connecting: starts an idle or failed phone,
    /// and a phone waiting to reconnect after losing its connection tries at once with its backoff
    /// reset. Never tears down a working connection, so a call in progress is safe. For a call
    /// push, and for an app that wants the phone running without restarting it.
    public func reconnectNow() {
        queue.async {
            switch self.registration {
            case .idle, .failed:
                self.startLocked()
            case .reconnecting:
                guard !self.stopped, !self.connected else { return }
                self.reconnectAttempt = 0
                self.scheduleReconnect(after: 0)
            default:
                break
            }
        }
    }

    /// Ends every call, unregisters and disconnects.
    public func stop() {
        queue.async { self.stopLocked() }
    }

    /// The phone's VoIP push token, so calls can wake the app when it is closed. Sent to VoiceKit
    /// after each registration while it is new; call again when PushKit gives a new token. Your
    /// VoiceKit account needs a push key for `registration.appId`.
    public func setPushToken(_ registration: PushRegistration) {
        queue.async {
            if self.push == registration { return }
            self.push = registration
            self.pushSent = nil
            if self.registration == .registered { self.uploadPush() }
        }
    }

    /// Stop pushes to this phone (when the user signs out). Needs a valid token, so call it before `stop()`.
    public func removePushToken() {
        queue.async {
            self.push = nil
            self.pushSent = nil
            guard let t = self.token else { return }
            let url = self.configuration.apiURL.appendingPathComponent("v1/sdk/push-device")
            self.pushHTTP.send(method: "DELETE", url: url, authorization: PushBody.basic(t), body: PushBody.device(t, deviceId: self.instanceId, nil)) { [weak self] status, _ in
                self?.log("push: phone removed (\(status))")
            }
        }
    }

    private func uploadPush() {
        guard let p = push, let t = token else { return }
        let key = "\(p.token)|\(t.extension)|\(t.sipDomain)"
        if pushSent == key { return }
        pushSent = key
        let url = configuration.apiURL.appendingPathComponent("v1/sdk/push-device")
        pushHTTP.send(method: "PUT", url: url, authorization: PushBody.basic(t), body: PushBody.device(t, deviceId: instanceId, p)) { [weak self] status, data in
            guard let self else { return }
            let text = data.flatMap { String(data: $0, encoding: .utf8) } ?? ""
            let ready = status == 200 && ((try? JSONSerialization.jsonObject(with: data ?? Data())) as? [String: Any])?["push_ready"] as? Bool == true
            if status != 200 {
                self.log("push: registering the phone failed (\(status) \(text))")
                self.queue.async { if self.pushSent == key { self.pushSent = nil } }
                return
            }
            self.log(ready ? "push: phone registered" : "push: registered, but the VoiceKit account has no \(p.platform.rawValue) push key for \(p.appId): calls will not wake the app")
            self.notify { d in d.phone(self, pushRegistered: ready) }
        }
    }

    /// Calls a number, extension or SIP URI. Throws `notStarted` before the phone registered once.
    @discardableResult
    public func call(_ target: String, headers: [String: String] = [:]) throws -> Call {
        try queue.sync { try self.callLocked(target, headers: headers) }
    }

    /// Answers the newest ringing call, holding any other connected call first.
    public func answer() {
        queue.async {
            guard let ringing = self.calls.last(where: { $0.direction == .inbound && $0.status == .ringing }) else { return }
            for other in self.calls where other !== ringing && other.status == .talking { other.holdLocked(true) }
            ringing.answerLocked()
        }
    }

    // MARK: Lifecycle

    private func startLocked() {
        teardownTransport()
        clearTimers()
        stopped = false
        authRetried = false
        generation += 1
        let gen = generation
        setRegistration(.connecting)
        watchNetwork()
        fetchToken { [weak self] token in
            guard let self = self, gen == self.generation, !self.stopped else { return }
            guard let token = token else {
                self.setRegistration(.failed)
                return
            }
            self.applyToken(token)
            self.connect()
        }
    }

    private func stopLocked() {
        guard !stopped else { return }
        stopped = true
        generation += 1
        clearTimers()
        for c in calls { c.hangupLocked() }
        #if canImport(Network)
        pathMonitor?.cancel()
        pathMonitor = nil
        #endif
        transactions.removeAll()
        if connected, registeredOnce, let t = transport {
            // Best effort: unregister (answering the challenge), then close.
            t.onOpen = nil
            t.onClose = nil
            t.onMessage = { [weak self] text in self?.receive(text) }
            sendRegister(expires: 0)
            queue.asyncAfter(deadline: .now() + 2) { [weak self, weak t] in
                guard let self = self, let t = t, self.transport === t, self.stopped else { return }
                self.teardownTransport()
            }
        } else {
            teardownTransport()
        }
        connected = false
        registeredOnce = false
        setRegistration(.idle)
    }

    private func teardownTransport() {
        transport?.onOpen = nil
        transport?.onClose = nil
        transport?.onMessage = nil
        transport?.close()
        transport = nil
        connected = false
    }

    private func clearTimers() {
        for t in [regTimer, retryTimer, refreshTimer] { t?.cancel() }
        regTimer = nil
        retryTimer = nil
        refreshTimer = nil
    }

    private func connect() {
        guard let token = token, let url = URL(string: token.wsUrl) else {
            report(PhoneError(.tokenInvalid, "The softphone token has no valid ws_url."))
            setRegistration(.failed)
            return
        }
        teardownTransport()
        let t = makeTransport()
        let gen = generation
        t.onOpen = { [weak self] in
            guard let self = self, gen == self.generation, !self.stopped else { return }
            self.connected = true
            self.log("connected to \(url.absoluteString)")
            self.publish()
            if self.tokenExpiresSoon() { self.refreshToken() } else { self.register() }
        }
        t.onClose = { [weak self] error in
            guard let self = self, gen == self.generation, !self.stopped else { return }
            self.log("disconnected: \(error.map { "\($0)" } ?? "closed")")
            self.connectionLost()
        }
        t.onMessage = { [weak self] text in
            guard let self = self, gen == self.generation else { return }
            self.receive(text)
        }
        transport = t
        t.connect(url: url, queue: queue)
    }

    private func connectionLost() {
        connected = false
        registerInFlight = false
        regTimer?.cancel()
        teardownTransport()
        // Requests in flight will not get an answer on this connection.
        let pending = transactions
        transactions.removeAll()
        for (_, tx) in pending {
            tx.timer?.cancel()
            tx.handler(SipMessage.synthetic(408, "Connection Lost", for: tx.request))
        }
        if registration != .failed { setRegistration(.reconnecting) }
        scheduleReconnect()
    }

    private func scheduleReconnect(after delay: TimeInterval? = nil) {
        retryTimer?.cancel()
        reconnectAttempt += 1
        let wait = delay ?? min(configuration.reconnectMaxDelay, configuration.reconnectMinDelay * pow(2, Double(reconnectAttempt - 1)))
        let gen = generation
        let item = DispatchWorkItem { [weak self] in
            guard let self = self, gen == self.generation, !self.stopped else { return }
            if self.tokenExpiresSoon() {
                self.fetchToken { token in
                    guard gen == self.generation, !self.stopped else { return }
                    if let token = token { self.applyToken(token) }
                    if self.token != nil { self.connect() } else { self.scheduleReconnect() }
                }
            } else {
                self.connect()
            }
        }
        retryTimer = item
        queue.asyncAfter(deadline: .now() + wait, execute: item)
    }

    /// Reconnects at once when the network comes back or changes interface (Wi-Fi to cellular):
    /// the old WebSocket may hang without ever reporting an error.
    private func watchNetwork() {
        #if canImport(Network)
        guard pathMonitor == nil else { return }
        let monitor = NWPathMonitor()
        monitor.pathUpdateHandler = { [weak self] path in
            guard let self = self else { return }
            let key = path.status == .satisfied
                ? path.availableInterfaces.map { "\($0.type)" }.joined(separator: ",") : "offline"
            self.queue.async {
                defer { self.lastPath = key }
                guard let previous = self.lastPath, previous != key, !self.stopped, key != "offline" else { return }
                self.log("network changed (\(previous) -> \(key)): reconnecting")
                self.reconnectAttempt = 0
                if self.connected {
                    self.teardownTransport()
                    self.connectionLost()
                } else {
                    self.scheduleReconnect(after: 0)
                }
            }
        }
        monitor.start(queue: queue)
        pathMonitor = monitor
        #endif
    }

    // MARK: Token

    private func fetchToken(_ done: @escaping (SdkToken?) -> Void) {
        let provider = configuration.tokenProvider
        Task {
            do {
                let t = try await provider()
                self.queue.async {
                    for (field, value) in [("sip_username", t.sipUsername), ("sip_password", t.sipPassword),
                                           ("sip_domain", t.sipDomain), ("extension", t.extension), ("ws_url", t.wsUrl)]
                        where value.isEmpty {
                        self.report(PhoneError(.tokenInvalid, "The softphone token is missing \"\(field)\". Return the sdk-token response as is."))
                        done(nil)
                        return
                    }
                    self.refreshAttempt = 0
                    done(t)
                }
            } catch {
                self.queue.async {
                    self.report(PhoneError(.tokenFailed, "Could not get a softphone token from your backend. \(error.localizedDescription)"))
                    done(nil)
                }
            }
        }
    }

    private func applyToken(_ t: SdkToken) {
        token = t
        scheduleTokenRefresh(t)
        publish()
    }

    private func tokenExpiresSoon(within: TimeInterval = 30) -> Bool {
        guard let t = token else { return true }
        return t.expiresAt.timeIntervalSinceNow < within
    }

    private func scheduleTokenRefresh(_ t: SdkToken) {
        refreshTimer?.cancel()
        let lifetime = t.expiresAt.timeIntervalSinceNow
        let lead = configuration.refreshBeforeExpiry ?? max(30, lifetime * 0.2)
        let delay = max(10, lifetime - lead)
        let item = DispatchWorkItem { [weak self] in self?.refreshToken() }
        refreshTimer = item
        queue.asyncAfter(deadline: .now() + delay, execute: item)
    }

    private func refreshToken() {
        guard !stopped else { return }
        let gen = generation
        fetchToken { [weak self] token in
            guard let self = self, gen == self.generation, !self.stopped else { return }
            guard let token = token else {
                self.refreshAttempt += 1
                let wait = min(120, 5 * pow(2, Double(self.refreshAttempt - 1)))
                let item = DispatchWorkItem { [weak self] in self?.refreshToken() }
                self.refreshTimer = item
                self.queue.asyncAfter(deadline: .now() + wait, execute: item)
                return
            }
            self.applyToken(token)
            if self.connected { self.register() }
        }
    }

    // MARK: Registration

    var localUri: String { "sip:\(token?.extension ?? "")@\(token?.sipDomain ?? "")" }

    func contactHeader(ob: Bool = true) -> String {
        "<sip:\(contactUser)@\(viaHost);transport=ws\(ob ? ";ob" : "")>"
    }

    private func register() {
        guard connected, !registerInFlight else { return }
        sendRegister(expires: configuration.registerExpires)
    }

    private func sendRegister(expires: Int) {
        guard let token = token else { return }
        regCSeq += 1
        var req = SipMessage(request: "REGISTER", uri: "sip:\(token.sipDomain)")
        req.add("Via", via())
        req.add("Max-Forwards", "70")
        req.add("To", "<\(localUri)>")
        req.add("From", "<\(localUri)>;tag=\(SipRandom.tag())")
        req.add("Call-ID", regCallId)
        req.add("CSeq", "\(regCSeq) REGISTER")
        req.add("Contact", "<sip:\(contactUser)@\(viaHost);transport=ws>;+sip.ice;reg-id=1;+sip.instance=\"<urn:uuid:\(instanceId)>\";expires=\(expires)")
        req.add("Expires", "\(expires)")
        req.add("Allow", Phone.allow)
        req.add("Supported", "path,gruu,outbound")
        req.add("User-Agent", userAgent)
        registerInFlight = expires > 0
        sendRegisterRequest(req, expires: expires, authTried: false)
    }

    private func sendRegisterRequest(_ req: SipMessage, expires: Int, authTried: Bool) {
        let gen = generation
        sendRequest(req) { [weak self] res in
            guard let self = self, gen == self.generation || expires == 0 else { return }
            let code = res.statusCode
            if code < 200 { return }
            if (code == 401 || code == 407), !authTried, let authed = self.authorize(req, challenge: res, cseq: &self.regCSeq) {
                self.sendRegisterRequest(authed, expires: expires, authTried: true)
                return
            }
            if expires == 0 { return } // unregister: nothing more to do
            self.registerInFlight = false
            if (200..<300).contains(code) {
                self.registered(response: res, requested: expires)
            } else if code == 423, let min = res.header("min-expires").flatMap(Int.init) {
                self.sendRegister(expires: min)
            } else if code == 401 || code == 403 || code == 407 {
                if !self.authRetried {
                    self.authRetried = true
                    self.setRegistration(.reconnecting)
                    self.refreshToken()
                } else {
                    self.report(PhoneError(.registrationRefused, "The softphone sign-in was refused. Get a new token and connect again."))
                    self.setRegistration(.failed)
                }
            } else {
                self.log("registration failed: \(code) \(res.reason)")
                if self.registration == .registered { self.setRegistration(.reconnecting) }
                self.scheduleReRegister()
            }
        }
    }

    private func registered(response res: SipMessage, requested: Int) {
        var granted = requested
        for c in res.values("contact") where c.contains(contactUser) {
            if let e = SipMessage.param(c, "expires").flatMap(Int.init) { granted = e }
        }
        if granted == requested, let e = res.header("expires").flatMap(Int.init) { granted = e }
        let wasReconnect = registeredOnce
        registeredOnce = true
        reconnectAttempt = 0
        authRetried = false
        if lastError?.code != .microphoneDenied { lastError = nil }
        setRegistration(.registered)
        uploadPush()
        regTimer?.cancel()
        let item = DispatchWorkItem { [weak self] in self?.register() }
        regTimer = item
        queue.asyncAfter(deadline: .now() + max(10, Double(granted) * 0.9), execute: item)
        if wasReconnect {
            // New connection: tell the far end where we are now and restart ICE on live calls.
            for c in calls where c.status == .talking || c.status == .hold { c.refreshAfterReconnect() }
        }
    }

    private func scheduleReRegister() {
        regTimer?.cancel()
        reconnectAttempt += 1
        let wait = min(configuration.reconnectMaxDelay, configuration.reconnectMinDelay * pow(2, Double(reconnectAttempt - 1)))
        let item = DispatchWorkItem { [weak self] in
            guard let self = self, !self.stopped else { return }
            if self.tokenExpiresSoon() { self.refreshToken() } else { self.register() }
        }
        regTimer = item
        queue.asyncAfter(deadline: .now() + wait, execute: item)
    }

    // MARK: Calls

    func callLocked(_ target: String, headers: [String: String]) throws -> Call {
        guard !stopped, token != nil, connected else {
            let err = PhoneError(.notStarted, "The phone is not connected: call start() and wait for it to register.")
            report(err)
            throw err
        }
        let uri = try targetUri(target)
        let call = Call(phone: self, outbound: uri, headers: headers)
        calls.append(call)
        call.startOutbound()
        publish()
        return call
    }

    func targetUri(_ target: String) throws -> String {
        let t = target.trimmingCharacters(in: .whitespaces)
        if t.contains("@") { return t.hasPrefix("sip:") || t.hasPrefix("sips:") ? t : "sip:\(t)" }
        let allowed = Set("0123456789+*#abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ.")
        let clean = String(t.filter { allowed.contains($0) })
        guard !clean.isEmpty else { throw PhoneError(.invalidTarget, "Enter a number or extension to call.") }
        return "sip:\(clean)@\(token?.sipDomain ?? "")"
    }

    func callEnded(_ call: Call) {
        calls.removeAll { $0 === call }
        publish()
    }

    // MARK: Transactions

    static let allow = "INVITE,ACK,CANCEL,BYE,UPDATE,MESSAGE,OPTIONS,REFER,INFO,NOTIFY"
    var userAgent: String { "VoiceKit-iOS/\(Phone.sdkVersion)" + (configuration.userAgent.map { " \($0)" } ?? "") }

    func via(branch: String = SipRandom.branch()) -> String { "SIP/2.0/WSS \(viaHost);branch=\(branch)" }

    final class ClientTransaction {
        let request: SipMessage
        let handler: (SipMessage) -> Void
        var timer: DispatchWorkItem?
        init(request: SipMessage, handler: @escaping (SipMessage) -> Void) {
            self.request = request
            self.handler = handler
        }
    }

    /// Sends a request and calls `handler` with every response (provisional ones too) until the
    /// final one. A request without a final answer in 32 seconds gets a synthetic 408.
    func sendRequest(_ req: SipMessage, handler: @escaping (SipMessage) -> Void) {
        guard let branch = req.topBranch else { return }
        let key = branch + "|" + req.method
        let tx = ClientTransaction(request: req, handler: handler)
        transactions[key] = tx
        armTimeout(tx, key: key, seconds: 32)
        send(req)
        if transport == nil {
            transactions[key] = nil
            tx.timer?.cancel()
            queue.async { handler(SipMessage.synthetic(408, "Connection Lost", for: req)) }
        }
    }

    private func armTimeout(_ tx: ClientTransaction, key: String, seconds: TimeInterval) {
        tx.timer?.cancel()
        let item = DispatchWorkItem { [weak self] in
            guard let self = self, self.transactions[key] === tx else { return }
            self.transactions[key] = nil
            tx.handler(SipMessage.synthetic(408, "Request Timeout", for: tx.request))
        }
        tx.timer = item
        queue.asyncAfter(deadline: .now() + seconds, execute: item)
    }

    /// Stops the 32-second timer of an INVITE once it got a provisional answer (the far end
    /// may ring for minutes).
    func disarmTimeout(branch: String, method: String) {
        transactions[branch + "|" + method]?.timer?.cancel()
    }

    func send(_ msg: SipMessage) {
        let text = msg.serialized()
        log("send >>>\n\(text)")
        transport?.send(text)
    }

    /// A copy of `req` answering a 401/407 challenge, with a new branch and the next CSeq.
    func authorize(_ req: SipMessage, challenge res: SipMessage, cseq: inout Int) -> SipMessage? {
        guard let token = token else { return nil }
        let proxy = res.statusCode == 407
        guard let raw = res.header(proxy ? "proxy-authenticate" : "www-authenticate"),
              let ch = DigestChallenge.parse(raw) else { return nil }
        var r = req
        r.remove("authorization")
        r.remove("proxy-authorization")
        r.set("Via", via())
        cseq += 1
        r.set("CSeq", "\(cseq) \(req.method)")
        // Keep CSeq right after Call-ID for readability: not required, headers are unordered.
        r.add(proxy ? "Proxy-Authorization" : "Authorization",
              Digest.authorization(challenge: ch, method: req.method, uri: req.requestUri,
                                   username: token.sipUsername, password: token.sipPassword))
        return r
    }

    /// ACK for a non-2xx final answer to an INVITE (part of the INVITE transaction).
    private func ackNon2xx(_ invite: SipMessage, _ res: SipMessage) {
        var ack = SipMessage(request: "ACK", uri: invite.requestUri)
        ack.add("Via", invite.values("via").first ?? via())
        ack.add("Max-Forwards", "70")
        for r in invite.values("route") { ack.add("Route", r) }
        ack.add("To", res.header("to") ?? invite.header("to") ?? "")
        ack.add("From", invite.header("from") ?? "")
        ack.add("Call-ID", invite.callId)
        ack.add("CSeq", "\(invite.cseq?.number ?? 1) ACK")
        ack.add("User-Agent", userAgent)
        send(ack)
    }

    // MARK: Receive

    private func receive(_ text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return } // keep-alive
        guard let msg = SipMessage.parse(text) else {
            log("unparsable message dropped:\n\(text)")
            return
        }
        log("recv <<<\n\(text)")
        if msg.isRequest { receiveRequest(msg) } else { receiveResponse(msg) }
    }

    private func receiveResponse(_ res: SipMessage) {
        guard let branch = res.topBranch, let cseq = res.cseq else { return }
        let key = branch + "|" + cseq.method
        if let tx = transactions[key] {
            if res.statusCode >= 200 {
                transactions[key] = nil
                tx.timer?.cancel()
                if cseq.method == "INVITE" && res.statusCode >= 300 { ackNon2xx(tx.request, res) }
            } else if cseq.method == "INVITE" {
                tx.timer?.cancel()
            }
            tx.handler(res)
            return
        }
        // A retransmitted 2xx to an INVITE: the ACK was lost on the way.
        if cseq.method == "INVITE", (200..<300).contains(res.statusCode),
           let call = calls.first(where: { $0.dialog?.callId == res.callId }) {
            call.resendAck(for: res)
        }
    }

    private func receiveRequest(_ req: SipMessage) {
        let method = req.method
        let toTag = req.to?.tag
        if method == "ACK" {
            calls.first { $0.matches(req) }?.receiveAck(req)
            return
        }
        if method == "CANCEL" {
            if let call = calls.first(where: { $0.matchesCancel(req) }) {
                send(response(to: req, 200, "OK"))
                call.remoteCancel()
            } else {
                send(response(to: req, 481, "Call/Transaction Does Not Exist"))
            }
            return
        }
        if let tag = toTag, !tag.isEmpty {
            if let call = calls.first(where: { $0.matches(req) }) {
                call.receiveInDialog(req)
            } else if method == "NOTIFY" || method == "OPTIONS" {
                send(response(to: req, 200, "OK"))
            } else {
                send(response(to: req, 481, "Call/Transaction Does Not Exist"))
            }
            return
        }
        switch method {
        case "INVITE":
            if calls.contains(where: { $0.matchesRetransmittedInvite(req) }) { return }
            receiveInvite(req)
        case "OPTIONS", "NOTIFY", "MESSAGE":
            send(response(to: req, 200, "OK"))
        default:
            var res = response(to: req, 405, "Method Not Allowed")
            res.add("Allow", Phone.allow)
            send(res)
        }
    }

    private func receiveInvite(_ req: SipMessage) {
        guard !stopped, registration == .registered || connected else {
            send(response(to: req, 480, "Temporarily Unavailable"))
            return
        }
        if configuration.callWaiting == .reject, calls.contains(where: { $0.status != .ended }) {
            send(response(to: req, 486, "Busy Here"))
            return
        }
        guard req.from?.tag != nil, req.header("contact") != nil else {
            send(response(to: req, 400, "Bad Request"))
            return
        }
        let call = Call(phone: self, incoming: req)
        calls.append(call)
        call.startInbound()
        publish()
        notify { d in d.phone(self, incomingCall: call) }
    }

    /// A response to `req` with Via, From, To (plus `toTag`), Call-ID and CSeq copied.
    func response(to req: SipMessage, _ code: Int, _ reason: String, toTag: String? = nil, recordRoute: Bool = false) -> SipMessage {
        var res = SipMessage(response: code, reason: reason)
        for v in req.headers where SipMessage.canonical(v.name) == "via" { res.add("Via", v.value) }
        if recordRoute {
            for v in req.headers where SipMessage.canonical(v.name) == "record-route" { res.add("Record-Route", v.value) }
        }
        res.add("From", req.header("from") ?? "")
        var to = req.header("to") ?? ""
        if let tag = toTag, let parsed = NameAddr.parse(to), parsed.tag == nil { to = parsed.with(tag: tag).serialized() }
        res.add("To", to)
        res.add("Call-ID", req.callId)
        res.add("CSeq", req.header("cseq") ?? "")
        res.add("User-Agent", userAgent)
        return res
    }

    // MARK: State and events

    private func setRegistration(_ next: RegistrationState) {
        guard next != registration else { return }
        registration = next
        publish()
        notify { d in d.phone(self, registrationChanged: next) }
    }

    func report(_ error: PhoneError) {
        lastError = error
        log("error: \(error)")
        publish()
        notify { d in d.phone(self, error: error) }
    }

    /// Rebuilds the snapshot and tells the delegate.
    func publish() {
        let next = PhoneState(registration: registration, connected: connected, extension: token?.extension,
                              calls: calls.map { $0.info }, error: lastError)
        snapshotLock.lock()
        let changed = next != _state
        _state = next
        snapshotLock.unlock()
        if changed { notify { d in d.phone(self, stateChanged: next) } }
    }

    func notify(_ body: @escaping (PhoneDelegate) -> Void) {
        configuration.callbackQueue.async { [weak self] in
            guard let self else { return }
            if let d = self.delegate { body(d) }
            self.observerLock.lock()
            let extra = self.observers.compactMap(\.value)
            self.observerLock.unlock()
            for o in extra where o !== self.delegate { body(o) }
        }
    }

    func log(_ text: String) {
        configuration.logger?(text)
    }
}

extension SipMessage {
    /// A made-up final response, for timeouts and lost connections.
    static func synthetic(_ code: Int, _ reason: String, for req: SipMessage) -> SipMessage {
        var res = SipMessage(response: code, reason: reason)
        if let v = req.values("via").first { res.add("Via", v) }
        res.add("From", req.header("from") ?? "")
        res.add("To", req.header("to") ?? "")
        res.add("Call-ID", req.callId)
        res.add("CSeq", req.header("cseq") ?? "")
        return res
    }
}
