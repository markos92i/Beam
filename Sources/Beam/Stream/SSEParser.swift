//
//  SSEParser.swift
//  Beam
//
//  Parsing of Server-Sent Events (text/event-stream), WHATWG HTML §9.2.
//  `EventStream` reads a connection with it and keeps its state across reconnections.
//

import Foundation

// MARK: - SSEvent

/// A Server-Sent Event with its data undecoded: the elements of an `EventStream<SSEvent>`.
public struct SSEvent: Sendable, Equatable {
    /// `"message"` when the event has no `event:` field.
    public let event: String

    /// The `data:` lines joined by newlines.
    public let data: String

    /// The last event ID: kept for later events until the server sends another `id:`.
    public let id: String?

    /// Reconnection time, when this event set it (the server sends it in milliseconds).
    public let retry: Duration?

    public init(event: String = "message", data: String, id: String? = nil, retry: Duration? = nil) {
        self.event = event
        self.data = data
        self.id = id
        self.retry = retry
    }
}

/// Lets an endpoint be typed `Endpoint<SSEvent, _>`, so its `EventStream` gives the events undecoded.
extension SSEvent: BodyRepresentable {
    public static var bodyContentType: ContentType? { .eventStream }

    /// The first event of an event-stream body.
    public static func decodeBody(_ data: Data) throws(CodingError) -> SSEvent {
        var buffer = SSEBuffer()
        var splitter = LineSplitter()
        for byte in data + Data("\n\n".utf8) {
            if let line = splitter.feed(byte), let event = buffer.feed(line: line) { return event }
        }
        throw .typeMismatch
    }
}

// MARK: - SSEBuffer

/// Follows WHATWG HTML §9.2.6 "Interpreting an event stream". The last event ID and the
/// reconnection time belong to the stream: they survive the end of a connection.
struct SSEBuffer: Sendable {
    private var event = ""
    private var data: [String] = []
    private var retry: Duration?
    private var isFirstLine = true

    /// Sent as `Last-Event-ID` when reconnecting; not reset between events.
    private(set) var lastEventID: String?

    /// The latest `retry:` the server sent.
    private(set) var reconnectionTime: Duration?

    /// Returns the event a blank line completes, or `nil` while accumulating.
    mutating func feed(line: String) -> SSEvent? {
        var line = line
        if isFirstLine {
            isFirstLine = false
            if line.unicodeScalars.first == "\u{FEFF}" { line = String(line.unicodeScalars.dropFirst()) }
        }

        if line.isEmpty {
            defer { reset() }
            // An event whose data is empty is not dispatched, even with `data:` lines.
            let text = data.joined(separator: "\n")
            guard !text.isEmpty else { return nil }
            return SSEvent(
                event: event.isEmpty ? "message" : event,
                data: text,
                id: lastEventID,
                retry: retry
            )
        }

        // SSE comment line.
        if line.hasPrefix(":") { return nil }

        let (field, value) = parseLine(line)

        switch field {
        case "event": event = value
        case "data": data.append(value)
        case "id" where !value.contains("\0"): lastEventID = value.isEmpty ? nil : value
        case "retry" where !value.isEmpty && value.utf8.allSatisfy({ (UInt8(ascii: "0")...UInt8(ascii: "9")).contains($0) }):
            // A number too large for Int is ignored, like any invalid value.
            if let milliseconds = Int(value) {
                retry = .milliseconds(milliseconds)
                reconnectionTime = retry
            }
        default: break
        }

        return nil
    }

    /// The connection ended: an event it cut is discarded, the stream's state is kept.
    mutating func endOfConnection() {
        reset()
        isFirstLine = true
    }

    private func parseLine(_ line: String) -> (field: String, value: String) {
        guard let colonIndex = line.firstIndex(of: ":") else {
            return (line, "")
        }

        let field = String(line[..<colonIndex])
        var value = String(line[line.index(after: colonIndex)...])

        // The SSE spec strips only one leading space.
        if value.hasPrefix(" ") {
            value.removeFirst()
        }

        return (field, value)
    }

    private mutating func reset() {
        event = ""
        data = []
        retry = nil
    }
}
