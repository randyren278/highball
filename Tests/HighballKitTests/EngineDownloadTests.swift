import CryptoKit
import XCTest
@testable import HighballKit

/// `EngineStore.fetch` and `download` against a server on 127.0.0.1.
final class EngineDownloadTests: XCTestCase {
    private var dir: URL!
    private var partial: URL { dir.appending(path: "file.partial") }
    private var etagFile: URL { dir.appending(path: "file.etag") }
    private let body = Data((0..<5_000_000).map { UInt8(truncatingIfNeeded: $0 &* 31 &+ $0 >> 9) })

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory.appending(path: "engine-download-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    override func tearDown() { try? FileManager.default.removeItem(at: dir) }

    /// Runs one `fetch` and returns the progress it reported.
    @discardableResult
    private func fetch(_ server: LocalServer, path: String = "file", timeout: TimeInterval = 10) async throws -> [Progress] {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = timeout
        let session = URLSession(configuration: config)
        defer { session.finishTasksAndInvalidate() }
        let seen = Locked<[Progress]>([])
        try await EngineStore(paths: HighballPaths(home: dir)).fetch(
            server.url(path), into: partial, etagFile: etagFile, session: session
        ) { received, total in seen.update { $0.append(Progress(received: received, total: total)) } }
        return seen.value
    }

    private func error(_ work: () async throws -> Void) async -> Error? {
        do { try await work(); return nil } catch { return error }
    }

    private func component(_ server: LocalServer) -> EngineManifest.Component {
        EngineManifest.Component(kind: "wine", url: server.url("file.bin"), sha256: SHA256.hash(data: body).map { String(format: "%02x", $0) }.joined())
    }

    private func partialInDownloads() throws -> Data {
        let downloads = HighballPaths(home: dir).downloads
        let name = try XCTUnwrap(FileManager.default.contentsOfDirectory(atPath: downloads.path).first { $0.hasSuffix(".partial") })
        return try Data(contentsOf: downloads.appending(path: name))
    }

    func testWholeFileWithETagAndProgress() async throws {
        let server = try LocalServer { [body] _, _, send in
            send(head(200, length: body.count, etag: "\"a\"")); send(body.prefix(3_000_000)); Thread.sleep(forTimeInterval: 0.2); send(body.suffix(2_000_000))
        }
        let progress = try await fetch(server)
        XCTAssertEqual(try Data(contentsOf: partial), body)
        XCTAssertEqual(try String(contentsOf: etagFile, encoding: .utf8), "\"a\"")
        XCTAssertEqual(progress.last, Progress(received: 5_000_000, total: 5_000_000))
        XCTAssertGreaterThan(progress.count, 1, "reported on the way, not only at the end")
        for (earlier, later) in zip(progress, progress.dropLast().dropFirst()) {
            XCTAssertGreaterThanOrEqual(later.received - earlier.received, 2_000_000)
        }
    }

    func testResumesWithTheRestOfTheFile() async throws {
        try body.prefix(1_000_000).write(to: partial)
        try "\"a\"".write(to: etagFile, atomically: true, encoding: .utf8)
        let server = try LocalServer { [body] _, request, send in
            XCTAssertTrue(request.contains("Range: bytes=1000000-\r\n"), request)
            XCTAssertTrue(request.contains("If-Range: \"a\"\r\n"), request)
            send(head(206, length: 4_000_000, etag: "\"a\"", extra: "Content-Range: bytes 1000000-4999999/5000000\r\n"))
            send(body.suffix(4_000_000))
        }
        let progress = try await fetch(server)
        XCTAssertEqual(try Data(contentsOf: partial), body)
        XCTAssertEqual(progress.last, Progress(received: 5_000_000, total: 5_000_000))
    }

    func testChangedETagStartsOver() async throws {
        try Data(repeating: 0xEE, count: 6_000_000).write(to: partial)
        try "\"old\"".write(to: etagFile, atomically: true, encoding: .utf8)
        let server = try LocalServer { [body] _, _, send in send(head(200, length: body.count, etag: "\"new\"")); send(body) }
        try await fetch(server)
        XCTAssertEqual(try Data(contentsOf: partial), body, "nothing of the older, longer file is left")
        XCTAssertEqual(try String(contentsOf: etagFile, encoding: .utf8), "\"new\"")
    }

    func testHTTPErrorKeepsThePartial() async throws {
        try Data("kept".utf8).write(to: partial)
        for status in [404, 500] {
            let server = try LocalServer { _, _, send in send(head(status, length: 5)); send(Data("sorry".utf8)) }
            let error = await error { try await self.fetch(server) }
            XCTAssertEqual((error as? HighballError)?.description, HighballError.invalid("HTTP \(status) for \(server.url("file").absoluteString)").description)
            XCTAssertEqual(try Data(contentsOf: partial), Data("kept".utf8))
        }
    }

    func testDroppedConnectionResumesAndVerifies() async throws {
        let server = try LocalServer { [body] number, request, send in
            guard number > 1 else { send(head(200, length: body.count, etag: "\"a\"")); send(body.prefix(3_000_000)); Thread.sleep(forTimeInterval: 1); return }
            guard let from = Int(request.components(separatedBy: "bytes=").last!.prefix { $0.isNumber }) else { return XCTFail("no range asked for: \(request)") }
            send(head(206, length: body.count - from, etag: "\"a\"")); send(body.dropFirst(from))
        }
        let file = try await EngineStore(paths: HighballPaths(home: dir)).download(component(server), name: "wine")
        XCTAssertEqual(try Data(contentsOf: file), body)
        XCTAssertEqual(server.requests, 2)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: file.deletingLastPathComponent().path), ["file.bin"])
    }

    func testCancelLeavesThePartialAndDoesNotRetry() async throws {
        let server = try LocalServer { [body] _, _, send in
            send(head(200, length: body.count)); send(body.prefix(3_000_000)); Thread.sleep(forTimeInterval: 4)
        }
        let started = expectation(description: "bytes arrived")
        started.assertForOverFulfill = false
        let store = EngineStore(paths: HighballPaths(home: dir)), component = component(server)
        let download = Task { try await store.download(component, name: "wine") { _, _, _ in started.fulfill() } }
        await fulfillment(of: [started], timeout: 10)
        let cancelled = Date()
        download.cancel()
        let error = await error { _ = try await download.value }
        XCTAssertTrue(error is CancellationError, "\(String(describing: error))")
        XCTAssertLessThan(Date().timeIntervalSince(cancelled), 1)
        let kept = try partialInDownloads()
        XCTAssertGreaterThanOrEqual(kept.count, 2_000_000)
        XCTAssertEqual(kept, body.prefix(kept.count))
        try await Task.sleep(for: .seconds(2.5))   // past the first retry's backoff
        XCTAssertEqual(server.requests, 1)
        XCTAssertEqual(try partialInDownloads(), kept, "nothing is written after the cancel")
    }

    /// The GOG tools come through GOGStore.ensure, legendary the same way: a Stop reaches the app as a
    /// cancel, never as a network error, and nothing is put in place.
    func testCancelWhileAStoreToolDownloads() async throws {
        let server = try LocalServer { [body] _, _, send in
            send(head(200, length: body.count)); send(body.prefix(3_000_000)); Thread.sleep(forTimeInterval: 4)
        }
        let started = expectation(description: "bytes arrived")
        started.assertForOverFulfill = false
        let store = GOGStore(paths: HighballPaths(home: dir)), component = component(server), binary = dir.appending(path: "tools/gogdl")
        let work = Task { try await store.ensure(component, name: "gogdl", at: binary) { _, _, _ in started.fulfill() } }
        await fulfillment(of: [started], timeout: 10)
        work.cancel()
        let error = await error { _ = try await work.value }
        XCTAssertTrue(error is CancellationError, "\(String(describing: error))")
        XCTAssertFalse(FileManager.default.fileExists(atPath: binary.path))
    }

    func testCancelWhileARecipesInstallerDownloads() async throws {
        let server = try LocalServer { [body] _, _, send in
            send(head(200, length: body.count)); send(body.prefix(3_000_000)); Thread.sleep(forTimeInterval: 4)
        }
        let paths = HighballPaths(home: dir), component = component(server)
        let manifest = try EngineManifest.load(from: URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appending(path: "spike/engine-manifest.json"))
        let bottle = Bottle(url: dir.appending(path: "bottle"), settings: BottleSettings(name: "t", engineID: manifest.id))
        let recipe = Recipe(id: "tool", kind: .tweak, title: "Tool", requires: nil, renderer: nil,
                            steps: [.installer(url: component.url, sha256: component.sha256, arguments: [], label: "tool", slow: nil, okExitCodes: nil)],
                            knownIssues: [], lastVerified: nil)
        let work = Task {
            var runner = RecipeRunner(paths: paths, engine: InstalledEngine(manifest: manifest, root: paths.engines.appending(path: manifest.id)), bottle: bottle)
            return try await runner.apply(recipe)
        }
        let arrived = { try FileManager.default.contentsOfDirectory(at: paths.downloads, includingPropertiesForKeys: nil).contains { try Data(contentsOf: $0).count >= 2_000_000 } }
        for _ in 0..<500 where (try? arrived()) != true { try await Task.sleep(for: .milliseconds(20)) }
        work.cancel()
        let error = await error { _ = try await work.value }
        XCTAssertTrue(error is CancellationError, "\(String(describing: error))")
    }

    func testCancelledBeforeItStarts() async throws {
        let server = try LocalServer { [body] _, _, send in send(head(200, length: body.count)); send(body) }
        for _ in 0..<50 {
            let work = Task { try await self.fetch(server) }
            work.cancel()
            let error = await error { _ = try await work.value }
            XCTAssertTrue(error is CancellationError || (error as? URLError)?.code == .cancelled, "\(String(describing: error))")
        }
    }

    func testFollowsARedirect() async throws {
        let server = try LocalServer { [body] _, request, send in
            if request.hasPrefix("GET /moved ") { send(head(302, length: 0, extra: "Location: /file\r\n")) } else { send(head(200, length: body.count)); send(body) }
        }
        try await fetch(server, path: "moved")
        XCTAssertEqual(try Data(contentsOf: partial), body)
        XCTAssertEqual(server.requests, 2)

        let gone = try LocalServer { _, request, send in
            send(request.hasPrefix("GET /moved ") ? head(302, length: 0, extra: "Location: /signed?token=1\r\n") : head(404, length: 0))
        }
        let error = await error { try await self.fetch(gone, path: "moved") }
        XCTAssertEqual((error as? HighballError)?.description, HighballError.invalid("HTTP 404 for \(gone.url("moved").absoluteString)").description, "names the address asked for, not where it led")
    }

    func testUnknownLengthReportsZeroTotal() async throws {
        let server = try LocalServer { [body] _, _, send in
            send(Data("HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\nConnection: close\r\n\r\n".utf8))
            for start in stride(from: 0, to: body.count, by: 1_000_000) {
                send(Data("\(String(1_000_000, radix: 16))\r\n".utf8)); send(body.dropFirst(start).prefix(1_000_000)); send(Data("\r\n".utf8))
            }
            send(Data("0\r\n\r\n".utf8))
        }
        let progress = try await fetch(server)
        XCTAssertEqual(try Data(contentsOf: partial), body)
        XCTAssertEqual(progress.last, Progress(received: 5_000_000, total: 0))
    }

    func testEmptyBody() async throws {
        let server = try LocalServer { _, _, send in send(head(200, length: 0)) }
        let progress = try await fetch(server)
        XCTAssertEqual(try Data(contentsOf: partial), Data())
        XCTAssertEqual(progress, [Progress(received: 0, total: 0)])
    }

    func testStalledConnectionTimesOut() async throws {
        let server = try LocalServer { [body] _, _, send in
            send(head(200, length: body.count)); send(body.prefix(3_000_000)); Thread.sleep(forTimeInterval: 4)
        }
        let error = await error { try await self.fetch(server, timeout: 1) }
        XCTAssertEqual((error as? URLError)?.code, .timedOut)
        XCTAssertGreaterThanOrEqual(try Data(contentsOf: partial).count, 2_000_000)
    }

    func testFailedWriteIsReported() async throws {
        // A file-size limit just past a sparse 1 GB partial fails the write part way, as a full
        // disk would, and no other file this process writes is near it.
        let have: UInt64 = 1 << 30
        FileManager.default.createFile(atPath: partial.path, contents: nil)
        let handle = try FileHandle(forWritingTo: partial)
        try handle.truncate(atOffset: have)
        try handle.close()
        var old = rlimit()
        getrlimit(RLIMIT_FSIZE, &old)
        var limited = rlimit(rlim_cur: have + 100_000, rlim_max: old.rlim_max)
        let oldSignal = signal(SIGXFSZ, SIG_IGN)
        setrlimit(RLIMIT_FSIZE, &limited)
        defer { setrlimit(RLIMIT_FSIZE, &old); signal(SIGXFSZ, oldSignal) }

        let server = try LocalServer { [body] _, _, send in send(head(206, length: body.count)); send(body) }
        let error = await error { try await self.fetch(server) }
        XCTAssertEqual((error as? CocoaError)?.code, .fileWriteUnknown, "\(String(describing: error))")
    }
}

