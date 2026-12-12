@testable import VoiceKitCore
import XCTest

final class PhoneFlowTests: XCTestCase {
    var transports: [FakeTransport] = []
    var media: FakeMediaEngine!
    var phone: Phone!
    var delegate: RecordingDelegate!
    var tokenCalls = 0

    var transport: FakeTransport { transports.last! }

    override func setUp() {
        super.setUp()
        makePhone()
    }

    func makePhone(reconnectMinDelay: TimeInterval = 0.05) {
        media = FakeMediaEngine()
        var config = Phone.Configuration(tokenProvider: { [unowned self] in
            self.tokenCalls += 1
            return testToken
        })
        config.callbackQueue = DispatchQueue(label: "test.callbacks")
        config.displayName = "Agent One"
        config.reconnectMinDelay = reconnectMinDelay
        config.qualityInterval = 0
        phone = Phone(configuration: config, media: media, transport: { [unowned self] in
            let t = FakeTransport()
            self.transports.append(t)
            return t
        })
        delegate = RecordingDelegate()
        phone.delegate = delegate
    }

    override func tearDown() {
        phone.stop()
        phone = nil
        super.tearDown()
    }

    /// Starts the phone and completes registration (401 challenge, then 200).
    func register() {
        phone.start()
        waitUntil(phone) { self.transports.last?.requests("REGISTER").count == 1 }
        let first = transport.requests("REGISTER")[0]
        XCTAssertEqual(first.requestUri, "sip:t1.sip.example.com")
        XCTAssertEqual(first.to?.uri, "sip:1000@t1.sip.example.com")
        XCTAssertTrue(first.header("contact")!.contains(";transport=ws>;+sip.ice;reg-id=1;+sip.instance=\"<urn:uuid:"))
        XCTAssertNil(first.header("authorization"))
        transport.deliver(reply(to: first, 401, "Unauthorized", toTag: "r1",
                                extra: [("WWW-Authenticate", "Digest realm=\"t1.sip.example.com\", nonce=\"abc\"")]))
        waitUntil(phone) { self.transport.requests("REGISTER").count == 2 }
        let second = transport.requests("REGISTER")[1]
        XCTAssertEqual(second.cseq?.number, 2)
        XCTAssertEqual(second.callId, first.callId)
        XCTAssertNotEqual(second.topBranch, first.topBranch)
        XCTAssertTrue(second.header("authorization")!.contains("username=\"1999999999:1000\""))
        transport.deliver(reply(to: second, 200, "OK", toTag: "r1",
                                extra: [("Contact", second.header("contact")!.replacingOccurrences(of: "expires=300", with: "expires=120"))]))
        waitUntil(phone) { self.phone.state.registration == .registered }
    }

    func testRegisters() {
        register()
        XCTAssertEqual(phone.state.extension, "1000")
        XCTAssertEqual(tokenCalls, 1)
    }

    func testRefusedTwiceFails() {
        phone.start()
        for round in 0..<2 {
            waitUntil(phone) { self.transports.last?.requests("REGISTER").count == 2 * round + 1 }
            let req = transport.requests("REGISTER").last!
            transport.deliver(reply(to: req, 401, "Unauthorized", toTag: "x",
                                    extra: [("WWW-Authenticate", "Digest realm=\"r\", nonce=\"n\(round)\"")]))
            waitUntil(phone) { self.transport.requests("REGISTER").count == 2 * round + 2 }
            transport.deliver(reply(to: transport.requests("REGISTER").last!, 403, "Forbidden", toTag: "x"))
        }
        waitUntil(phone) { self.phone.state.registration == .failed }
        XCTAssertEqual(tokenCalls, 2, "refreshes the token once before giving up")
        XCTAssertEqual(phone.state.error?.code, .registrationRefused)
    }

