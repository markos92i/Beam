//
//  ByteStreamTests.swift
//  Beam
//
//  Tests for ByteStream (task: .bytes), SSE parser, and JSON Lines parser.
//

import Foundation
import Testing
@testable import Beam

// MARK: - Test Models

struct ChatChunk: Codable, Sendable, Equatable {
    let delta: String
}

struct FeedEvent: Codable, Sendable, Equatable {
    let id: Int
    let message: String
}

// MARK: - Test Helpers

/// A stream whose body is `text`, each of its lines ended, then ending with `failure` when given.
func mockStream<Element: Decodable & Sendable>(_ text: String, failingWith failure: APIError<Void>? = nil) -> ByteStream<Element> {
    .mock(Data((text + "\n").utf8), failure: failure)
}

// MARK: - SSE Parser Unit Tests

@Suite("SSE Parser")
struct SSEParserTests {

    @Test("Parses single SSE event")
    func parseSingleEvent() {
        var buffer = SSEBuffer()

        #expect(buffer.feed(line: "event: message") == nil)
        #expect(buffer.feed(line: "data: {\"delta\":\"hello\"}") == nil)

        let event = buffer.feed(line: "")
        #expect(event != nil)
        #expect(event?.event == "message")
        #expect(event?.data == "{\"delta\":\"hello\"}")
    }

    @Test("Parses multi-line data field")
    func parseMultiLineData() {
        var buffer = SSEBuffer()

        _ = buffer.feed(line: "data: line1")
        _ = buffer.feed(line: "data: line2")
        _ = buffer.feed(line: "data: line3")

        let event = buffer.feed(line: "")
        #expect(event?.data == "line1\nline2\nline3")
    }

    @Test("Ignores comment lines")
    func ignoreComments() {
        var buffer = SSEBuffer()

        #expect(buffer.feed(line: ": this is a comment") == nil)
        _ = buffer.feed(line: "data: actual")
        let event = buffer.feed(line: "")
        #expect(event?.data == "actual")
    }

    @Test("Parses id and retry fields")
    func parseIdAndRetry() {
        var buffer = SSEBuffer()

        _ = buffer.feed(line: "id: 42")
        _ = buffer.feed(line: "retry: 3000")
        _ = buffer.feed(line: "data: payload")

        let event = buffer.feed(line: "")
        #expect(event?.id == "42")
        #expect(event?.retry == .seconds(3))
        #expect(event?.data == "payload")
    }

    @Test("Default event type is message")
    func defaultEventType() {
        var buffer = SSEBuffer()

        _ = buffer.feed(line: "data: test")
        let event = buffer.feed(line: "")
        #expect(event?.event == "message")
    }

    @Test("Skips empty data events")
    func skipEmptyData() {
        var buffer = SSEBuffer()

        let event = buffer.feed(line: "")
        #expect(event == nil)
    }

    @Test("Strips leading space from value")
    func stripLeadingSpace() {
        var buffer = SSEBuffer()

        _ = buffer.feed(line: "data:  two spaces")
        let event = buffer.feed(line: "")
        // Only first space is stripped per spec
        #expect(event?.data == " two spaces")
    }

    @Test("Handles field with no value")
    func fieldNoValue() {
        var buffer = SSEBuffer()

        _ = buffer.feed(line: "data")
        // Its data is empty, so it isn't dispatched (WHATWG: "If the data buffer is an empty string… return").
        #expect(buffer.feed(line: "") == nil)

        _ = buffer.feed(line: "data")
        _ = buffer.feed(line: "data")
        #expect(buffer.feed(line: "")?.data == "\n")
    }

    @Test("The last event ID is kept until the server sends another")
    func lastEventIDIsKept() {
        var buffer = SSEBuffer()

        _ = buffer.feed(line: "id: 7")
        _ = buffer.feed(line: "data: a")
        #expect(buffer.feed(line: "")?.id == "7")

        _ = buffer.feed(line: "data: b")
        #expect(buffer.feed(line: "")?.id == "7")

        // An id alone updates it, without dispatching; an empty one clears it.
        _ = buffer.feed(line: "id: 8")
        #expect(buffer.feed(line: "") == nil)
        _ = buffer.feed(line: "data: c")
        #expect(buffer.feed(line: "")?.id == "8")

        _ = buffer.feed(line: "id")
        _ = buffer.feed(line: "data: d")
        #expect(buffer.feed(line: "")?.id == nil)
    }

