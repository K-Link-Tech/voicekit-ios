import Foundation

/// One call. Thread-safe: read its properties and call its methods from any thread.
public final class Call: @unchecked Sendable {
    /// SDK call id.
    public let id = UUID().uuidString.lowercased()
    public let direction: CallDirection

    weak var phone: Phone?
    let media: MediaSession

    private let lock = NSLock()
    private var _info: CallInfo

    // Confined to phone.queue.
    private(set) var status: CallStatus
    private var muted = false
    private var held = false
    private var answeredAt: Date?
    private var vkCallId: String?
    private var quality: CallQuality?
    private var endInfo: CallEndInfo?

    struct Dialog {
        var callId: String
        var localTag: String
        var remoteTag: String
        var localAddr: NameAddr
        var remoteAddr: NameAddr
        var localCSeq: Int
        var remoteCSeq: Int
        var remoteTarget: String
        var routeSet: [String]
    }

    private(set) var dialog: Dialog?

    // Outbound INVITE.
    private let targetUri: String
    private let extraHeaders: [String: String]
    private var invite: SipMessage?
    private var callIdValue = SipRandom.callId()
    private var localTag = SipRandom.tag()
    private var inviteCSeq = 1
    private var gotProvisional = false
    private var cancelRequested = false
    private var earlySdp: String?
    private var lastAck: SipMessage?

    // Inbound INVITE and pending 2xx answers waiting for their ACK.
    private var pending2xx: SipMessage?
    private var retransmit: DispatchWorkItem?
    private var awaitingAckAnswer = false
    private var reinviteOut = false
    private var reinviteIn = false
    private var transferPending = false
    private var qualityTimer: DispatchSourceTimer?

    /// Who is calling (inbound) or the number called (outbound).
    public var number: String { info.number }
    public var name: String { info.name }

    // MARK: Init

    init(phone: Phone, outbound target: String, headers: [String: String]) {
        self.phone = phone
        direction = .outbound
        media = phone.media.makeSession()
        targetUri = target
        extraHeaders = headers
        status = .calling
        _info = CallInfo(id: "", callId: nil, direction: .outbound, status: .calling, number: SipUri.user(of: target),
                         name: "", queue: nil, headers: [:], muted: false, held: false, answeredAt: nil, quality: nil, end: nil)
        _info.id = id
    }

    init(phone: Phone, incoming req: SipMessage) {
        self.phone = phone
        direction = .inbound
        media = phone.media.makeSession()
        targetUri = req.requestUri
        extraHeaders = [:]
        status = .ringing
        invite = req
        let from = req.from ?? NameAddr(displayName: "", uri: "", params: [])
        var to = req.to ?? NameAddr(displayName: "", uri: req.requestUri, params: [])
        to.params.removeAll { $0.0 == "tag" }
        var remote = from
        remote.params.removeAll { $0.0 == "tag" }
        let contact = req.values("contact").first.flatMap(NameAddr.parse)?.uri ?? from.uri
        dialog = Dialog(callId: req.callId, localTag: localTag, remoteTag: from.tag ?? "", localAddr: to, remoteAddr: remote,
                        localCSeq: 0, remoteCSeq: req.cseq?.number ?? 0, remoteTarget: contact,
                        routeSet: req.values("record-route"))
        let caller = Call.parseCaller(req)
        vkCallId = caller.headers["x-vk-call-id"]
        _info = CallInfo(id: "", callId: vkCallId, direction: .inbound, status: .ringing, number: caller.number,
                         name: caller.name, queue: caller.queue, headers: caller.headers, muted: false, held: false,
                         answeredAt: nil, quality: nil, end: nil)
        _info.id = id
    }