    func testOutgoingCallWithAuthRingingAnswerAndHangup() throws {
        register()
        let call = try phone.call("+1 (415) 555-0123", headers: ["X-Ticket": "42"])
        waitUntil(phone) { self.transport.requests("INVITE").count == 1 }
        let invite = transport.requests("INVITE")[0]
        XCTAssertEqual(invite.requestUri, "sip:+14155550123@t1.sip.example.com")
        XCTAssertEqual(invite.header("x-ticket"), "42")
        XCTAssertEqual(invite.from?.displayName, "Agent One")
        XCTAssertTrue(invite.hasSdp)
        XCTAssertEqual(call.info.status, .calling)

        transport.deliver(reply(to: invite, 407, "Proxy Authentication Required", toTag: "p1",
                                extra: [("Proxy-Authenticate", "Digest realm=\"t1.sip.example.com\", nonce=\"n2\", qop=\"auth\"")]))
        waitUntil(phone) { self.transport.requests("INVITE").count == 2 }
        let ack407 = try XCTUnwrap(transport.requests("ACK").first)
        XCTAssertEqual(ack407.topBranch, invite.topBranch, "ACK for a non-2xx answer reuses the INVITE branch")
        XCTAssertEqual(ack407.to?.tag, "p1")
        let invite2 = transport.requests("INVITE")[1]
        XCTAssertEqual(invite2.cseq?.number, 2)
        XCTAssertTrue(invite2.header("proxy-authorization")!.contains("qop=auth"))
        XCTAssertEqual(invite2.from?.tag, invite.from?.tag)

        transport.deliver(reply(to: invite2, 100, "Trying"))
        transport.deliver(reply(to: invite2, 180, "Ringing", toTag: "fs1", extra: [("X-VK-Call-Id", "vk-1")]))
        waitUntil(phone) { call.info.status == .connecting }
        XCTAssertEqual(call.info.callId, "vk-1")

        transport.deliver(reply(to: invite2, 200, "OK", toTag: "fs1",
                                extra: [("Record-Route", "<sip:edge1;lr>"), ("Record-Route", "<sip:edge2;lr;transport=ws>"),
                                        ("Contact", "<sip:mod_sofia@10.0.0.9:5080;alias=1~2~1>")],
                                body: "v=0\r\ns=answer\r\n"))
        waitUntil(phone) { call.info.status == .talking }
        let ack = try XCTUnwrap(transport.requests("ACK").last)
        XCTAssertEqual(ack.requestUri, "sip:mod_sofia@10.0.0.9:5080;alias=1~2~1")
        XCTAssertEqual(ack.values("route"), ["<sip:edge2;lr;transport=ws>", "<sip:edge1;lr>"])
        XCTAssertEqual(ack.cseq?.number, 2)
        XCTAssertNotNil(call.info.answeredAt)
        waitUntil(phone) { self.media.sessions[0].answersSet == ["v=0\r\ns=answer\r\n"] }

        call.hangup()
        waitUntil(phone) { self.transport.requests("BYE").count == 1 }
        let bye = transport.requests("BYE")[0]
        XCTAssertEqual(bye.cseq?.number, 3)
        XCTAssertEqual(bye.to?.tag, "fs1")
        XCTAssertEqual(bye.values("route"), ack.values("route"))
        waitUntil(phone) { self.delegate.events.contains("ended:local:Terminated") }
        XCTAssertTrue(phone.state.calls.isEmpty)
        XCTAssertTrue(media.sessions[0].closed)
    }

    func testOutgoingCancelAfterRinging() throws {
        register()
        let call = try phone.call("1001")
        waitUntil(phone) { self.transport.requests("INVITE").count == 1 }
        let invite = transport.requests("INVITE")[0]
        transport.deliver(reply(to: invite, 180, "Ringing", toTag: "x"))
        waitUntil(phone) { call.info.status == .connecting }
        call.hangup()
        waitUntil(phone) { self.transport.requests("CANCEL").count == 1 }
        let cancel = transport.requests("CANCEL")[0]
        XCTAssertEqual(cancel.topBranch, invite.topBranch)
        XCTAssertEqual(cancel.cseq?.number, 1)
        XCTAssertNil(cancel.to?.tag)
        transport.deliver(reply(to: cancel, 200, "OK"))
        transport.deliver(reply(to: invite, 487, "Request Terminated", toTag: "x"))
        waitUntil(phone) { self.transport.requests("ACK").count == 1 }
        XCTAssertTrue(delegate.events.contains("ended:local:Canceled"))
    }

