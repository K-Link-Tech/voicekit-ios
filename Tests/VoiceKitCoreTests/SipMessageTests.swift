@testable import VoiceKitCore
import XCTest

final class SipMessageTests: XCTestCase {
    func testParsesRequestWithCompactAndRepeatedHeaders() throws {
        let text = """
        INVITE sip:1000@t1.sip.example.com SIP/2.0\r
        v: SIP/2.0/WSS a.invalid;branch=z9hG4bKone, SIP/2.0/UDP 10.0.0.1:5060;branch=z9hG4bKtwo\r
        Via: SIP/2.0/UDP 10.0.0.2;branch=z9hG4bKthree\r
        f: "Sales: Ann \\"A\\"" <sip:+14155550123@t1.sip.example.com>;tag=abc\r
        t: <sip:1000@t1.sip.example.com>\r
        i: call-1\r
        CSeq: 7 INVITE\r
        m: <sip:fs@10.0.0.1:5060;alias=1.2.3.4~5060~1>\r
        Record-Route: <sip:edge;lr;r2=on>, <sip:edge2;lr>\r
        X-VK-Call-Id: 4f2e\r
        Subject: long\r
         folded\r
        c: application/sdp\r
        l: 5\r
        \r
        hello extra
        """
        let m = try XCTUnwrap(SipMessage.parse(text))
        XCTAssertEqual(m.method, "INVITE")
        XCTAssertEqual(m.values("via").count, 3)
        XCTAssertEqual(m.topBranch, "z9hG4bKone")
        XCTAssertEqual(m.from?.displayName, "Sales: Ann \"A\"")
        XCTAssertEqual(m.from?.tag, "abc")
        XCTAssertEqual(m.from?.user, "+14155550123")
        XCTAssertNil(m.to?.tag)
        XCTAssertEqual(m.callId, "call-1")
        XCTAssertEqual(m.cseq?.number, 7)
        XCTAssertEqual(m.values("record-route"), ["<sip:edge;lr;r2=on>", "<sip:edge2;lr>"])
        XCTAssertEqual(m.header("x-vk-call-id"), "4f2e")
        XCTAssertEqual(m.header("subject"), "long folded")
        XCTAssertEqual(m.body, "hello")
        XCTAssertTrue(m.hasSdp)
        XCTAssertEqual(NameAddr.parse(m.header("contact")!)?.uri, "sip:fs@10.0.0.1:5060;alias=1.2.3.4~5060~1")
    }

    func testParsesResponseAndSerializesContentLength() throws {
        var m = SipMessage(response: 180, reason: "Ringing")
        m.add("Via", "SIP/2.0/WSS a.invalid;branch=z9hG4bKx")
        m.add("CSeq", "1 INVITE")
        m.body = "ü"
        let text = m.serialized()
        XCTAssertTrue(text.contains("Content-Length: 2\r\n"))
        let back = try XCTUnwrap(SipMessage.parse(text))
        XCTAssertEqual(back.statusCode, 180)
        XCTAssertEqual(back.reason, "Ringing")
        XCTAssertEqual(back.method, "INVITE")
        XCTAssertEqual(back.body, "ü")
    }

    func testNameAddrForms() throws {
        let plain = try XCTUnwrap(NameAddr.parse("sip:1000@example.com;tag=x"))
        XCTAssertEqual(plain.uri, "sip:1000@example.com")
        XCTAssertEqual(plain.tag, "x")
        let withParams = try XCTUnwrap(NameAddr.parse("<sip:a@b;transport=ws>;expires=300;+sip.ice"))
        XCTAssertEqual(withParams.uri, "sip:a@b;transport=ws")
        XCTAssertEqual(withParams.param("expires"), "300")
        XCTAssertEqual(withParams.param("+sip.ice"), "")
        XCTAssertEqual(NameAddr(displayName: "A \"B\"", uri: "sip:x@y", params: []).with(tag: "t").serialized(),
                       "\"A \\\"B\\\"\" <sip:x@y>;tag=t")
        XCTAssertEqual(SipUri.host(of: "sip:1000@t1.example.com:5061;transport=tls"), "t1.example.com")
        XCTAssertEqual(SipUri.user(of: "sip:%2B1415@x"), "+1415")
    }