    /// Caller number, display name, queue and `X-*` headers of an incoming INVITE.
    static func parseCaller(_ req: SipMessage) -> (number: String, name: String, queue: String?, headers: [String: String]) {
        let from = req.from
        let number = from.map { SipUri.user(of: $0.uri) } ?? ""
        var name = from?.displayName ?? ""
        var headers: [String: String] = [:]
        for h in req.headers where h.name.lowercased().hasPrefix("x-") {
            let key = h.name.lowercased()
            if headers[key] == nil { headers[key] = h.value }
        }
        var queue: String?
        let colon = name.firstIndex(of: ":")
        if let q = headers["x-vk-queue"] {
            queue = q
            if let i = colon, name[..<i].trimmingCharacters(in: .whitespaces) == q {
                name = name[name.index(after: i)...].trimmingCharacters(in: .whitespaces)
            }
        } else if let i = colon, i > name.startIndex {
            let head = String(name[..<i])
            let numeric = head.range(of: "^\\+?\\d+$", options: .regularExpression) != nil
            if !numeric {
                queue = head.trimmingCharacters(in: .whitespaces)
                name = name[name.index(after: i)...].trimmingCharacters(in: .whitespaces)
            }
        }
        return (number, name, queue, headers)
    }

    // MARK: Public API

    /// The call as plain data. Safe from any thread.
    public var info: CallInfo {
        lock.lock()
        defer { lock.unlock() }
        return _info
    }

    public var callId: String? { info.callId }
    public var currentStatus: CallStatus { info.status }
    public var isMuted: Bool { info.muted }
    public var isOnHold: Bool { info.held }

    /// Answers an incoming call.
    public func answer() { onQueue { $0.answerLocked() } }

    /// Refuses an incoming call with 486 Busy Here.
    public func reject() { onQueue { $0.rejectLocked() } }

    /// Ends the call in any state: cancels, refuses or hangs up as fits.
    public func hangup() { onQueue { $0.hangupLocked() } }

    public func setMuted(_ on: Bool) { onQueue { $0.muteLocked(on) } }
    public func mute() { setMuted(true) }
    public func unmute() { setMuted(false) }

    public func setOnHold(_ on: Bool) { onQueue { $0.holdLocked(on) } }
    public func hold() { setOnHold(true) }
    public func unhold() { setOnHold(false) }

    /// Sends DTMF tones (0-9, *, #, A-D) in the audio (RFC 4733), or by SIP INFO as a fallback.
    public func sendDTMF(_ digits: String) { onQueue { $0.dtmfLocked(digits) } }

    /// Hands the call to another number or extension and hangs up once it is accepted.
    public func blindTransfer(to target: String) { onQueue { $0.blindTransferLocked(target) } }

    /// Holds this call and calls `target`. `complete()` joins the two and leaves; `cancel()`
    /// ends the consultation and takes this call off hold.
    public func attendedTransfer(to target: String) throws -> AttendedTransfer {
        guard let phone = phone else { throw PhoneError(.notStarted, "The phone is gone.") }
        return try phone.queue.sync {
            self.holdLocked(true)
            let consult = try phone.callLocked(target, headers: [:])
            return AttendedTransfer(original: self, consult: consult)
        }
    }

    private func onQueue(_ body: @escaping (Call) -> Void) {
        guard let phone = phone else { return }
        phone.queue.async { body(self) }
    }

    // MARK: Outbound

    func startOutbound() {
        media.createOffer(iceRestart: false) { [weak self] result in
            guard let self = self else { return }
            self.phone?.queue.async {
                guard self.status != .ended else { return }
                switch result {
                case let .success(sdp): self.sendInvite(sdp: sdp)
                case let .failure(error):
                    self.phone?.log("offer failed: \(error)")
                    self.finish(.system, "Media Error", nil)
                }
            }
        }
    }

    private func sendInvite(sdp: String) {
        guard let phone = phone else { return }
        if cancelRequested {
            finish(.local, "Canceled", nil)
            return
        }
        var req = SipMessage(request: "INVITE", uri: targetUri)
        req.add("Via", phone.via())
        req.add("Max-Forwards", "70")
        req.add("To", "<\(targetUri)>")
        let from = NameAddr(displayName: phone.configuration.displayName ?? "", uri: phone.localUri, params: [])
        req.add("From", from.with(tag: localTag).serialized())
        req.add("Call-ID", callIdValue)
        req.add("CSeq", "\(inviteCSeq) INVITE")
        req.add("Contact", phone.contactHeader())
        req.add("Allow", Phone.allow)
        req.add("Supported", "ice,replaces,outbound")
        req.add("User-Agent", phone.userAgent)
        for (k, v) in extraHeaders.sorted(by: { $0.key < $1.key }) { req.add(k, v) }
        req.add("Content-Type", "application/sdp")
        req.body = sdp
        sendInviteRequest(req, authTried: false)
    }