    func testOutgoingBusy() throws {
        register()
        let call = try phone.call("1001")
        waitUntil(phone) { self.transport.requests("INVITE").count == 1 }
        transport.deliver(reply(to: transport.requests("INVITE")[0], 486, "Busy Here", toTag: "x"))
        waitUntil(phone) { call.info.status == .ended }
        XCTAssertEqual(call.info.end?.cause, "Busy")
        XCTAssertEqual(call.info.end?.statusCode, 486)
        XCTAssertEqual(call.info.end?.originator, .remote)
    }

    func incomingInvite(callId: String = "in-1", branch: String = "z9hG4bKin1", body: String = "v=0\r\ns=fs-offer\r\n") -> String {
        """
        INVITE sip:abc@x.invalid;transport=ws SIP/2.0\r
        Via: SIP/2.0/WSS 203.0.113.1:443;branch=\(branch)\r
        Via: SIP/2.0/UDP 10.0.0.9:5080;branch=z9hG4bKfs\r
        Record-Route: <sip:203.0.113.1:443;transport=ws;r2=on;lr>\r
        Record-Route: <sip:10.0.0.1;r2=on;lr>\r
        From: "Support:Jane" <sip:+14155550123@t1.sip.example.com>;tag=fstag\r
        To: <sip:1000@t1.sip.example.com>\r
        Call-ID: \(callId)\r
        CSeq: 10 INVITE\r
        Contact: <sip:mod_sofia@10.0.0.9:5080>\r
        X-VK-Call-Id: vk-in\r
        X-VK-Queue: Support\r
        Content-Type: application/sdp\r
        Content-Length: \(body.utf8.count)\r
        \r
        \(body)
        """
    }

    func testIncomingCallAnswerAndRemoteHangup() throws {
        register()
        transport.deliver(incomingInvite())
        waitUntil(phone) { self.transport.responses(180).count == 1 }
        let ringing = transport.responses(180)[0]
        let localTag = try XCTUnwrap(ringing.to?.tag)
        XCTAssertEqual(ringing.values("via").count, 2)
        XCTAssertEqual(ringing.values("record-route").count, 2)
        waitUntil(phone) { self.delegate.incoming.count == 1 }
        let call = delegate.incoming[0]
        XCTAssertEqual(call.info.number, "+14155550123")
        XCTAssertEqual(call.info.name, "Jane")
        XCTAssertEqual(call.info.queue, "Support")
        XCTAssertEqual(call.info.callId, "vk-in")
        XCTAssertEqual(phone.state.incoming?.id, call.id)

        call.answer()
        waitUntil(phone) { self.transport.responses(200).contains { $0.cseq?.method == "INVITE" } }
        let ok = transport.responses(200).first { $0.cseq?.method == "INVITE" }!
        XCTAssertEqual(ok.to?.tag, localTag)
        XCTAssertEqual(ok.body, "v=0\r\ns=answer\r\n")
        XCTAssertEqual(media.sessions[0].offersAnswered, ["v=0\r\ns=fs-offer\r\n"])
        XCTAssertEqual(call.info.status, .talking)

        transport.deliver("""
        ACK sip:abc@x.invalid;transport=ws SIP/2.0\r
        Via: SIP/2.0/WSS 203.0.113.1:443;branch=z9hG4bKack\r
        From: <sip:+14155550123@t1.sip.example.com>;tag=fstag\r
        To: <sip:1000@t1.sip.example.com>;tag=\(localTag)\r
        Call-ID: in-1\r
        CSeq: 10 ACK\r
        Content-Length: 0\r
        \r

        """)
        // No retransmission once the ACK arrived.
        Thread.sleep(forTimeInterval: 0.7)
        XCTAssertEqual(transport.responses(200).filter { $0.cseq?.method == "INVITE" }.count, 1)

        // Our BYE would go to the Contact through the record-route set in order.
        transport.deliver("""
        BYE sip:abc@x.invalid;transport=ws SIP/2.0\r
        Via: SIP/2.0/WSS 203.0.113.1:443;branch=z9hG4bKbye\r
        From: <sip:+14155550123@t1.sip.example.com>;tag=fstag\r
        To: <sip:1000@t1.sip.example.com>;tag=\(localTag)\r
        Call-ID: in-1\r
        CSeq: 11 BYE\r
        Content-Length: 0\r
        \r

        """)
        waitUntil(phone) { call.info.status == .ended }
        XCTAssertEqual(call.info.end?.originator, .remote)
        XCTAssertTrue(transport.responses(200).contains { $0.cseq?.method == "BYE" })
    }

