//
//  Call+Events.swift
//  Beam
//
//  Server-Sent Events that reconnect (WHATWG HTML §9.2): the first connection is the
//  call; a loop reads it and reopens it with `Last-Event-ID` until the stream ends.
//

import Foundation

extension Call {
    // MARK: - Open

    /// Throws the first connection's failure; later ones end the stream.
    func events() async throws(APIError<Failure>) -> EventStream<Success> {
        let (stream, events) = ThrowingStream<Success, APIError<Void>>.makeStream()
        guard let first = try await openEvents() else {
            // 204: the server has nothing to stream.
            events.finish()
            return EventStream(events: stream) {}
        }
        let run = Task(name: "Beam.EventStream.run") { [self] in
            await serve(from: first, events: events)
        }
        // The consumer stopped iterating, or released the stream.
        events.onTermination { run.cancel() }
        return EventStream(events: stream) { run.cancel() }
    }

    // MARK: - Connection loop

    private func serve(from first: URLSession.AsyncBytes, events: ThrowingStream<Success, APIError<Void>>.Continuation) async {
        let elements = ElementDecoder(endpoint.responseBody, json: config.json, log: log, id: id)
        let clock = ContinuousClock()
        let budget = RetryBudget()
        var parser = SSEBuffer()
        var failure: APIError<Void>?
        var connection: URLSession.AsyncBytes? = first

        while let bytes = connection {
            let openedAt = clock.now
            var delivered = false
            let ending = await withTaskCancellationHandler {
                await Self.read(bytes, parser: &parser) { event in
                    // `EventStream<SSEvent>` gives the events undecoded.
                    if let raw = event as? Success {
                        events.yield(raw)
                        delivered = true
                        return
                    }
                    // Like a WebSocket message: an event that doesn't decode is skipped, not the end of
                    // a stream meant to last. `ElementDecoder` logs it; monitors don't see it.
                    do throws(APIError<Void>) {
                        events.yield(try await elements.decode(event.data, what: "SSE event"))
                        delivered = true
                    } catch {}
                }
            } onCancel: {
                bytes.task.cancel()
            }
            parser.endOfConnection()
            connection = nil

            let drop: APIError<Failure>?
            switch ending {
            case .cancelled:
                continue
            case .failed(let error):
                failure = error
                continue
            case .ended:
                // A POST or PATCH that ended is done: reopening it would send it again.
                guard route.method.isIdempotent else { continue }
                drop = nil
            case .dropped(let error):
                guard error.isRetryable(for: route.method) else {
                    failure = error.asVoid
                    continue
                }
                drop = error
            }
            // A connection that delivered something, or held for a request's timeout, starts the budget over.
            let lifetime = clock.now - openedAt
            if delivered || lifetime >= config.timeout { budget.reset() }

            do throws(APIError<Failure>) {
                connection = try await reopen(after: drop.map { ($0, lifetime) }, parser: parser, budget: budget)
            } catch {
                if error != .cancelled { failure = error.asVoid }
            }
        }
        events.finish(throwing: failure)
    }

    private enum Ending {
        /// The server closed the stream.
        case ended
        case dropped(APIError<Failure>)
        /// Any other failure of the bytes; they only fail with a transport error or `.cancelled`.
        case failed(APIError<Void>)
        case cancelled
    }

    private static func read(
        _ bytes: URLSession.AsyncBytes,
        parser: inout SSEBuffer,
        deliver: (SSEvent) async -> Void
    ) async -> Ending {
        var splitter = LineSplitter()
        do throws(APIError<Void>) {
            for try await byte in ByteSequence(source: .live(bytes)) {
                guard let line = splitter.feed(byte), let event = parser.feed(line: line) else { continue }
                await deliver(event)
            }
            return .ended
        } catch {
            switch error {
            case .transport(let transport): return .dropped(APIError(transport))
            case .cancelled: return .cancelled
            default: return .failed(error)
            }
        }
    }

    // MARK: - Opening

    /// After a drop, `perform` waits and reports the retry as with any failed attempt. After the
    /// server closed the stream nothing failed, so the wait is here.
    private func reopen(
        after drop: (error: APIError<Failure>, lifetime: Duration)?,
        parser: SSEBuffer,
        budget: RetryBudget
    ) async throws(APIError<Failure>) -> URLSession.AsyncBytes? {
        // The server's `retry:` replaces the policy's delays, not its number of attempts.
        let policy = parser.reconnectionTime.map { RetryPolicy(strategy: .linear(delay: $0), maxAttempts: config.retry.maxAttempts) } ?? config.retry
        if drop == nil {
            guard budget.spent < policy.maxAttempts else { return nil }
            let delay = policy.delay(for: budget.spend())
            log.log(.retry(id: id, attempt: budget.spent, max: policy.maxAttempts, delay: delay))
            if delay > .zero {
                do { try await Task.sleep(for: delay) } catch { throw .cancelled }
            }
        }
        let previous = drop.map { drop in
            (error: drop.error, attempt: EndpointContext.Attempt(status: HTTPStatus.ok.rawValue, duration: drop.lifetime))
        }
        return try await openEvents(lastEventID: parser.lastEventID, after: previous, retry: policy, budget: budget)
    }

    /// `nil` when the server answers 204: per the spec, it doesn't want a connection.
    private func openEvents(
        lastEventID: String? = nil,
        after previous: (error: APIError<Failure>, attempt: EndpointContext.Attempt)? = nil,
        retry: RetryPolicy? = nil,
        budget: RetryBudget = RetryBudget()
    ) async throws(APIError<Failure>) -> URLSession.AsyncBytes? {
        var bytes: URLSession.AsyncBytes?
        return try await perform(
            .stream, accept: .eventStream, headers: lastEventID.map { ["Last-Event-ID": $0] } ?? [:],
            after: previous, retry: retry, budget: budget
        ) { request, _ throws(APIError<Failure>) in
            let opened = try await openStream(request)
            bytes = opened.bytes
            return opened.response
        } output: { response throws(APIError<Failure>) in
            guard let bytes else { throw .coding(.typeMismatch) }
            if response.http.httpStatus == .noContent {
                bytes.task.cancel()
                return nil
            }
            let contentType = ContentType(rawHeader: response.http.value(forHTTPHeaderField: "Content-Type") ?? "")
            guard ContentType.eventStream ~= contentType else {
                bytes.task.cancel()
                throw .coding(.typeMismatch)
            }
            return bytes
        }
    }
}