    private func sendInviteRequest(_ req: SipMessage, authTried: Bool) {
        invite = req
        phone?.sendRequest(req) { [weak self] res in self?.inviteResponse(res, req: req, authTried: authTried) }
    }

    private func inviteResponse(_ res: SipMessage, req: SipMessage, authTried: Bool) {
        guard let phone = phone else { return }
        let code = res.statusCode
        if code < 200 {
            guard code > 100 else { return }
            gotProvisional = true
            if cancelRequested {
                sendCancel()
                return
            }
            if let id = res.header("x-vk-call-id"), vkCallId == nil { vkCallId = id }
            if status == .calling { setStatus(.connecting) }
            if res.hasSdp, earlySdp == nil, res.to?.tag != nil {
                earlySdp = res.body
                media.setAnswer(res.body) { [weak self] error in
                    if let error = error { self?.phone?.log("early media answer failed: \(error)") }
                }
            }
            publishInfo()
            return
        }
        if (200..<300).contains(code) {
            makeUacDialog(res, req: req)
            sendAck(cseq: res.cseq?.number ?? inviteCSeq)
            if cancelRequested || status == .ended {
                // Answered while we were cancelling: hang up at once.
                sendBye()
                finish(.local, "Canceled", nil)
                return
            }
            if let id = res.header("x-vk-call-id") { vkCallId = id }
            let body = res.body
            if res.hasSdp && body != earlySdp {
                media.setAnswer(body) { [weak self] error in
                    guard let error = error, let self = self else { return }
                    self.phone?.queue.async {
                        self.phone?.log("answer SDP refused: \(error)")
                        self.sendBye()
                        self.finish(.system, "Bad Media Description", nil)
                    }
                }
            }
            connected()
            return
        }
        if (code == 401 || code == 407), !authTried, !cancelRequested,
           let authed = phone.authorize(req, challenge: res, cseq: &inviteCSeq) {
            sendInviteRequest(authed, authTried: true)
            return
        }
        let originator: EndOriginator = cancelRequested ? .local : (res.reason == "Connection Lost" ? .system : .remote)
        finish(originator, Call.cause(code: code, reason: res.reason), code)
    }

    private func makeUacDialog(_ res: SipMessage, req: SipMessage) {
        guard dialog == nil else { return }
        let from = req.from ?? NameAddr(displayName: "", uri: phone?.localUri ?? "", params: [])
        var local = from
        local.params.removeAll { $0.0 == "tag" }
        let remote = NameAddr(displayName: "", uri: targetUri, params: [])
        let contact = res.values("contact").first.flatMap(NameAddr.parse)?.uri ?? targetUri
        dialog = Dialog(callId: callIdValue, localTag: localTag, remoteTag: res.to?.tag ?? "", localAddr: local,
                        remoteAddr: remote, localCSeq: inviteCSeq, remoteCSeq: 0, remoteTarget: contact,
                        routeSet: res.values("record-route").reversed())
    }

    private func sendCancel() {
        guard let phone = phone, let invite = invite else { return }
        var c = SipMessage(request: "CANCEL", uri: invite.requestUri)
        c.add("Via", invite.values("via").first ?? phone.via())
        c.add("Max-Forwards", "70")
        for r in invite.values("route") { c.add("Route", r) }
        c.add("To", invite.header("to") ?? "")
        c.add("From", invite.header("from") ?? "")
        c.add("Call-ID", invite.callId)
        c.add("CSeq", "\(invite.cseq?.number ?? inviteCSeq) CANCEL")
        c.add("User-Agent", phone.userAgent)
        phone.sendRequest(c) { _ in }
    }