    func testIncomingRetransmits200UntilAck() throws {
        register()
        transport.deliver(incomingInvite())
        waitUntil(phone) { self.delegate.incoming.count == 1 }
        delegate.incoming[0].answer()
        waitUntil(phone, timeout: 3) { self.transport.responses(200).filter { $0.cseq?.method == "INVITE" }.count >= 3 }
    }

    func testIncomingCancelled() throws {
        register()
        transport.deliver(incomingInvite())
        waitUntil(phone) { self.delegate.incoming.count == 1 }
        transport.deliver("""
        CANCEL sip:abc@x.invalid;transport=ws SIP/2.0\r
        Via: SIP/2.0/WSS 203.0.113.1:443;branch=z9hG4bKin1\r
        From: "Support:Jane" <sip:+14155550123@t1.sip.example.com>;tag=fstag\r
        To: <sip:1000@t1.sip.example.com>\r
        Call-ID: in-1\r
        CSeq: 10 CANCEL\r
        Content-Length: 0\r
        \r

        """)
        waitUntil(phone) { self.transport.responses(487).count == 1 }
        XCTAssertTrue(transport.responses(200).contains { $0.cseq?.method == "CANCEL" })
        waitUntil(phone) { self.delegate.events.contains("ended:remote:Canceled") }
    }

    func testIncomingReject() throws {
        register()
        transport.deliver(incomingInvite())
        waitUntil(phone) { self.delegate.incoming.count == 1 }
        delegate.incoming[0].reject()
        waitUntil(phone) { self.transport.responses(486).count == 1 }
        XCTAssertEqual(delegate.incoming[0].info.end?.cause, "Rejected")
    }

    func testCallWaitingReject() throws {
        phone = Phone(configuration: {
            var c = phone.configuration
            c.callWaiting = .reject
            return c
        }(), media: media, transport: { [unowned self] in
            let t = FakeTransport()
            self.transports.append(t)
            return t
        })
        phone.delegate = delegate
        register()
        transport.deliver(incomingInvite())
        waitUntil(phone) { self.delegate.incoming.count == 1 }
        transport.deliver(incomingInvite(callId: "in-2", branch: "z9hG4bKin2"))
        waitUntil(phone) { self.transport.responses(486).count == 1 }
    }

    /// Answers an outgoing call and returns it with its INVITE.
    func connectedOutgoing() throws -> (Call, SipMessage) {
        register()
        let call = try phone.call("1001")
        waitUntil(phone) { self.transport.requests("INVITE").count == 1 }
        let invite = transport.requests("INVITE")[0]
        transport.deliver(reply(to: invite, 200, "OK", toTag: "fs1", extra: [("Contact", "<sip:fs@10.0.0.9>")],
                                body: "v=0\r\ns=a\r\n"))
        waitUntil(phone) { call.info.status == .talking }
        return (call, invite)
    }

