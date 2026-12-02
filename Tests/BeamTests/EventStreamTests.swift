//
//  EventStreamTests.swift
//  Beam
//
//  Server-Sent Events with reconnection (WHATWG HTML §9.2): what reaches the server
//  on each connection, when Beam reconnects, and when it stops.
//

import Foundation
import Synchronization
import Testing
@testable import Beam

@API(host: "https://events.example.com")
protocol EventsAPI {
    @Get("/feed", task: .bytes, retry: .linear(delay: .zero, maxAttempts: 2))
    func feed() async throws(APIError<Void>) -> EventStream<ChatChunk>

    @Get("/raw", task: .bytes)
    func raw() async throws(APIError<Void>) -> EventStream<SSEvent>

    @Post("/chat", task: .bytes, retry: .linear(delay: .zero, maxAttempts: 2))
    func chat(body request: ChatStreamRequest) async throws(APIError<Void>) -> EventStream<ChatChunk>
}

/// The host of ``LocalEventsAPI``: the port of the server each test starts.
private enum LocalHost {
    static let value = Mutex("http://127.0.0.1:9")
    static var current: String { value.withLock { $0 } }
}

@API(host: LocalHost.current)
protocol LocalEventsAPI {
    @Get("/feed", task: .bytes, retry: .linear(delay: .zero, maxAttempts: 2))
    func feed() async throws(APIError<Void>) -> EventStream<ChatChunk>

    @Post("/chat", task: .bytes, retry: .linear(delay: .zero, maxAttempts: 2))
    func chat(body request: ChatStreamRequest) async throws(APIError<Void>) -> EventStream<ChatChunk>
}

@Suite(.serialized)
struct EventStreamTests {
    /// Answers each request with the next of `bodies` (the last one repeats), recording the requests.
    private final class Server: Sendable {
        struct Answer: Sendable {
            let body: String
            var status = 200
            var contentType = "text/event-stream"
        }

        private let answers: [Answer]
        private let storage = Mutex<[(request: URLRequest, at: ContinuousClock.Instant)]>([])

        init(_ answers: [Answer]) { self.answers = answers }

        var requests: [URLRequest] { storage.withLock { $0.map(\.request) } }
        var times: [ContinuousClock.Instant] { storage.withLock { $0.map(\.at) } }

        func session() -> MockSession {
            MockSession({ [self] (request) throws(URLError) in
                let index = storage.withLock { $0.append((request, .now)); return $0.count - 1 }
                let answer = answers[min(index, answers.count - 1)]
                let response = HTTPURLResponse(url: request.url!, statusCode: answer.status, httpVersion: nil, headerFields: ["Content-Type": answer.contentType])!
                return (Data(answer.body.utf8), response)
            })
        }
    }

    private static let noContent = Server.Answer(body: "", status: 204)

    private func collect<Element>(_ stream: EventStream<Element>) async throws(APIError<Void>) -> [Element] {
        var elements: [Element] = []
        for try await element in stream { elements.append(element) }
        return elements
    }

    // MARK: - Reading

    @Test
    func eachEventIsDecodedAsTheRouteDeclares() async throws {
        let server = Server([.init(body: """
            event: message
            data: {"delta":"Ho"}

            : a comment, ignored

            data: {"delta":"la"}
            id: 2


            data: {"delta":"!"}
            """)])
        // The last event has no blank line after it: an event cut by the end of the stream is discarded.
        let stream = try await EventsAPIClient(session: server.session()).chat(body: ChatStreamRequest(prompt: "hola"))
        #expect(try await collect(stream) == [ChatChunk(delta: "Ho"), ChatChunk(delta: "la")])
    }

    /// Like a WebSocket message: one bad event doesn't end a stream meant to last.
    @Test
    func anUndecodableEventIsSkipped() async throws {
        let server = Server([.init(body: "data: not json\n\ndata: {\"delta\":\"a\"}\n\n")])
        let stream = try await EventsAPIClient(session: server.session()).chat(body: ChatStreamRequest(prompt: "hola"))
        #expect(try await collect(stream) == [ChatChunk(delta: "a")])
    }

    @Test
    func anSSEventStreamGivesTheEventsUndecoded() async throws {
        let server = Server([.init(body: "event: delta\ndata: content\nid: 5\nretry: 100\n\n"), Self.noContent])
        let stream = try await EventsAPIClient(session: server.session()).raw()
        #expect(try await collect(stream) == [SSEvent(event: "delta", data: "content", id: "5", retry: .milliseconds(100))])
    }

    // MARK: - What the server receives

    /// The spec's request: `Accept: text/event-stream`, and `Last-Event-ID` once there is one.
    @Test
    func reconnectsWithTheLastEventID() async throws {
        let server = Server([.init(body: "id: 1\ndata: {\"delta\":\"a\"}\n\n"), Self.noContent])
        let stream = try await EventsAPIClient(session: server.session()).feed()

        #expect(try await collect(stream) == [ChatChunk(delta: "a")])
        let requests = server.requests
        #expect(requests.count == 2)
        #expect(requests.allSatisfy { $0.value(forHTTPHeaderField: "Accept") == "text/event-stream" })
        #expect(requests[0].value(forHTTPHeaderField: "Last-Event-ID") == nil)
        #expect(requests[1].value(forHTTPHeaderField: "Last-Event-ID") == "1")
    }