    private func sendAck(cseq: Int, body: String? = nil) {
        guard let phone = phone, let d = dialog else { return }
        var ack = SipMessage(request: "ACK", uri: d.remoteTarget)
        ack.add("Via", phone.via())
        ack.add("Max-Forwards", "70")
        for r in d.routeSet { ack.add("Route", r) }
        ack.add("To", d.remoteAddr.with(tag: d.remoteTag).serialized())
        ack.add("From", d.localAddr.with(tag: d.localTag).serialized())
        ack.add("Call-ID", d.callId)
        ack.add("CSeq", "\(cseq) ACK")
        ack.add("User-Agent", phone.userAgent)
        if let body = body {
            ack.add("Content-Type", "application/sdp")
            ack.body = body
        }
        lastAck = ack
        phone.send(ack)
    }

    func resendAck(for res: SipMessage) {
        guard let ack = lastAck, ack.cseq?.number == res.cseq?.number else { return }
        phone?.send(ack)
    }

    // MARK: Inbound

    func startInbound() {
        guard let phone = phone, let invite = invite else { return }
        var ringing = phone.response(to: invite, 180, "Ringing", toTag: localTag, recordRoute: true)
        ringing.add("Contact", phone.contactHeader(ob: false))
        phone.send(ringing)
    }

    func answerLocked() {
        guard direction == .inbound, status == .ringing, let invite = invite else { return }
        setStatus(.connecting)
        let reply: (Result<String, Error>) -> Void = { [weak self] result in
            guard let self = self else { return }
            self.phone?.queue.async {
                guard self.status == .connecting else { return }
                switch result {
                case let .success(sdp):
                    self.sendFinal2xx(to: invite, sdp: sdp)
                    self.connected()
                case let .failure(error):
                    self.phone?.log("answer failed: \(error)")
                    if let phone = self.phone { phone.send(phone.response(to: invite, 488, "Not Acceptable Here", toTag: self.localTag)) }
                    self.finish(.system, "Media Error", nil)
                }
            }
        }
        if invite.hasSdp {
            media.createAnswer(offer: invite.body, reply)
        } else {
            awaitingAckAnswer = true
            media.createOffer(iceRestart: false, reply)
        }
    }

    func rejectLocked(code: Int = 486, reason: String = "Busy Here") {
        guard direction == .inbound, status == .ringing, let phone = phone, let invite = invite else { return }
        phone.send(phone.response(to: invite, code, reason, toTag: localTag))
        finish(.local, "Rejected", nil)
    }

    /// A 2xx to an INVITE (first or re-INVITE), sent again until its ACK arrives.
    private func sendFinal2xx(to req: SipMessage, sdp: String) {
        guard let phone = phone else { return }
        var res = phone.response(to: req, 200, "OK", toTag: localTag, recordRoute: true)
        res.add("Contact", phone.contactHeader(ob: false))
        res.add("Allow", Phone.allow)
        res.add("Supported", "ice,replaces,outbound")
        res.add("Content-Type", "application/sdp")
        res.body = sdp
        pending2xx = res
        phone.send(res)
        scheduleRetransmit(interval: 0.5, elapsed: 0)
    }

    private func scheduleRetransmit(interval: TimeInterval, elapsed: TimeInterval) {
        retransmit?.cancel()
        let item = DispatchWorkItem { [weak self] in
            guard let self = self, let res = self.pending2xx, self.status != .ended else { return }
            if elapsed + interval >= 32 {
                self.pending2xx = nil
                self.phone?.log("no ACK for our 200 OK: ending the call")
                self.sendBye()
                self.finish(.system, "No ACK", nil)
                return
            }
            self.phone?.send(res)
            self.scheduleRetransmit(interval: min(4, interval * 2), elapsed: elapsed + interval)
        }
        retransmit = item
        phone?.queue.asyncAfter(deadline: .now() + interval, execute: item)
    }