    func testHoldAndUnhold() throws {
        let (call, _) = try connectedOutgoing()
        call.hold()
        waitUntil(phone) { self.transport.requests("INVITE").count == 2 }
        let reinvite = transport.requests("INVITE")[1]
        XCTAssertEqual(reinvite.to?.tag, "fs1")
        XCTAssertEqual(reinvite.requestUri, "sip:fs@10.0.0.9")
        XCTAssertTrue(reinvite.body.contains("a=sendonly"))
        XCTAssertEqual(call.info.status, .hold)
        XCTAssertTrue(media.sessions[0].muted)
        transport.deliver(reply(to: reinvite, 200, "OK", extra: [("Contact", "<sip:fs@10.0.0.9>")], body: "v=0\r\ns=held\r\n"))
        waitUntil(phone) { self.transport.requests("ACK").count == 2 }
        XCTAssertEqual(transport.requests("ACK")[1].cseq?.number, reinvite.cseq?.number)

        call.unhold()
        waitUntil(phone) { self.transport.requests("INVITE").count == 3 }
        XCTAssertTrue(transport.requests("INVITE")[2].body.contains("a=sendrecv"))
        transport.deliver(reply(to: transport.requests("INVITE")[2], 500, "Server Error"))
        waitUntil(phone) { call.info.status == .hold }
        XCTAssertEqual(media.sessions[0].rolledBack, 1, "a refused offer is rolled back")
    }

    func testIncomingReinviteGetsAnAnswer() throws {
        let (call, invite) = try connectedOutgoing()
        transport.deliver("""
        INVITE sip:abc@x.invalid;transport=ws SIP/2.0\r
        Via: SIP/2.0/WSS 203.0.113.1:443;branch=z9hG4bKre\r
        From: <sip:1001@t1.sip.example.com>;tag=fs1\r
        To: <sip:1000@t1.sip.example.com>;tag=\(invite.from!.tag!)\r
        Call-ID: \(invite.callId)\r
        CSeq: 20 INVITE\r
        Contact: <sip:fs@10.0.0.10>\r
        Content-Type: application/sdp\r
        Content-Length: 12\r
        \r
        v=0\r
        s=moh\r

        """)
        waitUntil(phone) { self.transport.responses(200).contains { $0.cseq?.number == 20 } }
        XCTAssertEqual(call.info.status, .talking)
        // The new Contact is the new remote target.
        call.hangup()
        waitUntil(phone) { self.transport.requests("BYE").count == 1 }
        XCTAssertEqual(transport.requests("BYE")[0].requestUri, "sip:fs@10.0.0.10")
    }

    func testBlindTransfer() throws {
        let (call, _) = try connectedOutgoing()
        call.blindTransfer(to: "1002")
        waitUntil(phone) { self.transport.requests("REFER").count == 1 }
        let refer = transport.requests("REFER")[0]
        XCTAssertEqual(refer.header("refer-to"), "<sip:1002@t1.sip.example.com>")
        transport.deliver(reply(to: refer, 202, "Accepted"))
        let fromTag = refer.from!.tag!
        transport.deliver("""
        NOTIFY sip:abc@x.invalid;transport=ws SIP/2.0\r
        Via: SIP/2.0/WSS 203.0.113.1:443;branch=z9hG4bKn\r
        From: <sip:1001@t1.sip.example.com>;tag=fs1\r
        To: <sip:1000@t1.sip.example.com>;tag=\(fromTag)\r
        Call-ID: \(refer.callId)\r
        CSeq: 30 NOTIFY\r
        Event: refer\r
        Subscription-State: terminated;reason=noresource\r
        Content-Type: message/sipfrag\r
        Content-Length: 14\r
        \r
        SIP/2.0 200 OK
        """)
        waitUntil(phone) { self.transport.requests("BYE").count == 1 }
        waitUntil(phone) { self.delegate.events.contains("transfer:true") }
        XCTAssertEqual(call.info.end?.cause, "Transferred")
    }

