//
//  LocalHTTPServer.swift
//  Beam
//
//  An HTTP/1.1 server on 127.0.0.1 for tests that need what a mock session can't do,
//  such as a connection dropped in the middle of a response. Built on Network.framework.
//

import Foundation
import Network
import Synchronization

/// An HTTP server on 127.0.0.1. `script` runs for each request, with its index.
final class LocalHTTPServer: Sendable {
    typealias Script = @Sendable (_ exchange: HTTPExchange, _ index: Int) async -> Void

    private let listener: NWListener
    private let received: Received
    /// `http://127.0.0.1:<port>`, for an `@API` host.
    let host: String

    init(script: @escaping Script) async throws {
        // Network.framework delivers its callbacks on a dispatch queue.
        let queue = DispatchQueue(label: "LocalHTTPServer")
        let listener = try NWListener(using: .tcp, on: .any)
        let received = Received()
        listener.newConnectionHandler = { connection in
            connection.start(queue: queue)
            HTTPExchange.readHead(of: connection, buffer: Data()) { head in
                let exchange = HTTPExchange(connection, head: head)
                let index = received.requests.withLock { $0.append(exchange.request); return $0.count - 1 }
                Task { await script(exchange, index) }
            }
        }

        let port: NWEndpoint.Port = try await withCheckedThrowingContinuation { continuation in
            let resumed = Mutex(false)
            listener.stateUpdateHandler = { state in
                let result: Result<NWEndpoint.Port, any Error>? = switch state {
                case .ready: listener.port.map { .success($0) }
                case .failed(let error): .failure(error)
                default: nil
                }
                guard let result, !resumed.withLock({ defer { $0 = true }; return $0 }) else { return }
                continuation.resume(with: result)
            }
            listener.start(queue: queue)
        }
        self.listener = listener
        self.received = received
        host = "http://127.0.0.1:\(port.rawValue)"
    }

    /// The requests received, in order.
    var requests: [HTTPExchange.Request] { received.requests.withLock { $0 } }

    func stop() {
        listener.cancel()
    }
}

/// Shared with the listener's handler, which can't capture a `Mutex`.
private final class Received: Sendable {
    let requests = Mutex<[HTTPExchange.Request]>([])
}

/// One request and the connection to answer it on.
final class HTTPExchange: Sendable {
    struct Request: Sendable {
        let method: String
        let path: String
        /// Lowercased names.
        let headers: [String: String]
    }

    let request: Request
    private let connection: NWConnection

    fileprivate init(_ connection: NWConnection, head: String) {
        self.connection = connection
        let lines = head.components(separatedBy: "\r\n")
        let start = lines.first?.split(separator: " ") ?? []
        var headers: [String: String] = [:]
        for line in lines.dropFirst() {
            guard let colon = line.firstIndex(of: ":") else { continue }
            headers[line[..<colon].lowercased()] = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
        }
        request = Request(
            method: start.first.map(String.init) ?? "",
            path: start.dropFirst().first.map(String.init) ?? "",
            headers: headers
        )
    }

    /// Starts a chunked response, so the client can tell a finished body from a dropped one.
    func startChunked(status: Int = 200, contentType: String = "text/event-stream") {
        write("HTTP/1.1 \(status) OK\r\nContent-Type: \(contentType)\r\nTransfer-Encoding: chunked\r\nCache-Control: no-cache\r\n\r\n")
    }

    func sendChunk(_ text: String) {
        write(String(Data(text.utf8).count, radix: 16) + "\r\n" + text + "\r\n")
    }

    /// Ends the body: the client sees the stream finish normally.
    func finishChunked() {
        write("0\r\n\r\n")
    }

    /// A complete response without a body.
    func respond(status: Int, reason: String) {
        write("HTTP/1.1 \(status) \(reason)\r\nContent-Length: 0\r\nConnection: close\r\n\r\n")
    }

    /// Drops the TCP connection, as a lost network does.
    func drop() {
        connection.forceCancel()
    }

    private func write(_ text: String) {
        connection.send(content: Data(text.utf8), completion: .idempotent)
    }

    fileprivate static func readHead(of connection: NWConnection, buffer: Data, then handle: @escaping @Sendable (String) -> Void) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { data, _, isComplete, error in
            var buffer = buffer
            if let data { buffer.append(data) }
            if let end = buffer.range(of: Data("\r\n\r\n".utf8)) {
                handle(String(decoding: buffer[..<end.lowerBound], as: UTF8.self))
            } else if error == nil, !isComplete {
                readHead(of: connection, buffer: buffer, then: handle)
            }
        }
    }
}