    func receiveAck(_ req: SipMessage) {
        guard let pending = pending2xx, pending.cseq?.number == req.cseq?.number else { return }
        pending2xx = nil
        retransmit?.cancel()
        retransmit = nil
        reinviteIn = false
        if awaitingAckAnswer {
            awaitingAckAnswer = false
            if req.hasSdp {
                media.setAnswer(req.body) { [weak self] error in
                    if let error = error { self?.phone?.log("ACK answer refused: \(error)") }
                }
            }
        }
    }

    func remoteCancel() {
        guard direction == .inbound, status == .ringing || status == .connecting, pending2xx == nil,
              let phone = phone, let invite = invite else { return }
        phone.send(phone.response(to: invite, 487, "Request Terminated", toTag: localTag))
        finish(.remote, "Canceled", nil)
    }

    // MARK: Matching

    func matches(_ req: SipMessage) -> Bool {
        guard let d = dialog, req.callId == d.callId else { return false }
        return req.to?.tag == d.localTag && (req.from?.tag ?? "") == d.remoteTag
    }

    func matchesCancel(_ req: SipMessage) -> Bool {
        direction == .inbound && invite?.callId == req.callId && invite?.topBranch == req.topBranch
    }

    func matchesRetransmittedInvite(_ req: SipMessage) -> Bool {
        direction == .inbound && invite?.callId == req.callId && invite?.topBranch == req.topBranch
    }

    // MARK: In-dialog requests from the far end

    func receiveInDialog(_ req: SipMessage) {
        guard let phone = phone, var d = dialog else { return }
        if let n = req.cseq?.number { d.remoteCSeq = max(d.remoteCSeq, n) }
        dialog = d
        switch req.method {
        case "BYE":
            phone.send(phone.response(to: req, 200, "OK"))
            finish(.remote, transferPending ? "Transferred" : "Terminated", nil)
        case "INVITE":
            receiveReinvite(req)
        case "UPDATE":
            if req.hasSdp {
                media.createAnswer(offer: req.body) { [weak self] result in
                    guard let self = self else { return }
                    self.phone?.queue.async {
                        guard let phone = self.phone else { return }
                        switch result {
                        case let .success(sdp):
                            var res = phone.response(to: req, 200, "OK")
                            res.add("Contact", phone.contactHeader(ob: false))
                            res.add("Content-Type", "application/sdp")
                            res.body = sdp
                            phone.send(res)
                        case .failure:
                            phone.send(phone.response(to: req, 488, "Not Acceptable Here"))
                        }
                    }
                }
            } else {
                var res = phone.response(to: req, 200, "OK")
                res.add("Contact", phone.contactHeader(ob: false))
                phone.send(res)
            }
        case "NOTIFY":
            phone.send(phone.response(to: req, 200, "OK"))
            if (req.header("event") ?? "").lowercased().hasPrefix("refer") { referProgress(req) }
        case "OPTIONS":
            var res = phone.response(to: req, 200, "OK")
            res.add("Allow", Phone.allow)
            phone.send(res)
        case "INFO", "MESSAGE":
            phone.send(phone.response(to: req, 200, "OK"))
        case "REFER":
            phone.send(phone.response(to: req, 603, "Decline"))
        default:
            var res = phone.response(to: req, 405, "Method Not Allowed")
            res.add("Allow", Phone.allow)
            phone.send(res)
        }
    }

    private func receiveReinvite(_ req: SipMessage) {
        guard let phone = phone else { return }
        if reinviteOut || reinviteIn || pending2xx != nil {
            var res = phone.response(to: req, 491, "Request Pending")
            res.add("Retry-After", "\(Int.random(in: 1...3))")
            phone.send(res)
            return
        }
        reinviteIn = true
        if let contact = req.values("contact").first.flatMap(NameAddr.parse)?.uri { dialog?.remoteTarget = contact }
        let reply: (Result<String, Error>) -> Void = { [weak self] result in
            guard let self = self else { return }
            self.phone?.queue.async {
                guard let phone = self.phone, self.status != .ended else { return }
                switch result {
                case let .success(sdp):
                    self.sendFinal2xx(to: req, sdp: sdp)
                case .failure:
                    self.reinviteIn = false
                    self.awaitingAckAnswer = false
                    phone.send(phone.response(to: req, 488, "Not Acceptable Here"))
                }
            }
        }
        if req.hasSdp {
            media.createAnswer(offer: req.body, reply)
        } else {
            awaitingAckAnswer = true
            media.createOffer(iceRestart: false, reply)
        }
    }

