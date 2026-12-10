import Foundation

/// Carries SIP text to and from the edge. Callbacks run on the queue given to `start`.
public protocol SipTransport: AnyObject {
    var onOpen: (() -> Void)? { get set }
    var onClose: ((Error?) -> Void)? { get set }
    var onMessage: ((String) -> Void)? { get set }
    func connect(url: URL, queue: DispatchQueue)
    func send(_ text: String)
    func close()
}

/// SIP over secure WebSocket (RFC 7118), subprotocol `sip`, with a WebSocket ping every
/// 20 seconds so NAT and proxies keep the connection open.
public final class WebSocketTransport: NSObject, SipTransport, URLSessionWebSocketDelegate {
    public var onOpen: (() -> Void)?
    public var onClose: ((Error?) -> Void)?
    public var onMessage: ((String) -> Void)?

    private var session: URLSession?
    private var task: URLSessionWebSocketTask?
    private var queue = DispatchQueue(label: "cloud.voicekit.ws")
    private var pingTimer: DispatchSourceTimer?
    private var closed = false
    private let pingInterval: TimeInterval

    public init(pingInterval: TimeInterval = 20) {
        self.pingInterval = pingInterval
    }

    public func connect(url: URL, queue: DispatchQueue) {
        self.queue = queue
        closed = false
        let delegateQueue = OperationQueue()
        delegateQueue.underlyingQueue = queue
        delegateQueue.maxConcurrentOperationCount = 1
        let session = URLSession(configuration: .default, delegate: self, delegateQueue: delegateQueue)
        self.session = session
        var request = URLRequest(url: url)
        request.timeoutInterval = 15
        request.setValue("sip", forHTTPHeaderField: "Sec-WebSocket-Protocol")
        let task = session.webSocketTask(with: request)
        self.task = task
        task.resume()
        receive(task)
    }

    public func send(_ text: String) {
        guard let task = task, !closed else { return }
        task.send(.string(text)) { [weak self] error in
            guard let self = self, let error = error else { return }
            self.queue.async { self.fail(task, error) }
        }
    }

    public func close() {
        guard !closed else { return }
        closed = true
        pingTimer?.cancel()
        pingTimer = nil
        task?.cancel(with: .normalClosure, reason: nil)
        task = nil
        session?.invalidateAndCancel()
        session = nil
    }

    private func receive(_ task: URLSessionWebSocketTask) {
        task.receive { [weak self] result in
            guard let self = self else { return }
            self.queue.async {
                guard task === self.task, !self.closed else { return }
                switch result {
                case let .success(message):
                    switch message {
                    case let .string(text): self.onMessage?(text)
                    case let .data(data): self.onMessage?(String(decoding: data, as: UTF8.self))
                    @unknown default: break
                    }
                    self.receive(task)
                case let .failure(error):
                    self.fail(task, error)
                }
            }
        }
    }

    private func fail(_ task: URLSessionWebSocketTask, _ error: Error?) {
        guard task === self.task, !closed else { return }
        close()
        onClose?(error)
    }

    private func startPings(_ task: URLSessionWebSocketTask) {
        pingTimer?.cancel()
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + pingInterval, repeating: pingInterval)
        timer.setEventHandler { [weak self, weak task] in
            guard let self = self, let task = task, task === self.task else { return }
            task.sendPing { error in
                if let error = error { self.queue.async { self.fail(task, error) } }
            }
        }
        timer.resume()
        pingTimer = timer
    }

    // MARK: URLSessionWebSocketDelegate (called on `queue`)

    public func urlSession(_ session: URLSession, webSocketTask: URLSessionWebSocketTask, didOpenWithProtocol protocol: String?) {
        guard webSocketTask === task, !closed else { return }
        startPings(webSocketTask)
        onOpen?()
    }

    public func urlSession(_ session: URLSession, webSocketTask: URLSessionWebSocketTask,
                           didCloseWith closeCode: URLSessionWebSocketTask.CloseCode, reason: Data?) {
        fail(webSocketTask, nil)
    }

    public func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard let ws = task as? URLSessionWebSocketTask else { return }
        fail(ws, error)
    }
}
