import XCTest
@testable import JsBaoClient

/// #6686 behavior 43 (hermetic) — a db3 share link on the Swift client.
///
/// `parseDb3Link(_:)` splits `<db3Id>.<key>`; `rotateLink()` is
/// `POST /db3/:id/link-access/rotate`; after `client.db3.useLink(_:)` every
/// request the client sends to the app API for that db3 carries
/// `X-Db3-Link-Key` (the db3 calls, a blob download, a blob upload, the
/// index-model download), and its `record.open` carries `linkKey`. Nothing
/// is sent for another db3, after `forgetLink(_:)`, or under another user.
final class Db3ShareLinkHermeticTests: XCTestCase {

    private static let key = "AbCdEfGhIjKlMnOpQrStUvWxYz0123456789-_AbCdE"
    private static let db3Id = "01DB3SHARELINK0000000000"
    private static var link: String { "\(db3Id).\(key)" }

    private var api: LoopbackAPIServer!
    private var clients: [JsBaoClient] = []

    override func setUp() async throws {
        api = try LoopbackAPIServer(responder: { request in
            let path = request.apiPathOnly
            if path.hasSuffix("/link-access/rotate") {
                return .json(#"{"documentId":"\#(Self.db3Id)","linkAccess":"reader","linkKeyed":true,"link":"\#(Self.db3Id).\#(String(repeating: "z", count: 43))"}"#)
            }
            return .json("{}")
        })
    }

    override func tearDown() async throws {
        for client in clients { await client.destroy() }
        clients = []
        api.stop()
    }

    private func client(userId: String = "user-link") throws -> JsBaoClient {
        let url = try api.start()
        let client = JsBaoClient(options: JsBaoClientOptions(
            apiUrl: url, wsUrl: "ws://127.0.0.1:9", appId: "share-link-hermetic",
            token: makeTestJwt(userId: userId), offline: false, logLevel: .none, storageConfig: .memory, autoNetwork: false
        ))
        clients.append(client)
        return client
    }

    private func requests(_ suffix: String) -> [LoopbackAPIServer.Request] {
        api.requests.filter { $0.apiPathOnly.hasSuffix(suffix) }
    }

    // MARK: - parseDb3Link

    func testParseDb3LinkSplitsTheLastFortyFourCharacters() throws {
        let parts = try parseDb3Link(Self.link)
        XCTAssertEqual(parts.db3Id, Self.db3Id)
        XCTAssertEqual(parts.key, Self.key)
        // An id that itself contains a dot.
        let dotted = try parseDb3Link("a.b.\(Self.key)")
        XCTAssertEqual(dotted.db3Id, "a.b")
        XCTAssertEqual(dotted.key, Self.key)
        for bad in ["", Self.db3Id, ".\(Self.key)", "\(Self.db3Id).\(Self.key.dropLast())", "\(Self.db3Id).\(Self.key.dropLast())=", "\(Self.db3Id)/\(Self.key)"] {
            XCTAssertThrowsError(try parseDb3Link(bad), bad) { error in
                XCTAssertEqual((error as? JsBaoError)?.code, .invalidArgument, bad)
            }
        }
    }

    // MARK: - rotateLink

    func testRotateLinkPostsToTheRotateRouteAndAnswersTheLink() async throws {
        let client = try client()
        let rotated = try await client.db3.permissions(Self.db3Id).rotateLink()
        XCTAssertEqual(rotated.linkKeyed, true)
        XCTAssertEqual(rotated.link, "\(Self.db3Id).\(String(repeating: "z", count: 43))")
        let sent = try XCTUnwrap(requests("/link-access/rotate").last)
        XCTAssertEqual(sent.method, "POST")
        XCTAssertEqual(sent.apiPathOnly, "/db3/\(Self.db3Id)/link-access/rotate")
    }

    // MARK: - The header

    func testAfterUseLinkEveryDb3RequestCarriesTheKey() async throws {
        let client = try client()
        let used = try client.db3.useLink(Self.link)
        XCTAssertEqual(used.db3Id, Self.db3Id)

        _ = try? await client.db3.get(Self.db3Id)
        _ = try? await client.db3.blobs(Self.db3Id).get(blobId: "blob-1")
        _ = try? await client.db3.indexes.fetchModel(Self.db3Id, name: "vec")
        _ = try? await client.db3.blobs(Self.db3Id).upload(data: Data("hi".utf8), options: BlobUploadSourceOptions())
        _ = try? await client.db3.get("01OTHERDB300000000000000")

        XCTAssertEqual(try XCTUnwrap(requests("/db3/\(Self.db3Id)").last).header("X-Db3-Link-Key"), Self.key, "db3.get")
        XCTAssertEqual(try XCTUnwrap(requests("/blobs/blob-1").last).header("X-Db3-Link-Key"), Self.key, "blob metadata")
        XCTAssertEqual(try XCTUnwrap(requests("/indexes/vec/model").last).header("X-Db3-Link-Key"), Self.key, "index-model download")
        let upload = try XCTUnwrap(api.requests.last { $0.method == "PUT" && $0.apiPathOnly.contains("/blobs/") }, "a blob upload request")
        XCTAssertEqual(upload.header("X-Db3-Link-Key"), Self.key, "blob upload")
        XCTAssertNil(try XCTUnwrap(requests("/db3/01OTHERDB300000000000000").last).header("X-Db3-Link-Key"), "another db3")

        let download = try client.db3.blobs(Self.db3Id).downloadRequest(blobId: "blob-1")
        XCTAssertEqual(download.value(forHTTPHeaderField: "X-Db3-Link-Key"), Self.key, "blob byte download")
        XCTAssertFalse(download.url?.absoluteString.contains(Self.key) ?? true, "never in a URL")
        _ = try? await client.db3.blobs(Self.db3Id).read(blobId: "blob-2")
        XCTAssertEqual(try XCTUnwrap(requests("/blobs/blob-2/download").last).header("X-Db3-Link-Key"), Self.key, "blob read")

        for request in api.requests {
            XCTAssertFalse(request.path.contains(Self.key), "no URL carries the key: \(request.path)")
        }
    }

    func testForgetLinkStopsTheHeader() async throws {
        let client = try client()
        _ = try client.db3.useLink(Self.link)
        client.db3.forgetLink(Self.db3Id)
        _ = try? await client.db3.get(Self.db3Id)
        XCTAssertNil(try XCTUnwrap(requests("/db3/\(Self.db3Id)").last).header("X-Db3-Link-Key"))
    }

    func testUseLinkRefusesAStringThatIsNotALink() throws {
        let client = try client()
        XCTAssertThrowsError(try client.db3.useLink(Self.db3Id)) { error in
            XCTAssertEqual((error as? JsBaoError)?.code, .invalidArgument)
        }
    }

    // MARK: - The frame

    func testRecordOpenCarriesTheKeyAndOtherFramesDoNot() async throws {
        let client = try client()
        _ = try client.db3.useLink(Self.link)
        let frames = LockedBox<[String]>([])
        client.recordLogFrameSentForTest = { text in frames.value.append(text) }
        let connection = client.recordLogConnection
        connection.send(["type": "record.open", "documentId": .string(Self.db3Id), "writer": "w1"])
        connection.send(["type": "record.entries", "documentId": .string(Self.db3Id)])
        connection.send(["type": "record.open", "documentId": "01OTHERDB300000000000000", "writer": "w2"])
        let deadline = Date().addingTimeInterval(5)
        while frames.value.count < 3, Date() < deadline { try await Task.sleep(nanoseconds: 20_000_000) }
        let sent = frames.value.compactMap { JSONValue(jsonText: $0) }
        XCTAssertEqual(sent.count, 3)
        XCTAssertEqual(sent[0]["linkKey"]?.stringValue, Self.key)
        XCTAssertNil(sent[1]["linkKey"])
        XCTAssertNil(sent[2]["linkKey"])
    }

    // MARK: - The key store

    func testAKeyIsAnsweredOnlyToTheUserItWasRememberedFor() {
        let user = LockedBox<String?>("alice")
        let keys = Db3LinkKeys(identity: { user.value })
        keys.remember(Self.db3Id, key: Self.key)
        XCTAssertEqual(keys.headers(forPath: "/db3/\(Self.db3Id)/records"), ["X-Db3-Link-Key": Self.key])
        XCTAssertEqual(keys.headers(forPath: "/db3/\(Self.db3Id)"), ["X-Db3-Link-Key": Self.key])
        XCTAssertEqual(keys.headers(forPath: "/db3/\(Self.db3Id)?x=1"), ["X-Db3-Link-Key": Self.key])
        XCTAssertEqual(keys.headers(forPath: "/documents/\(Self.db3Id)"), [:])
        user.value = "bob"
        XCTAssertNil(keys.key(for: Self.db3Id), "another user's key is never sent")
        user.value = "alice"
        XCTAssertNil(keys.key(for: Self.db3Id), "and is forgotten once another user was seen")
        keys.remember(Self.db3Id, key: Self.key)
        keys.clear()
        XCTAssertNil(keys.key(for: Self.db3Id))
    }

    /// Finding 6686-22: every identity change settles the store, a cleared
    /// token included, so a return to the user who remembered a key never
    /// brings it back, whether or not its db3 was read in between.
    func testAnIdentityChangeForgetsAnotherUsersKeysWithoutARead() {
        let user = LockedBox<String?>("alice")
        let keys = Db3LinkKeys(identity: { user.value })
        keys.remember(Self.db3Id, key: Self.key)
        user.value = nil
        keys.settle(nil)
        user.value = "alice"
        keys.settle("alice")
        XCTAssertNil(keys.key(for: Self.db3Id), "a token cleared and alice back: her key is gone")

        keys.remember(Self.db3Id, key: Self.key)
        user.value = "bob"
        keys.settle("bob")
        user.value = "alice"
        keys.settle("alice")
        XCTAssertNil(keys.key(for: Self.db3Id), "an account switch and back, with no read between: the key is gone")

        // A key remembered while no user was known becomes the next user's.
        user.value = nil
        keys.remember(Self.db3Id, key: Self.key)
        user.value = "carol"
        keys.settle("carol")
        XCTAssertEqual(keys.key(for: Self.db3Id), Self.key)
    }

    func testUpdateTokenNilAndBackForgetsTheKeyOnTheClient() async throws {
        let client = try client(userId: "user-link")
        _ = try client.db3.useLink(Self.link)
        client.updateToken(nil)
        client.updateToken(makeTestJwt(userId: "user-link"))
        _ = try? await client.db3.get(Self.db3Id)
        XCTAssertNil(try XCTUnwrap(requests("/db3/\(Self.db3Id)").last).header("X-Db3-Link-Key"), "a cleared token forgot the key")

        _ = try client.db3.useLink(Self.link)
        client.updateToken(makeTestJwt(userId: "user-other"))
        client.updateToken(makeTestJwt(userId: "user-link"))
        _ = try? await client.db3.get(Self.db3Id)
        XCTAssertNil(try XCTUnwrap(requests("/db3/\(Self.db3Id)").last).header("X-Db3-Link-Key"), "an account switch forgot the key")
    }

    /// Finding 6686-23: a `record.open` queued under one user and dispatched
    /// after another user's identity is in force carries no key of the first.
    func testAnOpenQueuedBeforeAnIdentityChangeCarriesNoKeyOfTheEarlierUser() async throws {
        let user = LockedBox<String?>("alice")
        let keys = Db3LinkKeys(identity: { user.value })
        keys.remember(Self.db3Id, key: Self.key)
        let (gate, open) = AsyncStream.makeStream(of: Void.self)
        let gateBox = LockedBox<AsyncStream<Void>?>(gate)
        let frames = LockedBox<[String]>([])
        let connection = RecordLogSocketConnection(
            send: { text in
                // The first frame holds the lane until the test opens the gate.
                if let gate = gateBox.value {
                    gateBox.value = nil
                    for await _ in gate { break }
                }
                frames.value.append(text)
            },
            isOpen: { true },
            outgoing: { frame in keys.outgoing(frame) }
        )
        connection.send(["type": "record.entries", "documentId": "01OTHERDB300000000000000"])
        connection.send(["type": "record.open", "documentId": .string(Self.db3Id), "writer": "w1"])
        try await Task.sleep(nanoseconds: 100_000_000)
        user.value = "bob"
        open.yield(())
        let deadline = Date().addingTimeInterval(5)
        while frames.value.count < 2, Date() < deadline { try await Task.sleep(nanoseconds: 20_000_000) }
        let sent = frames.value.compactMap { JSONValue(jsonText: $0) }
        XCTAssertEqual(sent.count, 2)
        XCTAssertEqual(sent[1]["type"]?.stringValue, "record.open")
        XCTAssertNil(sent[1]["linkKey"], "alice's key never goes out under bob")
        XCTAssertFalse(frames.value.joined().contains(Self.key))
    }

    func testARefusedOpenForgetsTheKeyItPresented() {
        let keys = Db3LinkKeys(identity: { "alice" })
        keys.remember(Self.db3Id, key: Self.key)
        let open = keys.outgoing(["type": "record.open", "documentId": .string(Self.db3Id)])
        XCTAssertEqual(open["linkKey"]?.stringValue, Self.key)
        // A refusal of an open that presented an older key keeps the newer one.
        keys.remember(Self.db3Id, key: String(repeating: "n", count: 43))
        keys.openRefused(Self.db3Id)
        XCTAssertEqual(keys.key(for: Self.db3Id), String(repeating: "n", count: 43))
        _ = keys.outgoing(["type": "record.open", "documentId": .string(Self.db3Id)])
        keys.openRefused(Self.db3Id)
        XCTAssertNil(keys.key(for: Self.db3Id), "a dead link is presented once")
    }
}
