#if os(iOS)
import AVFoundation
import CallKit
import Foundation
import PushKit
import UIKit
import VoiceKitCore

/// Calls through CallKit, and VoIP pushes that wake the app for incoming calls.
///
/// Create one at launch (in `application(_:didFinishLaunchingWithOptions:)`), right after the
/// phone, and keep it alive for the life of the app:
///
/// ```swift
/// let phone = Phone(configuration: config)
/// let callKit = VoiceKitCallKit(phone: phone, appName: "Example")
/// callKit.start()        // registers for VoIP pushes, sends the token to VoiceKit
/// phone.start()
/// ```
///
/// Every incoming call then shows the system call screen (also on the lock screen and when the
/// app was closed), and calls placed with `phone.call(...)` show in the system UI too. Answer,
/// decline, hold, mute and keypad presses in the system UI act on the VoiceKit call. Your
/// `PhoneDelegate` still gets every event, so your own call screen keeps working.
///
/// Your app needs the Voice over IP background mode and the Push Notifications capability, and
/// your VoiceKit account needs your Apple push key (Dashboard, Developers, Mobile push).
public final class VoiceKitCallKit: NSObject {
    /// How long a pushed call may take to arrive before the system call screen is taken down.
    public static let arrivalTimeout: TimeInterval = 20

    public let phone: Phone
    public let provider: CXProvider
    private let controller = CXCallController()
    private var registry: PKPushRegistry?
    private let appId: String
    private let sandbox: Bool

    private enum Wish { case none, answer, decline }

    /// One CallKit call. `call` is nil while a pushed call is still on its way.
    private final class Entry {
        let uuid: UUID
        var callId: String?
        var call: Call?
        var wish: Wish = .none
        var timeout: DispatchWorkItem?
        var ended = false
        var reportedConnected = false
        init(uuid: UUID, callId: String?, call: Call?) {
            self.uuid = uuid
            self.callId = callId
            self.call = call
        }
    }

    /// All state is confined to the main queue.
    private var entries: [Entry] = []

    /// Calls CallKit refused (Do Not Disturb, a blocked number, too many calls, or a simulator
    /// without CallKit), by VoiceKit call id. The call's push and its INVITE each come once, in
    /// either order: whichever comes second must not report the call to CallKit again.
    private var refused: Set<String> = []