    private func referProgress(_ req: SipMessage) {
        // Body: "SIP/2.0 200 OK"
        let line = req.body.split(whereSeparator: { $0 == "\r" || $0 == "\n" }).first.map(String.init) ?? ""
        let parts = line.split(separator: " ")
        guard parts.count >= 2, let code = Int(parts[1]), code >= 200, transferPending else { return }
        transferPending = false
        let ok = code < 300
        if let phone = phone { phone.notify { d in d.phone(phone, call: self, transferSucceeded: ok, statusCode: code) } }
        if ok {
            sendBye()
            finish(.local, "Transferred", nil)
        }
    }

    // MARK: In-dialog requests from us

    private func makeRequest(_ method: String) -> SipMessage? {
        guard let phone = phone, var d = dialog else { return nil }
        d.localCSeq += 1
        dialog = d
        var req = SipMessage(request: method, uri: d.remoteTarget)
        req.add("Via", phone.via())
        req.add("Max-Forwards", "70")
        for r in d.routeSet { req.add("Route", r) }
        req.add("To", d.remoteAddr.with(tag: d.remoteTag).serialized())
        req.add("From", d.localAddr.with(tag: d.localTag).serialized())
        req.add("Call-ID", d.callId)
        req.add("CSeq", "\(d.localCSeq) \(method)")
        req.add("User-Agent", phone.userAgent)
        return req
    }

    private func sendInDialog(_ req: SipMessage, authTried: Bool = false, _ handler: @escaping (SipMessage) -> Void) {
        guard let phone = phone else { return }
        phone.sendRequest(req) { [weak self] res in
            guard let self = self, let phone = self.phone else { return }
            if (res.statusCode == 401 || res.statusCode == 407), !authTried, var d = self.dialog {
                var cseq = d.localCSeq
                if let authed = phone.authorize(req, challenge: res, cseq: &cseq) {
                    d.localCSeq = cseq
                    self.dialog = d
                    self.sendInDialog(authed, authTried: true, handler)
                    return
                }
            }
            handler(res)
        }
    }

    private func sendBye() {
        guard let req = makeRequest("BYE") else { return }
        sendInDialog(req) { _ in }
    }

    /// Sends a re-INVITE with a new offer (hold, unhold, ICE restart).
    private func sendReinvite(iceRestart: Bool, done: @escaping (Bool) -> Void) {
        guard !reinviteOut, !reinviteIn, pending2xx == nil else {
            phone?.queue.asyncAfter(deadline: .now() + 0.5) { [weak self] in
                guard let self = self, self.status == .talking || self.status == .hold else { return done(false) }
                self.sendReinvite(iceRestart: iceRestart, done: done)
            }
            return
        }
        reinviteOut = true
        media.setHold(held)
        media.createOffer(iceRestart: iceRestart) { [weak self] result in
            guard let self = self else { return }
            self.phone?.queue.async {
                guard self.status != .ended else { return }
                guard case let .success(sdp) = result, var req = self.makeRequest("INVITE"), let phone = self.phone else {
                    self.reinviteOut = false
                    done(false)
                    return
                }
                req.add("Contact", phone.contactHeader())
                req.add("Allow", Phone.allow)
                req.add("Supported", "ice,replaces,outbound")
                req.add("Content-Type", "application/sdp")
                req.body = sdp
                self.sendInDialog(req) { res in
                    guard res.statusCode >= 200 else { return }
                    self.reinviteOut = false
                    let code = res.statusCode
                    if (200..<300).contains(code) {
                        if let contact = res.values("contact").first.flatMap(NameAddr.parse)?.uri { self.dialog?.remoteTarget = contact }
                        self.sendAck(cseq: res.cseq?.number ?? 0)
                        if res.hasSdp { self.media.setAnswer(res.body) { _ in } }
                        done(true)
                        return
                    }
                    self.media.rollback()
                    if code == 491 {
                        self.phone?.queue.asyncAfter(deadline: .now() + Double.random(in: 2.1...4)) {
                            guard self.status == .talking || self.status == .hold else { return done(false) }
                            self.sendReinvite(iceRestart: iceRestart, done: done)
                        }
                    } else if code == 481 || code == 408 {
                        if res.reason != "Connection Lost" {
                            self.sendBye()
                            self.finish(.system, "Dialog Error", code)
                        }
                        done(false)
                    } else {
                        done(false)
                    }
                }
            }
        }
    }