    @Test("Ignores an id with NULL and a retry that isn't only digits")
    func invalidIdAndRetryAreIgnored() {
        var buffer = SSEBuffer()

        _ = buffer.feed(line: "id: 1")
        _ = buffer.feed(line: "id: 2\u{0}")
        for retry in ["-5", "+5", "5 ", "5s", "", "1.5"] { _ = buffer.feed(line: "retry:\(retry)") }
        _ = buffer.feed(line: "data: x")
        let event = buffer.feed(line: "")
        #expect(event?.id == "1")
        #expect(event?.retry == nil)
    }

    @Test("Strips a leading byte order mark and treats an empty event type as message")
    func bomAndEmptyEventType() {
        var buffer = SSEBuffer()

        _ = buffer.feed(line: "\u{FEFF}data: first")
        _ = buffer.feed(line: "event:")
        let event = buffer.feed(line: "")
        #expect(event?.data == "first")
        #expect(event?.event == "message")
    }

    @Test("Resets state between events")
    func resetsBetweenEvents() {
        var buffer = SSEBuffer()

        _ = buffer.feed(line: "event: custom")
        _ = buffer.feed(line: "id: 1")
        _ = buffer.feed(line: "data: first")
        let first = buffer.feed(line: "")

        _ = buffer.feed(line: "data: second")
        let second = buffer.feed(line: "")

        #expect(first?.event == "custom")
        #expect(first?.id == "1")
        #expect(second?.event == "message")
        // The last event ID is not reset between events.
        #expect(second?.id == "1")
    }
}

// MARK: - Line endings

@Suite("ByteStream lines")
struct ByteStreamLineTests {
    private func lines(of text: String, keepingEmpty: Bool) async throws -> [String] {
        let stream = ByteStream<String>.mock(Data(text.utf8))
        var lines: [String] = []
        if keepingEmpty {
            for try await line in LineSequence(bytes: ByteSequence(source: stream.source), keepingEmpty: true) { lines.append(line) }
        } else {
            for try await line in stream.lines { lines.append(line) }
        }
        return lines
    }

    @Test
    func aMockYieldsItsBytesThenItsFailure() async {
        let stream = ByteStream<String>.mock(Data("ab".utf8), failure: APIError(TransportError.network(URLError(.networkConnectionLost))))
        var bytes: [UInt8] = []
        do {
            for try await byte in stream.bytes { bytes.append(byte) }
            Issue.record("Expected the stream's failure")
        } catch {
            #expect(error == .noConnection)
        }
        #expect(bytes == Array("ab".utf8))
    }

    @Test
    func cancellingAMockEndsItsIteration() async {
        let stream = ByteStream<String>.mock(Data("a\nb\n".utf8))
        await stream.cancel()
        do {
            for try await _ in stream.lines {}
            Issue.record("Expected .cancelled")
        } catch {
            #expect(error == .cancelled)
        }
    }

    /// SSE lines end with CRLF, LF or a lone CR (WHATWG HTML §9.2.6).
    @Test
    func aLineEndsWithCRLFLFOrALoneCR() async throws {
        #expect(try await lines(of: "a\r\nb\nc\rd\r\n\r\ne\r\r", keepingEmpty: true) == ["a", "b", "c", "d", "", "e", ""])
        #expect(try await lines(of: "a\r\n\r\nb\r\rc", keepingEmpty: false) == ["a", "b", "c"])
    }
}

// MARK: - JSON Lines Decoder Tests

@Suite("JSON Lines Decoder")
struct JSONLinesDecoderTests {

    @Test("Decodes NDJSON lines")
    func decodesNDJSON() async throws {
        let lines: ByteStream<FeedEvent> = mockStream("""
        {"id":1,"message":"hello"}
        {"id":2,"message":"world"}
        {"id":3,"message":"end"}
        """)

        var items: [FeedEvent] = []
        for try await item in lines.jsonLines() {
            items.append(item)
        }

        #expect(items.count == 3)
        #expect(items[0] == FeedEvent(id: 1, message: "hello"))
        #expect(items[1] == FeedEvent(id: 2, message: "world"))
        #expect(items[2] == FeedEvent(id: 3, message: "end"))
    }

