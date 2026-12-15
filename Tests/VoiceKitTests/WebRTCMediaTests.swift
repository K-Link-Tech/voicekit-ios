import XCTest
import LiveKitWebRTC
@testable import VoiceKit

/// Runs the real WebRTC media session against a second, plain peer connection standing in for
/// the VoiceKit media server.
final class WebRTCMediaTests: XCTestCase {
    private final class Quiet: NSObject, LKRTCPeerConnectionDelegate {
        func peerConnection(_ p: LKRTCPeerConnection, didChange s: LKRTCSignalingState) {}
        func peerConnection(_ p: LKRTCPeerConnection, didAdd s: LKRTCMediaStream) {}
        func peerConnection(_ p: LKRTCPeerConnection, didRemove s: LKRTCMediaStream) {}
        func peerConnectionShouldNegotiate(_ p: LKRTCPeerConnection) {}
        func peerConnection(_ p: LKRTCPeerConnection, didChange s: LKRTCIceConnectionState) {}
        func peerConnection(_ p: LKRTCPeerConnection, didChange s: LKRTCIceGatheringState) {}
        func peerConnection(_ p: LKRTCPeerConnection, didGenerate c: LKRTCIceCandidate) {}
        func peerConnection(_ p: LKRTCPeerConnection, didRemove c: [LKRTCIceCandidate]) {}
        func peerConnection(_ p: LKRTCPeerConnection, didOpen d: LKRTCDataChannel) {}
    }

    private let engine: WebRTCMediaEngine = {
        let e = WebRTCMediaEngine()
        e.gatheringTimeout = 0.5
        return e
    }()
    private let quiet = Quiet()

    /// An offer like the media server's: one send-and-receive audio section.
    private func remoteOffer() throws -> (LKRTCPeerConnection, String) {
        let config = LKRTCConfiguration()
        config.sdpSemantics = .unifiedPlan
        let pc = try XCTUnwrap(engine.factory.peerConnection(with: config, constraints: LKRTCMediaConstraints(mandatoryConstraints: nil, optionalConstraints: nil), delegate: quiet))
        let source = engine.factory.audioSource(with: LKRTCMediaConstraints(mandatoryConstraints: nil, optionalConstraints: nil))
        _ = pc.add(engine.factory.audioTrack(with: source, trackId: "server"), streamIds: ["server"])
        var offer: String?
        let made = expectation(description: "offer")
        pc.offer(for: LKRTCMediaConstraints(mandatoryConstraints: nil, optionalConstraints: nil)) { sdp, _ in
            offer = sdp?.sdp
            made.fulfill()
        }
        wait(for: [made], timeout: 5)
        return (pc, try XCTUnwrap(offer))
    }

    private func run(_ body: (@escaping (Result<String, Error>) -> Void) -> Void) throws -> String {
        var result: Result<String, Error>?
        let done = expectation(description: "sdp")
        body { result = $0; done.fulfill() }
        wait(for: [done], timeout: 10)
        return try XCTUnwrap(result).get()
    }

    private func audioSections(_ sdp: String) -> [String] {
        sdp.components(separatedBy: "m=").dropFirst().filter { $0.hasPrefix("audio") }
    }

    func testAnswerToAnIncomingCallSendsTheMicrophone() throws {
        let (remote, offer) = try remoteOffer()
        defer { remote.close() }
        let session = engine.makeSession()
        defer { session.close() }
        let answer = try run { session.createAnswer(offer: offer, $0) }
        let audio = audioSections(answer)
        XCTAssertEqual(audio.count, 1, answer)
        XCTAssertTrue(audio[0].contains("a=sendrecv"), answer)

        // Hold on the answered call: the same single section, now send only.
        session.setHold(true)
        let hold = try run { session.createOffer(iceRestart: false, $0) }
        let held = audioSections(hold)
        XCTAssertEqual(held.count, 1, hold)
        XCTAssertTrue(held[0].contains("a=sendonly"), hold)
    }

    func testOfferForAnOutgoingCallSendsTheMicrophone() throws {
        let session = engine.makeSession()
        defer { session.close() }
        let offer = try run { session.createOffer(iceRestart: false, $0) }
        let audio = audioSections(offer)
        XCTAssertEqual(audio.count, 1, offer)
        XCTAssertTrue(audio[0].contains("a=sendrecv"), offer)
    }
}
