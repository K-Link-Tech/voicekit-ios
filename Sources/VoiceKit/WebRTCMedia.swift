import Foundation
import LiveKitWebRTC
@_exported import VoiceKitCore

/// STUN or TURN server for WebRTC. Usually not needed: VoiceKit media servers have public IPs.
public struct IceServer: Sendable {
    public var urls: [String]
    public var username: String?
    public var credential: String?

    public init(urls: [String], username: String? = nil, credential: String? = nil) {
        self.urls = urls
        self.username = username
        self.credential = credential
    }
}

/// Audio for VoiceKit calls, built on Google's WebRTC. One engine serves every call of a phone.
public final class WebRTCMediaEngine: MediaEngine {
    let factory: LKRTCPeerConnectionFactory
    public var iceServers: [IceServer]
    /// Seconds to wait for ICE candidates before sending an offer or answer anyway.
    public var gatheringTimeout: TimeInterval = 2

    private static let sslOnce: Void = { _ = LKRTCInitializeSSL() }()

    public init(iceServers: [IceServer] = []) {
        _ = WebRTCMediaEngine.sslOnce
        self.iceServers = iceServers
        factory = LKRTCPeerConnectionFactory()
    }

    public func makeSession() -> MediaSession {
        WebRTCMediaSession(engine: self)
    }
}

enum MediaError: Error, LocalizedError {
    case noPeerConnection
    case sdp(String)

    var errorDescription: String? {
        switch self {
        case .noPeerConnection: return "WebRTC could not create a peer connection."
        case let .sdp(text): return text
        }
    }
}

final class WebRTCMediaSession: NSObject, MediaSession, LKRTCPeerConnectionDelegate, @unchecked Sendable {
    private let engine: WebRTCMediaEngine
    private var pc: LKRTCPeerConnection?
    private var track: LKRTCAudioTrack?
    private var transceiver: LKRTCRtpTransceiver?
    private let lock = NSLock()
    private var gatheringWaiters: [() -> Void] = []
    private var closed = false

    init(engine: WebRTCMediaEngine) {
        self.engine = engine
        super.init()
        let config = LKRTCConfiguration()
        config.sdpSemantics = .unifiedPlan
        config.bundlePolicy = .balanced // like browsers: the edge answers without a=group:BUNDLE
        config.rtcpMuxPolicy = .require
        config.continualGatheringPolicy = .gatherOnce
        config.iceServers = engine.iceServers.map { LKRTCIceServer(urlStrings: $0.urls, username: $0.username, credential: $0.credential) }
        let constraints = LKRTCMediaConstraints(mandatoryConstraints: nil, optionalConstraints: ["DtlsSrtpKeyAgreement": "true"])
        guard let pc = engine.factory.peerConnection(with: config, constraints: constraints, delegate: self) else { return }
        self.pc = pc
        let source = engine.factory.audioSource(with: LKRTCMediaConstraints(mandatoryConstraints: nil, optionalConstraints: nil))
        let track = engine.factory.audioTrack(with: source, trackId: "vk-audio-\(UUID().uuidString.prefix(8))")
        self.track = track
        // addTrack, not addTransceiver: an incoming offer only reuses a transceiver that addTrack
        // created. One from addTransceiver stays unmatched, WebRTC adds a receive-only one, and the
        // answer to every incoming call says a=recvonly (the caller hears nothing).
        let sender = pc.add(track, streamIds: ["vk"])
        transceiver = pc.transceivers.first { $0.sender.senderId == sender?.senderId }
    }

    // MARK: Offer / answer

    func createOffer(iceRestart: Bool, _ done: @escaping (Result<String, Error>) -> Void) {
        guard let pc = pc else { return done(.failure(MediaError.noPeerConnection)) }
        if iceRestart { pc.restartIce() }
        let constraints = LKRTCMediaConstraints(
            // No OfferToReceiveAudio: our own transceiver covers audio, and the legacy option adds
            // a second, receive-only m= line whenever ours is send-only (on hold).
            mandatoryConstraints: iceRestart ? ["IceRestart": "true"] : nil,
            optionalConstraints: nil)
        pc.offer(for: constraints) { [weak self] sdp, error in
            guard let self = self, let sdp = sdp else { return done(.failure(error ?? MediaError.sdp("No offer was created."))) }
            pc.setLocalDescription(sdp) { error in
                if let error = error { return done(.failure(error)) }
                self.whenGathered { done(self.localSdp()) }
            }
        }
    }

    func createAnswer(offer: String, _ done: @escaping (Result<String, Error>) -> Void) {
        guard let pc = pc else { return done(.failure(MediaError.noPeerConnection)) }
        pc.setRemoteDescription(LKRTCSessionDescription(type: .offer, sdp: offer)) { [weak self] error in
            guard let self = self else { return }
            if let error = error { return done(.failure(error)) }
            let constraints = LKRTCMediaConstraints(mandatoryConstraints: nil, optionalConstraints: nil)
            pc.answer(for: constraints) { sdp, error in
                guard let sdp = sdp else { return done(.failure(error ?? MediaError.sdp("No answer was created."))) }
                pc.setLocalDescription(sdp) { error in
                    if let error = error { return done(.failure(error)) }
                    self.whenGathered { done(self.localSdp()) }
                }
            }
        }
    }

