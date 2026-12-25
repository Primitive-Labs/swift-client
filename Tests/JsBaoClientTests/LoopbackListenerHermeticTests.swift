import Foundation
import Network
import XCTest

/// #7323 — the Swift test harnesses listen on 127.0.0.1 only.
///
/// `NWListener(using:on:)` listens on every interface even when clients are
/// handed a `127.0.0.1` URL. Each loopback helper builds its listener through
/// `NWListener.loopbackOnly`, and these tests read where each one is actually
/// listening from the kernel's socket table (`lsof`, which opens no connection
/// and so reaches no network).
final class LoopbackListenerHermeticTests: XCTestCase {
    /// The local addresses this process listens on at `port`, as `lsof`
    /// prints them (`127.0.0.1:54321`, or `*:54321` for every interface).
    private func listeningAddresses(port: UInt16) throws -> [String] {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/sbin/lsof")
        process.arguments = ["-nP", "-a", "-p", String(getpid()), "-iTCP:\(port)", "-sTCP:LISTEN", "-Fn"]
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        try process.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        let output = String(decoding: data, as: UTF8.self)
        return output.split(separator: "\n").filter { $0.hasPrefix("n") }.map { String($0.dropFirst()) }
    }

    private func assertLoopbackOnly(_ name: String, port: UInt16, file: StaticString = #filePath, line: UInt = #line) throws {
        XCTAssertNotEqual(port, 0, "\(name) reported no port", file: file, line: line)
        let addresses = try listeningAddresses(port: port)
        XCTAssertEqual(addresses, ["127.0.0.1:\(port)"], "\(name) listens on \(addresses)", file: file, line: line)
    }

    func testEveryLoopbackHelperListensOn127001Only() throws {
        let http = try LoopbackHTTPServer(body: Data("ok".utf8))
        _ = try http.start()
        defer { http.stop() }
        try assertLoopbackOnly("LoopbackHTTPServer", port: http.port)

        let api = try LoopbackAPIServer(responder: { _ in .json("{}") })
        _ = try api.start()
        defer { api.stop() }
        try assertLoopbackOnly("LoopbackAPIServer", port: api.port)

        let paced = try LoopbackPacedHTTPServer { _ in [] }
        _ = try paced.start()
        defer { paced.stop() }
        try assertLoopbackOnly("LoopbackPacedHTTPServer", port: paced.port)

        let ws = try LoopbackWebSocketServer()
        _ = try ws.start()
        defer { ws.stop() }
        try assertLoopbackOnly("LoopbackWebSocketServer", port: ws.port)

        let relay = try LoopbackTCPRelay(target: "http://127.0.0.1:\(api.port)")
        _ = try relay.start()
        defer { relay.stop() }
        try assertLoopbackOnly("LoopbackTCPRelay", port: relay.port)
    }

    func testALoopbackOnlyListenerIsReachedOn127001() throws {
        let server = try LoopbackHTTPServer(body: Data("hello".utf8))
        let url = try server.start()
        defer { server.stop() }
        XCTAssertEqual(url.host, "127.0.0.1")

        let done = expectation(description: "response")
        let body = LockedBox<String?>(nil)
        URLSession.shared.dataTask(with: url) { data, _, _ in
            body.value = data.map { String(decoding: $0, as: UTF8.self) }
            done.fulfill()
        }.resume()
        wait(for: [done], timeout: 10)
        XCTAssertEqual(body.value, "hello")
    }
}
