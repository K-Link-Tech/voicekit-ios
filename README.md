# VoiceKit for iOS

```swift
import VoiceKit

var config = Phone.Configuration(tokenProvider: {
    // Ask YOUR backend, which calls POST /v1/tenants/{tenant}/agents/{user}/sdk-token
    // with its VoiceKit API key, and return the JSON as is.
    let (data, _) = try await URLSession.shared.data(for: myTokenRequest)
    return try SdkToken.decode(data)
})
let phone = Phone(configuration: config)
phone.delegate = self   // PhoneDelegate: registration, incoming calls, call changes
phone.start()

let call = try phone.call("+14155550123")   // or "1002", or "*43" for the echo test
call.mute(); call.hold(); call.unhold(); call.sendDTMF("1#")
call.blindTransfer(to: "1003")
call.hangup()
```

Incoming: `phone(_:incomingCall:)` gives a `Call`; call `answer()` or `reject()`.

Products:
- `VoiceKit`: the SDK (WebRTC audio, iOS audio session helpers in `VoiceKitAudio`).
- `VoiceKitCore`: signalling only, with a pluggable `MediaEngine` (used by the tests).

Add `NSMicrophoneUsageDescription` to your Info.plist and call
`VoiceKitAudio.requestMicrophone` before the first call.

## Develop

```sh
swift test                      # SIP, registration and call-flow tests (fake edge)
xcodebuild -scheme VoiceKit -destination 'generic/platform=iOS' build
cd Examples/LiveCheck && swift run LiveCheck /path/to/token.json   # real edge, echo test *43
```