    @Test
    func waitsTheServersRetryBeforeReconnecting() async throws {
        let retry = Duration.milliseconds(300)
        let server = Server([.init(body: "retry: 300\ndata: {\"delta\":\"a\"}\n\n"), Self.noContent])
        let stream = try await EventsAPIClient(session: server.session()).feed()
        _ = try await collect(stream)

        let times = server.times
        #expect(times.count == 2)
        #expect(times[1] - times[0] >= retry)
    }

    // MARK: - When it stops

    @Test
    func aNoContentAnswerEndsTheStream() async throws {
        let server = Server([Self.noContent])
        let stream = try await EventsAPIClient(session: server.session()).feed()
        #expect(try await collect(stream).isEmpty)
        #expect(server.requests.count == 1)
    }

    @Test
    func anotherContentTypeFailsWithoutReconnecting() async {
        let server = Server([.init(body: "{}", contentType: "application/json")])
        do {
            _ = try await EventsAPIClient(session: server.session()).feed()
            Issue.record("Expected a type mismatch")
        } catch {
            #expect(error == .typeMismatch)
        }
        #expect(server.requests.count == 1)
    }

    /// Reopening a POST would send it again.
    @Test
    func aPostIsNotSentAgainWhenItsStreamEnds() async throws {
        let server = Server([.init(body: "data: {\"delta\":\"a\"}\n\n")])
        let stream = try await EventsAPIClient(session: server.session()).chat(body: ChatStreamRequest(prompt: "hola"))
        #expect(try await collect(stream) == [ChatChunk(delta: "a")])
        #expect(server.requests.count == 1)
    }

    /// A server that keeps closing without sending anything spends the route's retries.
    @Test
    func givesUpWhenNoEventArrives() async throws {
        let server = Server([.init(body: ": nothing yet\n\n")])
        let stream = try await EventsAPIClient(session: server.session()).feed()
        #expect(try await collect(stream).isEmpty)
        // The first connection and the route's 2 retries.
        #expect(server.requests.count == 3)
    }

    @Test
    func cancellingStopsReconnecting() async throws {
        let retry = Duration.milliseconds(300)
        let server = Server([.init(body: "retry: 300\ndata: {\"delta\":\"a\"}\n\n")])
        let stream = try await EventsAPIClient(session: server.session()).feed()

        var received: [ChatChunk] = []
        for try await chunk in stream {
            received.append(chunk)
            await stream.cancel()
        }
        try await Task.sleep(for: retry * 2)

        #expect(received == [ChatChunk(delta: "a")])
        #expect(server.requests.count == 1)
    }

    // MARK: - Dropped connections (local server)

    @Test
    func aDroppedGetReconnectsWithTheLastEventID() async throws {
        let server = try await LocalHTTPServer { exchange, index in
            if index == 0 {
                exchange.startChunked()
                exchange.sendChunk("id: 7\ndata: {\"delta\":\"a\"}\n\n")
                try? await Task.sleep(for: .milliseconds(100))
                exchange.drop()
            } else {
                exchange.respond(status: 204, reason: "No Content")
            }
        }
        defer { server.stop() }
        LocalHost.value.withLock { $0 = server.host }

        let stream = try await LocalEventsAPIClient().feed()
        #expect(try await collect(stream) == [ChatChunk(delta: "a")])
        let requests = server.requests
        #expect(requests.count == 2)
        #expect(requests.last?.headers["last-event-id"] == "7")
    }

    /// The server may have started the work: a dropped POST fails instead of being sent again.
    @Test
    func aDroppedPostFailsWithoutBeingSentAgain() async throws {
        let server = try await LocalHTTPServer { exchange, _ in
            exchange.startChunked()
            exchange.sendChunk("data: {\"delta\":\"a\"}\n\n")
            try? await Task.sleep(for: .milliseconds(100))
            exchange.drop()
        }
        defer { server.stop() }
        LocalHost.value.withLock { $0 = server.host }

        let stream = try await LocalEventsAPIClient().chat(body: ChatStreamRequest(prompt: "hola"))
        var received: [ChatChunk] = []
        do {
            for try await chunk in stream { received.append(chunk) }
            Issue.record("Expected the drop's error")
        } catch {
            #expect(error != .cancelled)
        }
        #expect(received == [ChatChunk(delta: "a")])
        #expect(server.requests.count == 1)
    }

    // MARK: - Mocks

    @Test
    func anEventStreamRouteIsMockable() async throws {
        var api = EventsAPIClient()
        api.onFeed = { .mock([ChatChunk(delta: "a"), ChatChunk(delta: "b")]) }
        #expect(try await collect(try await api.feed()) == [ChatChunk(delta: "a"), ChatChunk(delta: "b")])
    }
}