    func testAttendedTransferSendsReplaces() throws {
        let (call, _) = try connectedOutgoing()
        let transfer = try call.attendedTransfer(to: "1003")
        waitUntil(phone) { self.transport.requests("INVITE").count == 3 } // original, hold, consult
        let consultInvite = transport.requests("INVITE").last { $0.requestUri.hasPrefix("sip:1003") }!
        transport.deliver(reply(to: consultInvite, 200, "OK", toTag: "c1", extra: [("Contact", "<sip:fs@10.0.0.9>")],
                                body: "v=0\r\n"))
        waitUntil(phone) { transfer.consult.info.status == .talking }
        transfer.complete()
        waitUntil(phone) { self.transport.requests("REFER").count == 1 }
        let referTo = transport.requests("REFER")[0].header("refer-to")!
        XCTAssertEqual(referTo, "<sip:1003@t1.sip.example.com?Replaces=\(consultInvite.callId)%3Bto-tag%3Dc1%3Bfrom-tag%3D\(consultInvite.from!.tag!)>")
    }

    func testDtmfFallsBackToInfo() throws {
        let (call, _) = try connectedOutgoing()
        media.sessions[0].dtmfWorks = false
        call.sendDTMF("1#x")
        waitUntil(phone) { self.transport.requests("INFO").count == 2 }
        XCTAssertEqual(transport.requests("INFO")[0].body, "Signal=1\r\nDuration=160\r\n")
    }

    func testAnswersKeepAliveOptions() {
        register()
        transport.deliver("""
        OPTIONS sip:abc@x.invalid;transport=ws SIP/2.0\r
        Via: SIP/2.0/WSS 203.0.113.1:443;branch=z9hG4bKo\r
        From: <sip:edge@t1.sip.example.com>;tag=k\r
        To: <sip:abc@x.invalid>\r
        Call-ID: ka-1\r
        CSeq: 1 OPTIONS\r
        Content-Length: 0\r
        \r

        """)
        waitUntil(phone) { self.transport.responses(200).contains { $0.cseq?.method == "OPTIONS" } }
    }

    func testReconnectReregistersAndMovesCalls() throws {
        let (call, _) = try connectedOutgoing()
        let old = transport
        old.drop()
        waitUntil(phone) { self.transports.count == 2 && self.transports[1].requests("REGISTER").count == 1 }
        XCTAssertEqual(call.info.status, .talking, "a dropped connection does not end the call")
        let t2 = transports[1]
        t2.deliver(reply(to: t2.requests("REGISTER")[0], 200, "OK", toTag: "r"))
        waitUntil(phone) { t2.requests("INVITE").count == 1 }
        XCTAssertEqual(media.sessions[0].iceRestarts, 1)
        XCTAssertEqual(t2.requests("INVITE")[0].to?.tag, "fs1")
    }

    func testReconnectNowSkipsTheBackoff() {
        phone.stop()
        makePhone(reconnectMinDelay: 60)
        register()
        transport.drop()
        waitUntil(phone) { self.phone.state.registration == .reconnecting }
        Thread.sleep(forTimeInterval: 0.2)
        XCTAssertEqual(transports.count, 1, "waits out its 60 s backoff")
        phone.reconnectNow()
        waitUntil(phone) { self.transports.count == 2 && self.transports[1].requests("REGISTER").count == 1 }
    }

    func testReconnectNowLeavesAWorkingPhoneAndItsCallAlone() throws {
        let (call, _) = try connectedOutgoing()
        phone.reconnectNow()
        Thread.sleep(forTimeInterval: 0.2)
        XCTAssertEqual(transports.count, 1)
        XCTAssertEqual(call.info.status, .talking)
        XCTAssertEqual(phone.state.registration, .registered)
    }

    func testReconnectNowStartsAnIdlePhone() {
        phone.reconnectNow()
        waitUntil(phone) { self.transports.last?.requests("REGISTER").count == 1 }
    }

