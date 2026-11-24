import Foundation

/// Delivers a streaming HTTP response line by line. Abstracted so tests can
/// replay recorded fixture streams without touching the network.
public protocol LineTransport: Sendable {
    func lines(for request: URLRequest) -> AsyncThrowingStream<String, Error>
}

public struct URLSessionLineTransport: LineTransport {
    public let session: URLSession
    public init(session: URLSession = .shared) { self.session = session }

    public func lines(for request: URLRequest) -> AsyncThrowingStream<String, Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    let (bytes, response) = try await session.bytes(for: request)
                    if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
                        var body = Data()
                        for try await b in bytes {
                            body.append(b)
                            if body.count > 64_000 { break }
                        }
                        throw ProviderError.http(status: http.statusCode, body: String(decoding: body, as: UTF8.self))
                    }
                    for try await line in bytes.lines {
                        continuation.yield(line)
                    }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }
}

/// Incremental parser for one provider's stream format.
public protocol StreamParser: Sendable {
    /// Consumes one line of the response and returns the events it completes.
    mutating func consume(line: String) throws -> [StreamEvent]
    /// Called when the response ends; flushes anything still buffered.
    mutating func finish() throws -> [StreamEvent]
}

/// Extracts the payload of an SSE `data:` line; nil for comments, `event:`
/// lines and blank keep-alives. All three HTTP APIs used here put one JSON
/// document on each `data:` line, so events can be parsed line by line.
func sseData(_ line: String) -> String? {
    guard line.hasPrefix("data:") else { return nil }
    var s = line.dropFirst(5)
    if s.first == " " { s = s.dropFirst() }
    return String(s)
}

/// Runs an HTTP streaming request through a parser.
func streamHTTP<P: StreamParser>(
    transport: LineTransport,
    makeRequest: @escaping @Sendable () throws -> URLRequest,
    parser: P
) -> AsyncThrowingStream<StreamEvent, Error> {
    AsyncThrowingStream { continuation in
        let task = Task {
            var parser = parser
            do {
                let request = try makeRequest()
                for try await line in transport.lines(for: request) {
                    try Task.checkCancellation()
                    for e in try parser.consume(line: line) { continuation.yield(e) }
                }
                for e in try parser.finish() { continuation.yield(e) }
                continuation.finish()
            } catch {
                continuation.finish(throwing: error)
            }
        }
        continuation.onTermination = { _ in task.cancel() }
    }
}

extension URLRequest {
    static func jsonPOST(_ url: URL, body: JSONValue, headers: [String: String]) throws -> URLRequest {
        var r = URLRequest(url: url)
        r.httpMethod = "POST"
        r.timeoutInterval = 600
        r.setValue("application/json", forHTTPHeaderField: "content-type")
        r.setValue("text/event-stream", forHTTPHeaderField: "accept")
        for (k, v) in headers { r.setValue(v, forHTTPHeaderField: k) }
        r.httpBody = Data(body.serialized().utf8)
        return r
    }
}
