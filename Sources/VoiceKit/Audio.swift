import Foundation
import LiveKitWebRTC
import VoiceKitCore
#if os(iOS)
import AVFoundation
#endif

public extension Phone {
    /// A phone with WebRTC audio, the usual choice.
    convenience init(configuration: Configuration, iceServers: [IceServer] = []) {
        #if os(iOS)
        VoiceKitAudio.configure()
        #endif
        self.init(configuration: configuration, media: WebRTCMediaEngine(iceServers: iceServers))
    }
}

/// The app's audio session during calls.
///
/// Without CallKit, WebRTC turns the audio session on and off by itself. With CallKit, set
/// `usesCallKit = true` once at launch and forward CallKit's audio activation to
/// `didActivate(_:)` and `didDeactivate(_:)`: iOS then decides when call audio may start.
public enum VoiceKitAudio {
    #if os(iOS)
    /// Configures the audio session for voice calls (play and record, voice chat mode,
    /// Bluetooth headsets allowed). Called for you by `Phone(configuration:)`; safe to call again.
    public static func configure() {
        let config = LKRTCAudioSessionConfiguration.webRTC()
        config.category = AVAudioSession.Category.playAndRecord.rawValue
        config.mode = AVAudioSession.Mode.voiceChat.rawValue
        config.categoryOptions = [.allowBluetoothHFP, .allowBluetoothA2DP]
        LKRTCAudioSessionConfiguration.setWebRTC(config)
    }

    /// Sets the audio session's category and mode for a call, without turning it on. Call it
    /// before fulfilling CallKit's start or answer action (`VoiceKitCallKit` does): CallKit only
    /// activates the session, and calls `didActivate`, when it is already set up for voice.
    /// Without it, the first call answered after the app starts has no audio either way.
    public static func prepareForCall() {
        if LKRTCAudioSessionConfiguration.webRTC().category != AVAudioSession.Category.playAndRecord.rawValue {
            configure()
        }
        let session = LKRTCAudioSession.sharedInstance()
        session.lockForConfiguration()
        defer { session.unlockForConfiguration() }
        try? session.setConfiguration(LKRTCAudioSessionConfiguration.webRTC())
    }

    /// Set to true when CallKit manages the audio session.
    public static var usesCallKit: Bool {
        get { LKRTCAudioSession.sharedInstance().useManualAudio }
        set {
            let session = LKRTCAudioSession.sharedInstance()
            session.useManualAudio = newValue
            if newValue { session.isAudioEnabled = false }
        }
    }

    /// Forward from `CXProviderDelegate.provider(_:didActivate:)`.
    public static func didActivate(_ audioSession: AVAudioSession) {
        let session = LKRTCAudioSession.sharedInstance()
        session.audioSessionDidActivate(audioSession)
        session.isAudioEnabled = true
    }

    /// Forward from `CXProviderDelegate.provider(_:didDeactivate:)`.
    public static func didDeactivate(_ audioSession: AVAudioSession) {
        let session = LKRTCAudioSession.sharedInstance()
        session.isAudioEnabled = false
        session.audioSessionDidDeactivate(audioSession)
    }

    /// Plays call audio on the loudspeaker (true) or the receiver / headset (false).
    public static func setSpeaker(_ on: Bool) throws {
        let session = LKRTCAudioSession.sharedInstance()
        session.lockForConfiguration()
        defer { session.unlockForConfiguration() }
        try session.overrideOutputAudioPort(on ? .speaker : .none)
    }

    /// Whether call audio plays on the loudspeaker now.
    public static var isSpeakerOn: Bool {
        AVAudioSession.sharedInstance().currentRoute.outputs.contains { $0.portType == .builtInSpeaker }
    }

    /// Asks for microphone access (needed before the first call). Calls back on the main queue.
    public static func requestMicrophone(_ done: @escaping (Bool) -> Void) {
        let finish: (Bool) -> Void = { granted in DispatchQueue.main.async { done(granted) } }
        if #available(iOS 17.0, *) {
            AVAudioApplication.requestRecordPermission(completionHandler: finish)
        } else {
            AVAudioSession.sharedInstance().requestRecordPermission(finish)
        }
    }

    /// Microphone access as iOS reports it: granted, denied or not asked yet (nil).
    public static var microphoneGranted: Bool? {
        if #available(iOS 17.0, *) {
            switch AVAudioApplication.shared.recordPermission {
            case .granted: return true
            case .denied: return false
            default: return nil
            }
        }
        switch AVAudioSession.sharedInstance().recordPermission {
        case .granted: return true
        case .denied: return false
        default: return nil
        }
    }
    #endif
}