    func testStopUnregisters() {
        register()
        phone.stop()
        waitUntil(phone) { self.transport.requests("REGISTER").count == 3 }
        XCTAssertEqual(transport.requests("REGISTER")[2].header("expires"), "0")
        waitUntil(phone) { self.phone.state.registration == .idle }
    }

    func testCallBeforeStartThrows() {
        XCTAssertThrowsError(try phone.call("1001")) { error in
            XCTAssertEqual((error as? PhoneError)?.code, .notStarted)
        }
    }

    // MARK: Push

    func testPushTokenIsSentAfterRegistering() {
        let http = FakePushHTTP()
        phone.pushHTTP = http
        phone.setPushToken(PushRegistration(token: "abcd", appId: "com.example.app", sandbox: true))
        Thread.sleep(forTimeInterval: 0.1)
        XCTAssertTrue(http.sent.isEmpty)
        register()
        waitUntil(phone) { http.sent.count == 1 }
        let s = http.sent[0]
        XCTAssertEqual(s.method, "PUT")
        XCTAssertEqual(s.url.absoluteString, "https://api.voicekit.cloud/v1/sdk/push-device")
        XCTAssertEqual(s.auth, "Basic " + Data("1999999999:1000:secret".utf8).base64EncodedString())
        XCTAssertEqual(s.body["token"] as? String, "abcd")
        XCTAssertEqual(s.body["platform"] as? String, "apns")
        XCTAssertEqual(s.body["app_id"] as? String, "com.example.app")
        XCTAssertEqual(s.body["sandbox"] as? Bool, true)
        XCTAssertEqual(s.body["sip_domain"] as? String, "t1.sip.example.com")
        waitUntil(phone) { self.delegate.events.contains("push:true") }

        phone.setPushToken(PushRegistration(token: "abcd", appId: "com.example.app", sandbox: true))
        phone.setPushToken(PushRegistration(token: "ef01", appId: "com.example.app", sandbox: true))
        waitUntil(phone) { http.sent.count == 2 }
        XCTAssertEqual(http.sent[1].body["token"] as? String, "ef01")

        phone.removePushToken()
        waitUntil(phone) { http.sent.count == 3 }
        XCTAssertEqual(http.sent[2].method, "DELETE")
        XCTAssertNil(http.sent[2].body["token"])
    }

    func testPushWithoutAKeyIsReported() {
        let http = FakePushHTTP()
        http.reply = #"{"push_ready":false}"#
        phone.pushHTTP = http
        register()
        phone.setPushToken(PushRegistration(token: "abcd", appId: "com.example.app"))
        waitUntil(phone) { self.delegate.events.contains("push:false") }
    }

    func testObserversHearEventsToo() {
        let extra = RecordingDelegate()
        phone.addObserver(extra)
        register()
        waitUntil(phone) { extra.events.contains("reg:registered") }
        phone.removeObserver(extra)
    }

    func testParsesPushPayloads() {
        let apns: [AnyHashable: Any] = ["aps": [:] as [String: Any], "vk": ["type": "call", "call_id": "c1", "from": "+14155550123", "name": "Ann", "sent_at": 1_700_000_000_000] as [String: Any]]
        let m = PushMessage.parse(apns)
        XCTAssertEqual(m?.callId, "c1")
        XCTAssertEqual(m?.name, "Ann")
        XCTAssertTrue(m?.isCall == true)
        XCTAssertEqual(m?.sentAt, Date(timeIntervalSince1970: 1_700_000_000))
        let fcm: [AnyHashable: Any] = ["vk_type": "cancel", "vk_call_id": "c1", "vk_reason": "answered"]
        XCTAssertEqual(PushMessage.parse(fcm)?.reason, "answered")
        XCTAssertNil(PushMessage.parse(["aps": [:] as [String: Any]]))
        XCTAssertEqual(PushRegistration.hex(Data([0x0a, 0xff])), "0aff")
    }
}
