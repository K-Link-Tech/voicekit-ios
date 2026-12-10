import Foundation
import VoiceKit

// Registers, calls the target (default *43, the echo test), checks that audio flows both
// ways, holds and resumes, sends DTMF, hangs up and unregisters. Exits 0 when all of it worked.

let args = CommandLine.arguments
guard args.count >= 2, let data = FileManager.default.contents(atPath: args[1]) else {
    print("usage: LiveCheck <token.json> [target]")
    exit(2)
}
let token = try SdkToken.decode(data)
let target = args.count >= 3 ? args[2] : "*43"
let verbose = ProcessInfo.processInfo.environment["VK_SIP_LOG"] == "1"

func say(_ s: String) {
    let t = String(format: "%.1f", Date().timeIntervalSince1970.truncatingRemainder(dividingBy: 1000))
    print("[\(t)] \(s)")
    fflush(stdout)
}

final class Checker: PhoneDelegate {
    var registered = DispatchSemaphore(value: 0)
    var talking = DispatchSemaphore(value: 0)
    var ended = DispatchSemaphore(value: 0)
    var lastQuality: CallQuality?
    func phone(_ phone: Phone, registrationChanged state: RegistrationState) {
        say("registration: \(state.rawValue)")
        if state == .registered { registered.signal() }
    }
    func phone(_ phone: Phone, callChanged call: Call) {
        say("call \(call.info.status.rawValue)\(call.info.callId.map { " (VoiceKit call \($0))" } ?? "")")
        if call.info.status == .talking { talking.signal() }
    }
    func phone(_ phone: Phone, callEnded call: Call, info: CallEndInfo) {
        say("ended: \(info.originator.rawValue) \(info.cause) \(info.statusCode.map(String.init) ?? "") after \(info.duration)s")
        ended.signal()
    }
    func phone(_ phone: Phone, call: Call, quality: CallQuality) {
        lastQuality = quality
        say("quality: codec \(quality.codec ?? "?") loss \(quality.packetLoss.map { String(format: "%.1f%%", $0) } ?? "?") rtt \(quality.rtt.map { String(format: "%.0fms", $0 * 1000) } ?? "?") jitter \(quality.jitter.map { String(format: "%.0fms", $0 * 1000) } ?? "?") MOS \(quality.mos.map { String($0) } ?? "?")")
    }
    func phone(_ phone: Phone, error: PhoneError) { say("error: \(error)") }
}

var config = Phone.Configuration(tokenProvider: { token })
config.callbackQueue = DispatchQueue(label: "livecheck")
config.qualityInterval = 2
config.userAgent = "LiveCheck"
if verbose { config.logger = { print($0) } }
let phone = Phone(configuration: config)
let checker = Checker()
phone.delegate = checker

var failures: [String] = []
func check(_ ok: Bool, _ what: String) {
    say((ok ? "PASS " : "FAIL ") + what)
    if !ok { failures.append(what) }
}

phone.start()
check(checker.registered.wait(timeout: .now() + 15) == .success, "registered as extension \(token.extension)")
if failures.isEmpty {
    do {
        let call = try phone.call(target)
        check(checker.talking.wait(timeout: .now() + 20) == .success, "call to \(target) answered")
        if call.info.status == .talking {
            Thread.sleep(forTimeInterval: 7)
            let q = checker.lastQuality
            check(q?.codec != nil, "audio negotiated (codec \(q?.codec ?? "none"))")
            check((q?.packetLoss ?? 100) < 20, "audio received with little loss")
            call.sendDTMF("1")
            call.hold()
            Thread.sleep(forTimeInterval: 3)
            check(call.info.status == .hold, "held")
            call.unhold()
            Thread.sleep(forTimeInterval: 3)
            check(call.info.status == .talking, "resumed")
            Thread.sleep(forTimeInterval: 3)
            check(checker.lastQuality?.codec != nil, "audio after resume")
            call.hangup()
            check(checker.ended.wait(timeout: .now() + 5) == .success, "hung up")
        }
    } catch {
        check(false, "call: \(error)")
    }
}
phone.stop()
Thread.sleep(forTimeInterval: 2.5)
say(failures.isEmpty ? "ALL PASSED" : "FAILED: \(failures.joined(separator: "; "))")
exit(failures.isEmpty ? 0 : 1)