    @Test("Skips blank lines")
    func skipsBlankLines() async throws {
        let lines: ByteStream<FeedEvent> = mockStream("""
        {"id":1,"message":"a"}

        {"id":2,"message":"b"}

        """)

        var items: [FeedEvent] = []
        for try await item in lines.jsonLines() {
            items.append(item)
        }

        #expect(items.count == 2)
    }

    @Test("Throws on invalid JSON")
    func throwsOnInvalidJSON() async {
        let lines: ByteStream<FeedEvent> = mockStream("not valid json")

        do {
            for try await _ in lines.jsonLines() {}
            Issue.record("Expected decoding error")
        } catch {
            #expect(error == .decode)
        }
    }

    @Test("A failure of the line stream surfaces typed, after the lines before it")
    func lineStreamFailureSurfacesTyped() async {
        let lines: ByteStream<FeedEvent> = mockStream(#"{"id":1,"message":"a"}"#, failingWith: APIError(TransportError.network(URLError(.networkConnectionLost))))

        var received: [FeedEvent] = []
        do {
            for try await item in lines.jsonLines() { received.append(item) }
            Issue.record("Expected the stream's failure")
        } catch {
            #expect(error == .noConnection)
        }
        #expect(received.count == 1)
    }
}

// MARK: - StreamEndpoint Error Tests

@Suite("StreamEndpoint Errors")
struct StreamEndpointErrorTests {

    @Test("Endpoint.stream() fails on network error")
    func failsOnNetworkError() async throws {
        let handler: MockSession.DataHandler = { _ in
            throw URLError(.notConnectedToInternet)
        }
        let session = MockSession(handler)

        let endpoint = Endpoint<String, Void>(
            session: session,
            config: RequestConfig(retry: .none),
            api: APIRequest(method: .get, host: "https://test.com", path: "/feed")
        )

        do {
            _ = try await endpoint.stream()
            Issue.record("Expected error")
        } catch {
            #expect(error == .noConnection)
        }
    }

    @Test("Endpoint.stream() fails on timeout")
    func failsOnTimeout() async throws {
        let handler: MockSession.DataHandler = { _ in
            throw URLError(.timedOut)
        }
        let session = MockSession(handler)

        let endpoint = Endpoint<String, Void>(
            session: session,
            config: RequestConfig(retry: .none),
            api: APIRequest(method: .get, host: "https://test.com", path: "/feed")
        )

        do {
            _ = try await endpoint.stream()
            Issue.record("Expected error")
        } catch {
            #expect(error == .timedOut)
        }
    }

    @Test("Endpoint.stream() retries then gives up")
    func retriesAndGivesUp() async throws {
        let counter = AtomicCounter()

        let handler: MockSession.DataHandler = { _ in
            await counter.increment()
            throw URLError(.timedOut)
        }
        let session = MockSession(handler)

        // .standard has 1 retry (maxAttempts: 1) → 2 total attempts
        let endpoint = Endpoint<String, Void>(
            session: session,
            api: APIRequest(method: .get, host: "https://test.com", path: "/feed")
        )

        do {
            _ = try await endpoint.stream()
            Issue.record("Expected error")
        } catch {
            #expect(error == .timedOut)
        }

        // Should have attempted 2 times (initial + 1 retry)
        let attempts = await counter.value
        #expect(attempts == 2)
    }
}

// MARK: - StreamAPI (compile-time macro verification)

@API(
    host: "https://stream-test.com",
    base: "/v1",
    headers: [:]
)
protocol StreamAPI {
    @Get("/feed", task: .bytes)
    func feed() async throws(APIError<Void>) -> ByteStream<FeedEvent>

    @Post("/chat", task: .bytes)
    func chat(body request: ChatStreamRequest) async throws(APIError<Void>) -> ByteStream<ChatChunk>
}

struct ChatStreamRequest: Codable, Sendable {
    let prompt: String
}