    func setAnswer(_ sdp: String, _ done: @escaping (Error?) -> Void) {
        guard let pc = pc else { return done(MediaError.noPeerConnection) }
        let answer = LKRTCSessionDescription(type: .answer, sdp: sdp)
        switch pc.signalingState {
        case .haveLocalOffer:
            pc.setRemoteDescription(answer, completionHandler: done)
        case .stable:
            // The early answer (183) was applied already. A different final answer needs a new
            // local offer before it can be set.
            if pc.remoteDescription?.sdp == sdp { return done(nil) }
            let constraints = LKRTCMediaConstraints(mandatoryConstraints: nil, optionalConstraints: nil)
            pc.offer(for: constraints) { offer, error in
                guard let offer = offer else { return done(error ?? MediaError.sdp("No offer was created.")) }
                pc.setLocalDescription(offer) { error in
                    if let error = error { return done(error) }
                    pc.setRemoteDescription(answer, completionHandler: done)
                }
            }
        default:
            done(MediaError.sdp("Not expecting an answer now."))
        }
    }

    func rollback() {
        guard let pc = pc, pc.signalingState == .haveLocalOffer else { return }
        pc.setLocalDescription(LKRTCSessionDescription(type: .rollback, sdp: "")) { _ in }
    }

    private func localSdp() -> Result<String, Error> {
        guard let sdp = pc?.localDescription?.sdp else { return .failure(MediaError.sdp("No local description.")) }
        return .success(sdp)
    }

    /// Runs `body` once ICE gathering is complete, or after the timeout with what was found.
    private func whenGathered(_ body: @escaping () -> Void) {
        lock.lock()
        if pc?.iceGatheringState == .complete {
            lock.unlock()
            body()
            return
        }
        var fired = false
        let once: () -> Void = { [weak self] in
            guard let self = self else { return }
            self.lock.lock()
            if fired {
                self.lock.unlock()
                return
            }
            fired = true
            self.lock.unlock()
            body()
        }
        gatheringWaiters.append(once)
        lock.unlock()
        DispatchQueue.global().asyncAfter(deadline: .now() + engine.gatheringTimeout, execute: once)
    }

    // MARK: Controls

    func setHold(_ held: Bool) {
        transceiver?.setDirection(held ? .sendOnly : .sendRecv, error: nil)
    }

    func setMuted(_ muted: Bool) {
        track?.isEnabled = !muted
    }

    func sendDtmf(_ tones: String) -> Bool {
        guard let dtmf = transceiver?.sender.dtmfSender, dtmf.canInsertDtmf else { return false }
        return dtmf.insertDtmf(tones, duration: 0.1, interToneGap: 0.07)
    }

    func quality(_ done: @escaping (CallQuality?) -> Void) {
        guard let pc = pc else { return done(nil) }
        pc.statistics { report in
            var jitter: Double?
            var lost = 0.0
            var received = 0.0
            var rtt: Double?
            var codecId: String?
            var codecs: [String: String] = [:]
            for (id, s) in report.statistics {
                let v = s.values
                func num(_ key: String) -> Double? { (v[key] as? NSNumber)?.doubleValue }
                switch s.type {
                case "inbound-rtp" where (v["kind"] as? String) == "audio":
                    jitter = num("jitter") ?? jitter
                    lost += num("packetsLost") ?? 0
                    received += num("packetsReceived") ?? 0
                    codecId = (v["codecId"] as? String) ?? codecId
                case "remote-inbound-rtp" where (v["kind"] as? String) == "audio":
                    if let r = num("roundTripTime") { rtt = r }
                case "candidate-pair" where (v["state"] as? String) == "succeeded":
                    if rtt == nil, let r = num("currentRoundTripTime") { rtt = r }
                case "codec":
                    if let mime = v["mimeType"] as? String { codecs[id] = mime.replacingOccurrences(of: "audio/", with: "") }
                default:
                    break
                }
            }
            let loss: Double? = received + lost > 0 ? max(0, lost) / (received + max(0, lost)) * 100 : nil
            done(CallQuality(jitter: jitter, packetLoss: loss, rtt: rtt, mos: CallQuality.mos(rtt: rtt, jitter: jitter, packetLoss: loss),
                             codec: codecId.flatMap { codecs[$0] }))
        }
    }

    func close() {
        lock.lock()
        guard !closed else { return lock.unlock() }
        closed = true
        let waiters = gatheringWaiters
        gatheringWaiters.removeAll()
        lock.unlock()
        track?.isEnabled = false
        pc?.close()
        for w in waiters { w() }
    }

    // MARK: LKRTCPeerConnectionDelegate

    func peerConnection(_ peerConnection: LKRTCPeerConnection, didChange stateChanged: LKRTCSignalingState) {}
    func peerConnection(_ peerConnection: LKRTCPeerConnection, didAdd stream: LKRTCMediaStream) {}
    func peerConnection(_ peerConnection: LKRTCPeerConnection, didRemove stream: LKRTCMediaStream) {}
    func peerConnectionShouldNegotiate(_ peerConnection: LKRTCPeerConnection) {}
    func peerConnection(_ peerConnection: LKRTCPeerConnection, didChange newState: LKRTCIceConnectionState) {}
    func peerConnection(_ peerConnection: LKRTCPeerConnection, didChange newState: LKRTCIceGatheringState) {
        guard newState == .complete else { return }
        lock.lock()
        let waiters = gatheringWaiters
        gatheringWaiters.removeAll()
        lock.unlock()
        for w in waiters { w() }
    }
    func peerConnection(_ peerConnection: LKRTCPeerConnection, didGenerate candidate: LKRTCIceCandidate) {}
    func peerConnection(_ peerConnection: LKRTCPeerConnection, didRemove candidates: [LKRTCIceCandidate]) {}
    func peerConnection(_ peerConnection: LKRTCPeerConnection, didOpen dataChannel: LKRTCDataChannel) {}
}