    /// After a reconnect: a re-INVITE from the new connection updates the far end's route to
    /// us, and an ICE restart moves the audio to the new network.
    func refreshAfterReconnect() {
        guard dialog != nil else { return }
        sendReinvite(iceRestart: true) { [weak self] ok in
            self?.phone?.log(ok ? "call moved to the new connection" : "could not move the call to the new connection")
        }
    }

    // MARK: Actions

    func hangupLocked() {
        switch status {
        case .ended:
            return
        case .ringing:
            rejectLocked(code: 480, reason: "Temporarily Unavailable")
        case .calling where direction == .outbound, .connecting where direction == .outbound && dialog == nil:
            cancelRequested = true
            if gotProvisional { sendCancel() }
            finish(.local, "Canceled", nil)
        default:
            if direction == .inbound, status == .connecting, pending2xx == nil, let phone = phone, let invite = invite {
                // Answer still being prepared.
                phone.send(phone.response(to: invite, 480, "Temporarily Unavailable", toTag: localTag))
                finish(.local, "Rejected", nil)
                return
            }
            sendBye()
            finish(.local, "Terminated", nil)
        }
    }

    func muteLocked(_ on: Bool) {
        guard status != .ended, muted != on else { return }
        muted = on
        media.setMuted(on || held)
        publishInfo()
    }

    func holdLocked(_ on: Bool) {
        guard status == .talking || status == .hold, held != on else { return }
        held = on
        media.setMuted(muted || on)
        setStatus(on ? .hold : .talking)
        sendReinvite(iceRestart: false) { [weak self] ok in
            guard let self = self, !ok, self.held == on, self.status != .ended else { return }
            self.held = !on
            self.media.setHold(!on)
            self.media.setMuted(self.muted || !on)
            self.setStatus(!on ? .hold : .talking)
        }
    }

    func dtmfLocked(_ digits: String) {
        let allowed = Set("0123456789*#ABCDabcd")
        let clean = String(digits.filter { allowed.contains($0) }).uppercased()
        guard !clean.isEmpty, status == .talking || status == .hold else { return }
        if media.sendDtmf(clean) { return }
        for ch in clean {
            guard var req = makeRequest("INFO") else { return }
            req.add("Content-Type", "application/dtmf-relay")
            req.body = "Signal=\(ch)\r\nDuration=160\r\n"
            sendInDialog(req) { _ in }
        }
    }

    func blindTransferLocked(_ target: String) {
        guard status == .talking || status == .hold, let phone = phone,
              let uri = try? phone.targetUri(target), var req = makeRequest("REFER") else { return }
        req.add("Refer-To", "<\(uri)>")
        req.add("Referred-By", "<\(phone.localUri)>")
        req.add("Contact", phone.contactHeader())
        sendRefer(req)
    }

    func referReplaces(_ consult: Call) {
        guard status == .talking || status == .hold, let phone = phone, let cd = consult.dialog,
              var req = makeRequest("REFER") else { return }
        let replaces = "\(cd.callId);to-tag=\(cd.remoteTag);from-tag=\(cd.localTag)"
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-_.!~*'()")
        let escaped = replaces.addingPercentEncoding(withAllowedCharacters: allowed) ?? replaces
        req.add("Refer-To", "<\(cd.remoteAddr.uri)?Replaces=\(escaped)>")
        req.add("Referred-By", "<\(phone.localUri)>")
        req.add("Contact", phone.contactHeader())
        sendRefer(req)
    }