    private func refuse(_ callId: String?) {
        guard let callId else { return }
        refused.insert(callId)
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.arrivalTimeout) { [weak self] in self?.refused.remove(callId) }
    }

    /// iOS ends the app if a VoIP push is not reported as a call, so a push that brings no call
    /// to show is reported and ended at once.
    private func reportAndEnd(completion: @escaping () -> Void) {
        let uuid = UUID()
        provider.reportNewIncomingCall(with: uuid, update: update(for: "", name: nil)) { [weak self] _ in
            self?.provider.reportCall(with: uuid, endedAt: nil, reason: .remoteEnded)
            completion()
        }
    }

    /// - Parameters:
    ///   - appName: shown by iOS in the call screen ("<app name> Audio").
    ///   - iconTemplate: a template image for the call screen's app button (40 by 40 points).
    ///   - sandbox: Apple's development push environment. Default: true in debug builds.
    ///     VoiceKit also switches by itself when Apple says the token belongs to the other one.
    public init(phone: Phone, appName: String? = nil, iconTemplate: UIImage? = nil, ringtoneSound: String? = nil, sandbox: Bool? = nil) {
        self.phone = phone
        let config: CXProviderConfiguration
        if #available(iOS 14.0, *) {
            config = CXProviderConfiguration()
        } else {
            config = CXProviderConfiguration(localizedName: appName ?? (Bundle.main.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String) ?? "Phone")
        }
        config.supportsVideo = false
        config.maximumCallGroups = 2
        config.maximumCallsPerCallGroup = 1
        config.supportedHandleTypes = [.phoneNumber, .generic]
        config.includesCallsInRecents = true
        if let iconTemplate { config.iconTemplateImageData = iconTemplate.pngData() }
        if let ringtoneSound { config.ringtoneSound = ringtoneSound }
        provider = CXProvider(configuration: config)
        appId = Bundle.main.bundleIdentifier ?? ""
        #if DEBUG
        self.sandbox = sandbox ?? true
        #else
        self.sandbox = sandbox ?? false
        #endif
        super.init()
        provider.setDelegate(self, queue: .main)
    }

    /// Registers for VoIP pushes and starts reporting calls to CallKit. CallKit now decides when
    /// call audio starts (`VoiceKitAudio.usesCallKit`).
    public func start() {
        VoiceKitAudio.usesCallKit = true
        phone.addObserver(self)
        let r = PKPushRegistry(queue: .main)
        r.delegate = self
        r.desiredPushTypes = [.voIP]
        registry = r
    }

    /// Sends PushKit's current VoIP token to VoiceKit again. Call it when the user signs back in
    /// after `removePushToken()` in the same app run: PushKit does not report an unchanged token
    /// again, so without it calls stop waking the app until it is relaunched.
    public func refreshPushToken() {
        guard let data = registry?.pushToken(for: .voIP) else { return }
        phone.setPushToken(PushRegistration(token: PushRegistration.hex(data), appId: appId, platform: .apns, sandbox: sandbox))
    }

    // MARK: Entries

    private func entry(_ uuid: UUID) -> Entry? { entries.first { $0.uuid == uuid } }
    private func entry(call: Call) -> Entry? { entries.first { $0.call === call } }
    private func entry(callId: String) -> Entry? { entries.first { $0.callId == callId } }

    private func update(for number: String, name: String?) -> CXCallUpdate {
        let u = CXCallUpdate()
        let digits = number.filter { "+0123456789".contains($0) }
        u.remoteHandle = CXHandle(type: !digits.isEmpty && digits.count == number.count ? .phoneNumber : .generic, value: number.isEmpty ? "Unknown" : number)
        u.localizedCallerName = (name?.isEmpty == false ? name : nil) ?? (number.isEmpty ? "Unknown caller" : number)
        u.hasVideo = false
        u.supportsDTMF = true
        u.supportsHolding = true
        u.supportsGrouping = false
        u.supportsUngrouping = false
        return u
    }

    private func finish(_ e: Entry, reason: CXCallEndedReason?) {
        entries.removeAll { $0 === e }
        e.timeout?.cancel()
        guard !e.ended else { return }
        e.ended = true
        if let reason { provider.reportCall(with: e.uuid, endedAt: nil, reason: reason) }
    }

    private func reportIncoming(_ e: Entry, number: String, name: String?, completion: (() -> Void)? = nil) {
        entries.append(e)
        provider.reportNewIncomingCall(with: e.uuid, update: update(for: number, name: name)) { [weak self] error in
            if let error, let self {
                // Do Not Disturb, a blocked number, or too many calls: decline it, once. If the
                // call is still on its way, decline it when it arrives, without a second report.
                self.phone.configuration.logger?("CallKit refused call \(e.callId ?? "?"): \(error)")
                e.ended = true
                e.timeout?.cancel()
                self.entries.removeAll { $0 === e }
                self.refuse(e.callId)
                e.call?.reject()
            }
            completion?()
        }
    }

    private func apply(_ wish: Wish, to call: Call) {
        switch wish {
        case .answer: call.answer()
        case .decline: call.reject()
        case .none: break
        }
    }

    // MARK: Pushes

    private func handlePush(_ payload: [AnyHashable: Any], completion: @escaping () -> Void) {
        // iOS ends the app if a VoIP push is not reported as a call, so every push becomes one.
        guard let m = PushMessage.parse(payload), m.isCall else {
            reportAndEnd(completion: completion)
            if let m = PushMessage.parse(payload), m.isCancel, let e = entry(callId: m.callId), e.call == nil {
                finish(e, reason: m.reason == "answered" ? .answeredElsewhere : .remoteEnded)
            }
            return
        }
        if refused.contains(m.callId) {
            // CallKit already refused this call when its INVITE came first.
            reportAndEnd(completion: completion)
            return
        }
        // Idle, failed or waiting out a reconnect backoff: connect now, or the caller gives up first.
        phone.reconnectNow()
        if let e = entry(callId: m.callId) {
            // The call got here before its push: CallKit already knows it. iOS still wants a
            // report, which fails harmlessly for a known call.
            provider.reportNewIncomingCall(with: e.uuid, update: update(for: m.from, name: m.name)) { _ in completion() }
            return
        }
        let e = Entry(uuid: UUID(), callId: m.callId, call: phone.activeCalls.first { $0.callId == m.callId })
        if e.call == nil {
            let t = DispatchWorkItem { [weak self, weak e] in
                guard let self, let e, e.call == nil else { return }
                self.phone.configuration.logger?("push: call \(m.callId) never arrived")
                self.finish(e, reason: .failed)
            }
            e.timeout = t
            DispatchQueue.main.asyncAfter(deadline: .now() + Self.arrivalTimeout, execute: t)
        }
        reportIncoming(e, number: m.from, name: m.name, completion: completion)
    }
}

// MARK: - PushKit

extension VoiceKitCallKit: PKPushRegistryDelegate {
    public func pushRegistry(_ registry: PKPushRegistry, didUpdate credentials: PKPushCredentials, for type: PKPushType) {
        guard type == .voIP else { return }
        phone.setPushToken(PushRegistration(token: PushRegistration.hex(credentials.token), appId: appId, platform: .apns, sandbox: sandbox))
    }

    public func pushRegistry(_ registry: PKPushRegistry, didInvalidatePushTokenFor type: PKPushType) {
        if type == .voIP { phone.removePushToken() }
    }

