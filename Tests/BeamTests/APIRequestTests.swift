//
//  APIRequestTests.swift
//  Beam
//
//  Tests for URL construction, empty paths, query params, and optional handling.
//

import Foundation
import Testing
@testable import Beam

@Suite
struct APIRequestTests {

    // MARK: - Template

    @Test
    func theTemplateIsThePathByDefault() {
        let request = APIRequest(method: .get, host: "https://api.example.com", path: "/users/42")
        #expect(request.pathTemplate == "/users/42")
    }

    @Test
    func anExplicitTemplateIsKept() {
        let request = APIRequest(method: .get, host: "https://api.example.com", path: "/users/42", pathTemplate: "/users/{id}")
        #expect(request.pathTemplate == "/users/{id}")
    }

    /// The template identifies the route of a background transfer: two routes built by
    /// hand with the same method and id must not attach to each other's transfer.
    @Test
    func handBuiltRoutesHaveDifferentBackgroundKeys() {
        func key(_ path: String) -> BackgroundTaskKey {
            APIRequest(method: .get, host: "https://api.example.com", path: path).backgroundKey("doc-1")
        }
        #expect(key("/videos/1") != key("/photos/1"))
    }

    // MARK: - URL Construction

    @Test
    func urlWithHostAndPath() {
        let request = APIRequest(method: .get, host: "https://api.example.com", path: "/users/42")
        #expect(request.url?.absoluteString == "https://api.example.com/users/42")
    }

    @Test
    func urlWithHostBaseAndPath() {
        let request = APIRequest(method: .get, host: "https://api.example.com/v2", path: "/users")
        #expect(request.url?.absoluteString == "https://api.example.com/v2/users")
    }

    @Test
    func urlWithEmptyPath() {
        let request = APIRequest(method: .get, host: "https://api.example.com/v2/schedules", path: "")
        #expect(request.url?.absoluteString == "https://api.example.com/v2/schedules")
    }

    @Test
    func urlWithQueryParams() {
        let request = APIRequest(
            method: .get,
            host: "https://api.example.com",
            path: "/search",
            query: [URLQueryItem(name: "q", value: "swift"), URLQueryItem(name: "page", value: "1")]
        )
        let url = request.url!
        #expect(url.absoluteString.contains("q=swift"))
        #expect(url.absoluteString.contains("page=1"))
    }

    @Test
    func urlWithEmptyParamsHasNoQueryString() {
        let request = APIRequest(method: .get, host: "https://api.example.com", path: "/users")
        #expect(request.url?.absoluteString == "https://api.example.com/users")
        #expect(!request.url!.absoluteString.contains("?"))
    }

    @Test
    func urlWithInvalidHostReturnsNil() {
        // A host with spaces that URLComponents rejects
        let request = APIRequest(method: .get, host: "ht tp://bad", path: "/users")
        #expect(request.url == nil)
    }

    @Test
    func urlWithPathParamsInterpolated() {
        let id = 42
        let request = APIRequest(method: .get, host: "https://api.example.com", path: "/users/\(id)")
        #expect(request.url?.absoluteString == "https://api.example.com/users/42")
    }

    @Test
    func urlWithHostTrailingSlashAndPath() {
        let request = APIRequest(method: .get, host: "https://api.example.com/", path: "/users")
        // URLComponents handles this gracefully
        #expect(request.url?.path().contains("users") == true)
    }

    // MARK: - Content Headers

    @Test
    func contentHeadersForJSON() {
        let request = APIRequest(method: .post, host: "https://api.example.com", path: "/users", body: .json("test"))
        #expect(request.contentHeaders["Content-Type"]?.contains("application/json") == true)
    }

    @Test
    func contentHeadersForMultipart() {
        let form = MultipartForm(media: [])
        let request = APIRequest(method: .post, host: "https://api.example.com", path: "/upload", body: .multipart(form))
        #expect(request.contentHeaders["Content-Type"]?.contains("multipart/form-data") == true)
    }

    // MARK: - Multipart

    /// Some backends expect fields in a given order (e.g. the type before the file).
    @Test
    func multipartPartsKeepTheirOrder() throws {
        let file = URL.temporaryDirectory.appending(path: "multipart-order-\(UUID().uuidString).txt")
        try Data("content".utf8).write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }

        let form = MultipartForm(parameters: ["z": "1", "a": "2", "m": "3"], media: [Media(url: file, key: "file")])
        let body = String(decoding: try form.body, as: UTF8.self)
        let names = body.components(separatedBy: "form-data; name=\"").dropFirst().map { $0.prefix { $0 != "\"" } }
        #expect(names == ["z", "a", "m", "file"])
    }

    /// A quote or line break in a name would end the part's header early.
    @Test
    func multipartNamesAreEscapedAsBrowsersDo() throws {
        let file = URL.temporaryDirectory.appending(path: "my \"cv\"\r\n.txt")
        try Data("content".utf8).write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }

        let form = MultipartForm(parameters: ["a\"b": "x"], media: [Media(url: file, key: "f\ny")])
        let body = String(decoding: try form.body, as: UTF8.self)
        #expect(body.contains("Content-Disposition: form-data; name=\"a%22b\"\r\n"))
        #expect(body.contains("Content-Disposition: form-data; name=\"f%0Ay\"; filename=\"my %22cv%22%0D%0A.txt\"\r\n"))
    }

    @Test
    func contentHeadersForRawData() {
        let request = APIRequest(method: .post, host: "https://api.example.com", path: "/raw", body: .data(Data()))
        #expect(request.contentHeaders["Content-Type"]?.contains("application/octet-stream") == true)
    }

    @Test
    func noBodyNoContentHeaders() {
        let request = APIRequest(method: .get, host: "https://api.example.com", path: "/users")
        #expect(request.contentHeaders.isEmpty)
    }
}