    private func sendRefer(_ req: SipMessage) {
        transferPending = true
        sendInDialog(req) { [weak self] res in
            guard let self = self, res.statusCode >= 200 else { return }
            if res.statusCode >= 300 {
                self.transferPending = false
                if let phone = self.phone {
                    phone.notify { d in d.phone(phone, call: self, transferSucceeded: false, statusCode: res.statusCode) }
                }
            }
        }
    }

    // MARK: State

    private func connected() {
        if answeredAt == nil { answeredAt = Date() }
        setStatus(held ? .hold : .talking)
        startQuality()
    }

    private func startQuality() {
        guard qualityTimer == nil, let phone = phone else { return }
        let every = phone.configuration.qualityInterval
        guard every > 0 else { return }
        let timer = DispatchSource.makeTimerSource(queue: phone.queue)
        timer.schedule(deadline: .now() + every, repeating: every)
        timer.setEventHandler { [weak self] in
            guard let self = self, self.status != .ended else { return }
            self.media.quality { q in
                guard let q = q else { return }
                self.phone?.queue.async {
                    guard self.status != .ended, let phone = self.phone else { return }
                    self.quality = q
                    self.publishInfo(notifyChange: false)
                    phone.notify { d in d.phone(phone, call: self, quality: q) }
                }
            }
        }
        timer.resume()
        qualityTimer = timer
    }

    private func setStatus(_ next: CallStatus) {
        guard next != status, status != .ended else { return }
        status = next
        publishInfo()
    }

    func finish(_ originator: EndOriginator, _ cause: String, _ code: Int?) {
        guard status != .ended else { return }
        retransmit?.cancel()
        retransmit = nil
        qualityTimer?.cancel()
        qualityTimer = nil
        let duration = answeredAt.map { max(0, Int(Date().timeIntervalSince($0).rounded())) } ?? 0
        let info = CallEndInfo(originator: originator, cause: cause, statusCode: code, duration: duration)
        endInfo = info
        status = .ended
        media.close()
        publishInfo()
        guard let phone = phone else { return }
        phone.callEnded(self)
        phone.notify { d in d.phone(phone, callEnded: self, info: info) }
    }

    private func publishInfo(notifyChange: Bool = true) {
        lock.lock()
        _info.status = status
        _info.callId = vkCallId
        _info.muted = muted
        _info.held = held
        _info.answeredAt = answeredAt
        _info.quality = quality
        _info.end = endInfo
        lock.unlock()
        guard let phone = phone else { return }
        phone.publish()
        if notifyChange { phone.notify { d in d.phone(phone, callChanged: self) } }
    }

    static func cause(code: Int, reason: String) -> String {
        if reason == "Connection Lost" { return "Connection Error" }
        switch code {
        case 300..<400: return "Redirected"
        case 486, 600: return "Busy"
        case 403, 603: return "Rejected"
        case 404, 604: return "Not Found"
        case 480, 410, 408, 430: return "Unavailable"
        case 484: return "Address Incomplete"
        case 487: return "Canceled"
        case 488, 606: return "Incompatible SDP"
        case 401, 407: return "Authentication Error"
        default: return "SIP Failure Code"
        }
    }
}

/// A consultation call made by `Call.attendedTransfer(to:)`.
public final class AttendedTransfer: @unchecked Sendable {
    public let original: Call
    public let consult: Call

    init(original: Call, consult: Call) {
        self.original = original
        self.consult = consult
    }

    /// Joins the original caller with the consulted party. Both calls end on this phone.
    public func complete() {
        guard let phone = original.phone else { return }
        phone.queue.async { self.original.referReplaces(self.consult) }
    }

    /// Ends the consultation and takes the original call off hold.
    public func cancel() {
        guard let phone = original.phone else { return }
        phone.queue.async {
            self.consult.hangupLocked()
            self.original.holdLocked(false)
        }
    }
}
