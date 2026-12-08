#if canImport(Darwin)
import Foundation

/// `URLSessionWebSocketTask` behind `WebSocketTransport`. Not compiled on Linux; verified in CI.
public struct URLSessionWebSocketTransport: WebSocketTransport {
    public init() {}

    public func connect(url: URL, headers: [String: String]) async throws -> any WebSocketChannel {
        var request = URLRequest(url: url)
        for (k, v) in headers { request.setValue(v, forHTTPHeaderField: k) }
        let task = URLSession.shared.webSocketTask(with: request)
        let channel = URLSessionWebSocketChannel(task: task)
        task.resume()
        // A pong only comes back once the handshake succeeded; a failed handshake throws here.
        do { try await channel.ping() } catch {
            let status = (task.response as? HTTPURLResponse)?.statusCode
            if status == 401 {
                throw ServerError(status: 401, code: "unauthorized")
            }
            // The refusal's body cannot be read here: the code is unknown and the connection asks the server.
            if status == 403 { throw ServerError(status: 403, code: "unknown") }
            throw error
        }
        return channel
    }
}

final class URLSessionWebSocketChannel: WebSocketChannel, @unchecked Sendable {
    private let task: URLSessionWebSocketTask

    init(task: URLSessionWebSocketTask) { self.task = task }

    func send(_ text: String) async throws { try await task.send(.string(text)) }

    func receive() async throws -> String {
        try await withTaskCancellationHandler {
            switch try await task.receive() {
            case .string(let s): return s
            case .data(let d): return String(decoding: d, as: UTF8.self)
            @unknown default: throw URLError(.cannotParseResponse)
            }
        } onCancel: {
            task.cancel(with: .goingAway, reason: nil)
        }
    }

    func ping() async throws {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
                // The system can call the pong handler more than once (for example when the socket closes while a
                // ping is out); a second resume crashed the Mac app (0.4.12, 2026-12-08). Resume only the first time.
                let once = ResumeOnce(c)
                task.sendPing { error in once.resume(error) }
            }
        } onCancel: {
            task.cancel(with: .goingAway, reason: nil)
        }
    }

    func close(code: Int) async {
        task.cancel(with: URLSessionWebSocketTask.CloseCode(rawValue: code) ?? .goingAway, reason: nil)
    }

    var closeCode: Int? {
        let c = task.closeCode.rawValue
        return c == 0 ? nil : c
    }
}

/// Resumes a continuation at most once, whatever thread calls.
private final class ResumeOnce: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Void, Error>?
    init(_ c: CheckedContinuation<Void, Error>) { continuation = c }
    func resume(_ error: Error?) {
        let c = lock.withLock { () -> CheckedContinuation<Void, Error>? in
            defer { continuation = nil }
            return continuation
        }
        if let error { c?.resume(throwing: error) } else { c?.resume() }
    }
}
#endif