    func testDigestMatchesRfc2617Example() throws {
        let ch = try XCTUnwrap(DigestChallenge.parse(
            "Digest realm=\"testrealm@host.com\", qop=\"auth,auth-int\", nonce=\"dcd98b7102dd2f0e8b11d0f600bfb0c093\", opaque=\"5ccc069c403ebaf9f0171e9517f40e41\""))
        let header = Digest.authorization(challenge: ch, method: "GET", uri: "/dir/index.html", username: "Mufasa",
                                          password: "Circle Of Life", nonceCount: 1, cnonce: "0a4f113b")
        XCTAssertTrue(header.contains("response=\"6629fae49393a05397450978507c4ef1\""), header)
        XCTAssertTrue(header.contains("qop=auth, nc=00000001"))
        XCTAssertTrue(header.contains("opaque=\"5ccc069c403ebaf9f0171e9517f40e41\""))
    }

    func testDigestWithoutQop() throws {
        let ch = try XCTUnwrap(DigestChallenge.parse("Digest realm=\"r\", nonce=\"n\""))
        let header = Digest.authorization(challenge: ch, method: "REGISTER", uri: "sip:r", username: "u", password: "p")
        let ha1 = Digest.md5("u:r:p"), ha2 = Digest.md5("REGISTER:sip:r")
        XCTAssertTrue(header.contains("response=\"\(Digest.md5("\(ha1):n:\(ha2)"))\""))
        XCTAssertFalse(header.contains("qop"))
        XCTAssertNil(DigestChallenge.parse("Digest realm=\"r\", nonce=\"n\", algorithm=SHA-256"))
    }

    func testTokenDecodesWrappedAndPlain() throws {
        let json = #"{"sip_username":"1:1000","sip_password":"p","sip_domain":"d","extension":"1000","ws_url":"wss://e/ws","expires_at":"2026-12-09T10:00:00.123Z","dial_country":"US"}"#
        let a = try SdkToken.decode(Data(json.utf8))
        XCTAssertEqual(a.extension, "1000")
        XCTAssertEqual(a.dialCountry, "US")
        let b = try SdkToken.decode(Data(#"{"token":\#(json)}"#.utf8))
        XCTAssertEqual(a, b)
        let c = try SdkToken.decode(Data(json.replacingOccurrences(of: ".123Z", with: "Z").utf8))
        XCTAssertEqual(c.extension, "1000")
    }

    func testCallerParsing() throws {
        var req = SipMessage(request: "INVITE", uri: "sip:1000@d")
        req.add("From", "\"Support:Jane\" <sip:+14155550123@d>;tag=a")
        req.add("X-VK-Queue", "Support")
        req.add("X-VK-Call-Id", "c1")
        var c = Call.parseCaller(req)
        XCTAssertEqual(c.queue, "Support")
        XCTAssertEqual(c.name, "Jane")
        XCTAssertEqual(c.headers["x-vk-call-id"], "c1")
        req.remove("X-VK-Queue")
        req.set("From", "\"+1415:Jane\" <sip:+14155550123@d>;tag=a")
        c = Call.parseCaller(req)
        XCTAssertNil(c.queue)
        XCTAssertEqual(c.number, "+14155550123")
    }

    func testMos() {
        XCTAssertNil(CallQuality.mos(rtt: nil, jitter: nil, packetLoss: nil))
        XCTAssertEqual(CallQuality.mos(rtt: 0.05, jitter: 0.005, packetLoss: 0), 4.39)
        XCTAssertLessThan(CallQuality.mos(rtt: 0.4, jitter: 0.05, packetLoss: 10)!, 3)
    }
}
