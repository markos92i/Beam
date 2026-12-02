//
//  MultipartForm.swift
//  Project Dark
//
//  Created by Marcos del Castillo Camacho on 23/03/2026.
//

import Foundation

/// A multipart form: text parameters, then files, each in the order given. An upload route writes
/// it to a temporary file, copying the files in chunks; any other route sends it from memory.
public struct MultipartForm: Sendable {
    let boundary: String = "Boundary-\(UUID().uuidString)"
    
    private let media: [Media]
    
    private let parameters: [(name: String, value: String)]

    public init(parameters: KeyValuePairs<String, String> = [:], media: [Media]) {
        self.parameters = parameters.map { ($0.key, $0.value) }
        self.media = media
    }
}

extension MultipartForm {
    public var header: [String: String] { ContentType.multipart(boundary: boundary).header }

    /// The whole form in memory, files included.
    public var body: Data {
        get throws(FileError) {
            var body = Data()
            for piece in pieces {
                switch piece {
                case .bytes(let data): body.append(data)
                case .file(let url): body.append(try FileUtils.read(url))
                }
            }
            return body
        }
    }

    /// Writes the form to `url` without holding a whole file in memory.
    func write(to url: URL, chunkSize: Int = 1 << 20) throws(FileError) {
        let output = try FileUtils.bridging(FileError.writeFailed, .fileWriteUnknown) { () throws -> FileHandle in
            guard FileManager.default.createFile(atPath: url.path(percentEncoded: false), contents: nil) else {
                throw CocoaError(.fileWriteUnknown, userInfo: [NSURLErrorKey: url])
            }
            return try FileHandle(forWritingTo: url)
        }
        defer { try? output.close() }

        func write(_ data: Data) throws(FileError) {
            try FileUtils.bridging(FileError.writeFailed, .fileWriteUnknown) { try output.write(contentsOf: data) }
        }

        for piece in pieces {
            switch piece {
            case .bytes(let data):
                try write(data)
            case .file(let file):
                let input = try FileUtils.bridging(FileError.readFailed, .fileReadUnknown) { try FileHandle(forReadingFrom: file) }
                defer { try? input.close() }
                while let chunk = try FileUtils.bridging(FileError.readFailed, .fileReadUnknown, { try input.read(upToCount: chunkSize) }), !chunk.isEmpty {
                    try write(chunk)
                }
            }
        }
    }

    private enum Piece {
        case bytes(Data)
        case file(URL)
    }

    /// The form in order: part headers and values as bytes, file contents by URL.
    private var pieces: [Piece] {
        var pieces: [Piece] = []
        for (name, value) in parameters {
            pieces.append(.bytes(Data("--\(boundary)\r\nContent-Disposition: form-data; name=\"\(Self.escaped(name))\"\r\n\r\n\(value)\r\n".utf8)))
        }
        for file in media {
            pieces.append(.bytes(Data("--\(boundary)\r\nContent-Disposition: form-data; name=\"\(Self.escaped(file.key))\"; filename=\"\(Self.escaped(file.fileName))\"\r\nContent-Type: \(file.mimeType)\r\n\r\n".utf8)))
            pieces.append(.file(file.url))
            pieces.append(.bytes(Data("\r\n".utf8)))
        }
        pieces.append(.bytes(Data("--\(boundary)--\r\n".utf8)))
        return pieces
    }

    /// A quote or line break would end the header early; escaped as browsers do (WHATWG HTML,
    /// multipart/form-data encoding algorithm).
    static func escaped(_ name: String) -> String {
        name.replacingOccurrences(of: "\"", with: "%22")
            .replacingOccurrences(of: "\r", with: "%0D")
            .replacingOccurrences(of: "\n", with: "%0A")
    }
}

public struct Media: Sendable {
    let url: URL
    let key: String

    var fileName: String { url.lastPathComponent }
    var mimeType: String { ContentType(url: url).value }

    public init(url: URL, key: String) {
        self.url = url
        self.key = key
    }
}