private struct Progress: Equatable { var received: Int64, total: Int64 }

private func head(_ status: Int, length: Int, etag: String? = nil, extra: String = "") -> Data {
    Data("HTTP/1.1 \(status) X\r\nContent-Length: \(length)\r\nConnection: close\r\n\(etag.map { "ETag: \($0)\r\n" } ?? "")\(extra)\r\n".utf8)
}

private final class Locked<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: Value
    init(_ value: Value) { stored = value }
    var value: Value { lock.withLock { stored } }
    func update(_ change: (inout Value) -> Void) { lock.withLock { change(&stored) } }
}

/// One request per connection: `reply` gets the request's number (from 1), its text and a way to
/// send bytes, and the connection closes when it returns.
private final class LocalServer: Sendable {
    typealias Reply = @Sendable (Int, String, (Data) -> Void) -> Void
    private let listener: Int32
    private let port: UInt16
    private let count = Locked(0)
    var requests: Int { count.value }

    init(_ reply: @escaping Reply) throws {
        listener = socket(AF_INET, SOCK_STREAM, 0)
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        var size = socklen_t(MemoryLayout<sockaddr_in>.size)
        let listening = withUnsafeMutablePointer(to: &address) { [listener] in
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(listener, $0, size) == 0 && listen(listener, 16) == 0 && getsockname(listener, $0, &size) == 0
            }
        }
        guard listening else { throw POSIXError(.EADDRNOTAVAIL) }
        port = UInt16(bigEndian: address.sin_port)
        Thread.detachNewThread { [listener, count] in
            while case let client = accept(listener, nil, nil), client >= 0 {
                Thread.detachNewThread {
                    defer { close(client) }
                    var on: Int32 = 1
                    setsockopt(client, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
                    var request = Data(), buffer = [UInt8](repeating: 0, count: 4096)
                    while request.range(of: Data("\r\n\r\n".utf8)) == nil {
                        let got = read(client, &buffer, buffer.count)
                        guard got > 0 else { return }
                        request.append(contentsOf: buffer[..<got])
                    }
                    var number = 0
                    count.update { $0 += 1; number = $0 }
                    reply(number, String(decoding: request, as: UTF8.self)) { data in
                        data.withUnsafeBytes { bytes in
                            var sent = 0
                            while sent < bytes.count {
                                let wrote = write(client, bytes.baseAddress! + sent, bytes.count - sent)
                                guard wrote > 0 else { return }
                                sent += wrote
                            }
                        }
                    }
                }
            }
        }
    }

    deinit { close(listener) }

    func url(_ path: String) -> URL { URL(string: "http://127.0.0.1:\(port)/\(path)")! }
}
