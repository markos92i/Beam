//
//  EventStream.swift
//  Beam
//
//  Server-Sent Events that reconnect, returned by `task: .bytes` routes declared
//  `-> EventStream<Element>`. The connection loop lives in Call+Events.
//

import Foundation

/// Server-Sent Events (WHATWG HTML §9.2): each event's data decoded as `Element`, across
/// reconnections. `EventStream<SSEvent>` gives the events undecoded.
///
/// When the connection drops, or the server closes it, Beam reconnects with the route's
/// `retry:` policy, waiting the server's `retry:` when it sent one, and sends `Last-Event-ID`.
/// Only idempotent methods reconnect after the server closed the stream. It ends when the
/// server answers 204, when the attempts run out, or when the consumer stops iterating.
///
/// Iteration fails with `APIError<Void>`: the route's error type isn't part of this type, so a
/// reconnection that fails with an HTTP error has its `status` and `rawBody`, not a decoded body.
/// The first connection's errors are the route's.
public struct EventStream<Element: Sendable>: AsyncSequence, Sendable {
    public typealias Failure = APIError<Void>

    private let events: ThrowingStream<Element, APIError<Void>>
    private let stop: @Sendable () -> Void

    init(events: ThrowingStream<Element, APIError<Void>>, stop: @escaping @Sendable () -> Void) {
        self.events = events
        self.stop = stop
    }

    public func makeAsyncIterator() -> ThrowingStream<Element, APIError<Void>>.Iterator {
        events.makeAsyncIterator()
    }

    /// Closes the connection and stops reconnecting; iterations end without an error.
    public func cancel() async {
        stop()
    }
}

// MARK: - Mock

extension EventStream {
    /// A stream without a server, for previews and tests: yields `events`, then ends, or fails with `failure`.
    public static func mock(_ events: [Element] = [], failure: APIError<Void>? = nil) -> Self {
        let (stream, continuation) = ThrowingStream<Element, APIError<Void>>.makeStream()
        for event in events { continuation.yield(event) }
        continuation.finish(throwing: failure)
        return Self(events: stream) { continuation.finish() }
    }
}