    public func pushRegistry(_ registry: PKPushRegistry, didReceiveIncomingPushWith payload: PKPushPayload, for type: PKPushType, completion: @escaping () -> Void) {
        guard type == .voIP else { return completion() }
        handlePush(payload.dictionaryPayload, completion: completion)
    }
}

// MARK: - Phone events

extension VoiceKitCallKit: PhoneDelegate {
    public func phone(_ phone: Phone, incomingCall call: Call) {
        if let id = call.callId, refused.contains(id) {
            // CallKit already refused this call when its push came first.
            call.reject()
            return
        }
        if let id = call.callId, let e = entry(callId: id), e.call == nil {
            e.call = call
            e.timeout?.cancel()
            if e.wish != .none { apply(e.wish, to: call) }
            return
        }
        if entry(call: call) != nil { return }
        reportIncoming(Entry(uuid: UUID(), callId: call.callId, call: call), number: call.number, name: call.name)
    }

    public func phone(_ phone: Phone, callChanged call: Call) {
        if let e = entry(call: call) {
            if call.direction == .outbound {
                switch call.currentStatus {
                case .connecting: provider.reportOutgoingCall(with: e.uuid, startedConnectingAt: nil)
                case .talking where !e.reportedConnected:
                    e.reportedConnected = true
                    provider.reportOutgoingCall(with: e.uuid, connectedAt: nil)
                default: break
                }
            }
            if call.callId != nil, e.callId == nil { e.callId = call.callId }
            return
        }
        // A call the app placed with phone.call(...): tell CallKit, so iOS starts call audio.
        guard call.direction == .outbound, call.currentStatus != .ended else { return }
        let e = Entry(uuid: UUID(), callId: call.callId, call: call)
        entries.append(e)
        let action = CXStartCallAction(call: e.uuid, handle: CXHandle(type: .generic, value: call.number))
        controller.request(CXTransaction(action: action)) { [weak self] error in
            if let error {
                self?.phone.configuration.logger?("CallKit refused the outgoing call: \(error)")
            }
        }
    }

    public func phone(_ phone: Phone, callEnded call: Call, info: CallEndInfo) {
        guard let e = entry(call: call) else { return }
        let reason: CXCallEndedReason
        switch info.originator {
        case .local: reason = .remoteEnded // Ended by this app, not through CallKit.
        case .remote: reason = call.direction == .inbound && info.duration == 0 ? .unanswered : .remoteEnded
        case .system: reason = .failed
        }
        finish(e, reason: reason)
    }
}

// MARK: - CallKit actions

extension VoiceKitCallKit: CXProviderDelegate {
    public func providerDidReset(_ provider: CXProvider) {
        for e in entries { e.call?.hangup() }
        entries.removeAll()
    }

    public func provider(_ provider: CXProvider, perform action: CXStartCallAction) {
        if let e = entry(action.callUUID) {
            provider.reportCall(with: e.uuid, updated: update(for: e.call?.number ?? "", name: e.call?.name))
        }
        VoiceKitAudio.prepareForCall()
        action.fulfill()
    }

    public func provider(_ provider: CXProvider, perform action: CXAnswerCallAction) {
        guard let e = entry(action.callUUID) else { return action.fail() }
        VoiceKitAudio.prepareForCall()
        if let call = e.call { call.answer() } else { e.wish = .answer }
        action.fulfill()
    }

    public func provider(_ provider: CXProvider, perform action: CXEndCallAction) {
        guard let e = entry(action.callUUID) else { return action.fulfill() }
        e.ended = true
        e.timeout?.cancel()
        entries.removeAll { $0 === e }
        if let call = e.call {
            if call.direction == .inbound && call.currentStatus == .ringing { call.reject() } else { call.hangup() }
        } else {
            // Not here yet: decline it when it arrives.
            let late = Entry(uuid: e.uuid, callId: e.callId, call: nil)
            late.wish = .decline
            late.ended = true
            entries.append(late)
            DispatchQueue.main.asyncAfter(deadline: .now() + Self.arrivalTimeout) { [weak self] in self?.entries.removeAll { $0 === late } }
        }
        action.fulfill()
    }

    public func provider(_ provider: CXProvider, perform action: CXSetHeldCallAction) {
        entry(action.callUUID)?.call?.setOnHold(action.isOnHold)
        action.fulfill()
    }

    public func provider(_ provider: CXProvider, perform action: CXSetMutedCallAction) {
        entry(action.callUUID)?.call?.setMuted(action.isMuted)
        action.fulfill()
    }

    public func provider(_ provider: CXProvider, perform action: CXPlayDTMFCallAction) {
        entry(action.callUUID)?.call?.sendDTMF(action.digits)
        action.fulfill()
    }

    public func provider(_ provider: CXProvider, didActivate audioSession: AVAudioSession) {
        VoiceKitAudio.didActivate(audioSession)
    }

    public func provider(_ provider: CXProvider, didDeactivate audioSession: AVAudioSession) {
        VoiceKitAudio.didDeactivate(audioSession)
    }
}
#endif
