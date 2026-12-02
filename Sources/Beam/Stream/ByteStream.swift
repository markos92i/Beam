//
//  ByteStream.swift
//  Beam
//
//  An authenticated byte stream returned by endpoints with `task: .bytes`.
//  Wraps `URLSession.AsyncBytes` after auth, interceptors, and status
//  validation have been applied. The caller decides how to consume it.
//

import Foundation
import Synchronization

// MARK: - ByteStream

/// One HTTP response read as it arrives, whose lines decode to `Element`. It doesn't reconnect.
/// Iteration fails with `APIError<Void>`: the status was validated before streaming, so there
/// is no error body to decode.
public struct ByteStream<Element: Sendable>: Sendable {
    /// The HTTP response of the stream.
    public let response: HTTPURLResponse

    let source: ByteSource
    let elements: ElementDecoder<Element>

    init(source: ByteSource, response: HTTPURLResponse, elements: ElementDecoder<Element>) {
        self.source = source
        self.response = response
        self.elements = elements
    }

    /// The body's bytes as they arrive.
    public var bytes: some AsyncSequence<UInt8, APIError<Void>> {
        ByteSequence(source: source)
    }

    /// Lines, skipping empty ones; a line ends with CRLF, LF or a lone CR.
    public var lines: some AsyncSequence<String, APIError<Void>> {
        LineSequence(bytes: ByteSequence(source: source), keepingEmpty: false)
    }

    /// Closes the connection; active iterations end with `.cancelled`.
    public func cancel() async {
        source.cancel()
    }
}

// MARK: - Mock

extension ByteStream {
    /// A stream without a server, for previews and tests: yields `data`, then ends, or fails with `failure`.
    /// `decoding` and `json` read the elements the way the route would.
    public static func mock(
        _ data: Data,
        failure: APIError<Void>? = nil,
        decoding: BodyDecoder<Element>,
        json: JSONCoding = .default,
        response: HTTPURLResponse? = nil
    ) -> Self {
        Self(
            source: .mock(data, failure: failure, cancelled: CancelFlag()),
            response: response ?? HTTPURLResponse(url: URL(string: "https://mock.invalid")!, statusCode: 200, httpVersion: nil, headerFields: nil)!,
            elements: ElementDecoder(decoding, json: json)
        )
    }
}

extension ByteStream where Element: Decodable & SendableMetatype {
    /// A stream without a server whose elements decode like a `Decodable` route's.
    public static func mock(
        _ data: Data,
        failure: APIError<Void>? = nil,
        json: JSONCoding = .default,
        response: HTTPURLResponse? = nil
    ) -> Self {
        mock(data, failure: failure, decoding: .automatic, json: json, response: response)
    }
}

// MARK: - Bytes

/// Where a stream's bytes come from.
enum ByteSource: Sendable {
    case live(URLSession.AsyncBytes)
    case mock(Data, failure: APIError<Void>?, cancelled: CancelFlag)

    func cancel() {
        switch self {
        case .live(let bytes): bytes.task.cancel()
        case .mock(_, _, let cancelled): cancelled.set()
        }
    }
}

final class CancelFlag: Sendable {
    private let flag = Atomic(false)
    var isSet: Bool { flag.load(ordering: .relaxed) }
    func set() { flag.store(true, ordering: .relaxed) }
}

/// The bytes with URLSession's untyped errors typed.
struct ByteSequence: AsyncSequence, Sendable {
    typealias Element = UInt8
    typealias Failure = APIError<Void>

    let source: ByteSource

    func makeAsyncIterator() -> Iterator {
        switch source {
        case .live(let bytes): Iterator(base: .live(bytes.makeAsyncIterator()))
        case .mock(let data, let failure, let cancelled): Iterator(base: .mock(data.makeIterator(), failure: failure, cancelled: cancelled))
        }
    }

    struct Iterator: AsyncIteratorProtocol {
        enum Base {
            case live(URLSession.AsyncBytes.AsyncIterator)
            case mock(Data.Iterator, failure: APIError<Void>?, cancelled: CancelFlag)
            case ended
        }

        var base: Base

        mutating func next() async throws(Failure) -> UInt8? {
            switch base {
            case .live(var iterator):
                do {
                    let byte = try await iterator.next()
                    base = byte == nil ? .ended : .live(iterator)
                    return byte
                } catch {
                    base = .ended
                    throw APIError(TransportError.network(URLError(bridging: error)))
                }
            case .mock(var iterator, let failure, let cancelled):
                if cancelled.isSet || Task.isCancelled {
                    base = .ended
                    throw .cancelled
                }
                guard let byte = iterator.next() else {
                    base = .ended
                    if let failure { throw failure }
                    return nil
                }
                base = .mock(iterator, failure: failure, cancelled: cancelled)
                return byte
            case .ended:
                return nil
            }
        }
    }
}

// MARK: - Lines

/// Splits bytes into lines ending with CRLF, LF or a lone CR (SSE requires all three).
struct LineSplitter: Sendable {
    private var buffer: [UInt8] = []
    private var afterCR = false

    /// The line `byte` ends, if any.
    mutating func feed(_ byte: UInt8) -> String? {
        defer { afterCR = byte == UInt8(ascii: "\r") }
        switch byte {
        case UInt8(ascii: "\n") where afterCR:
            return nil
        case UInt8(ascii: "\n"), UInt8(ascii: "\r"):
            return take()
        default:
            buffer.append(byte)
            return nil
        }
    }

    /// The unterminated last line, if any.
    mutating func finish() -> String? {
        buffer.isEmpty ? nil : take()
    }

    private mutating func take() -> String {
        defer { buffer.removeAll(keepingCapacity: true) }
        return String(decoding: buffer, as: UTF8.self)
    }
}

struct LineSequence: AsyncSequence, Sendable {
    typealias Element = String
    typealias Failure = APIError<Void>

    let bytes: ByteSequence
    let keepingEmpty: Bool

    func makeAsyncIterator() -> Iterator {
        Iterator(bytes: bytes.makeAsyncIterator(), keepingEmpty: keepingEmpty)
    }

    struct Iterator: AsyncIteratorProtocol {
        var bytes: ByteSequence.Iterator
        let keepingEmpty: Bool
        var splitter = LineSplitter()
        var finished = false

        mutating func next() async throws(Failure) -> String? {
            while !finished {
                guard let byte = try await bytes.next() else {
                    finished = true
                    return splitter.finish()
                }
                if let line = splitter.feed(byte), keepingEmpty || !line.isEmpty { return line }
            }
            return nil
        }
    }
}

// MARK: - Elements

/// Each non-empty line decoded as an element (JSON Lines).
struct JSONLineSequence<Element: Sendable>: AsyncSequence, Sendable {
    typealias Failure = APIError<Void>

    let lines: LineSequence
    let elements: ElementDecoder<Element>

    func makeAsyncIterator() -> Iterator {
        Iterator(lines: lines.makeAsyncIterator(), elements: elements)
    }

    struct Iterator: AsyncIteratorProtocol {
        var lines: LineSequence.Iterator
        let elements: ElementDecoder<Element>

        mutating func next() async throws(Failure) -> Element? {
            while let line = try await lines.next() {
                if Task.isCancelled { throw .cancelled }
                if !line.isEmpty { return try await elements.decode(line, what: "JSON line") }
            }
            return nil
        }
    }
}

