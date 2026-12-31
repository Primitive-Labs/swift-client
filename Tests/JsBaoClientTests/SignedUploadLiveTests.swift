import XCTest
@testable import JsBaoClient

/// #6252 (project `blob-api-unification` phase 6, criterion 10) —
/// `uploadSigned(url:data:contentType:)` on `client.blobBuckets` and
/// `client.db3`, against the dev server.
///
/// Behaviors 12–15 and edge case E3. A server function the test pushes mints
/// each URL (`blobBuckets.signedUploadUrl`, `db3.blobs.signedUploadUrl`) and
/// reads the stored blob back. Every request a method sends passes through a
/// test-only forwarding recorder around the sender's one network call: the
/// recorder keeps the `URLRequest` and forwards it to the real
/// `NetworkSession`, so every answer is the server's.
final class SignedUploadLiveTests: XCTestCase {
    private var ctx: TestContext!
    private var live: RecordLogLiveApp!
    private var owner: JsBaoClient!
    private var functionKey = ""

    /// Runs one `ctx.api` call by its dotted name; a bytes answer comes back as `{ bytesB64 }`.
    private static let bundle = """
    export default async function (input, ctx) {
      let fn = ctx.api;
      for (const part of input.call.split(".")) fn = fn[part];
      const value = await fn(input.args);
      if (value instanceof Uint8Array) {
        let bin = "";
        for (const b of value) bin += String.fromCharCode(b);
        return { bytesB64: btoa(bin) };
      }
      return value;
    }
    """

    private struct Minted: Decodable, Sendable {
        let url: String
        let token: String
        let blobId: String
    }

    private struct Stored: Decodable, Sendable {
        let blobId: String
        let numBytes: Int
    }

    private struct Bytes: Decodable, Sendable {
        let bytesB64: String
    }

    override func setUp() async throws {
        ctx = TestContext()
        try await ctx.initialize()
        live = try RecordLogLiveApp(ctx: ctx, app: try await ctx.createTestApp(name: "swift-signed-upload-6252"))
        owner = try await live.client("owner", models: [])
        functionKey = "signed-upload-6252-\(UUID().uuidString.prefix(8).lowercased())"
        try await ctx.pushFunction(appId: live.app.appId, functionKey: functionKey, bundle: Self.bundle)
    }

    override func tearDown() async throws {
        await live?.destroy()
        await ctx?.cleanup()
    }

    // MARK: - Helpers

    /// One `ctx.api` call in the pushed function, invoked by the owner.
    private func call<T: Decodable & Sendable>(_ name: String, _ args: [String: JSONValue], as _: T.Type = T.self) async throws -> T {
        let result: FunctionResult<JSONValue> = try await owner.functions.invoke(
            functionKey, input: JSONValue.object(["call": .string(name), "args": .object(args)]), timeout: 60
        )
        guard result.failure == nil, let output = result.output else {
            throw TestSetupError("\(name) failed: \(String(describing: result.failure))")
        }
        return try JSONDecoder().decode(T.self, from: JSONEncoder().encode(output))
    }

    private func bucket() async throws -> String {
        try await ctx.createBlobBucket(appId: live.app.appId, params: CreateBlobBucketParams(
            bucketKey: "swift6252-\(ULID.generate().lowercased())", name: "Swift 6252", ttlTier: .permanent, preset: .authenticated
        )).bucketId
    }

    /// A db3 the app holds, which only the console creates (#6968).
    private func appHeldDb3() async throws -> String {
        var request = URLRequest(url: try XCTUnwrap(URL(string: "\(TestConfig.httpUrl)/app/\(live.app.appId)/api/db3")))
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("Bearer \(live.app.consoleJWT)", forHTTPHeaderField: "Authorization")
        request.setValue(TestConfig.globalAdminAppId, forHTTPHeaderField: "X-Global-Admin-App-Id")
        request.httpBody = try JSONSerialization.data(withJSONObject: ["title": "Swift 6252", "custodian": "app"])
        let (data, response) = try await URLSession(configuration: .ephemeral).data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode
        let body = try XCTUnwrap(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(status, 201, "\(body)")
        return try XCTUnwrap(body["id"] as? String)
    }

    /// The minted URL on the test server.
    private func local(_ minted: Minted) throws -> Minted {
        let parsed = try XCTUnwrap(URLComponents(string: minted.url))
        var url = try XCTUnwrap(URLComponents(string: TestConfig.httpUrl))
        url.percentEncodedPath = parsed.percentEncodedPath
        return Minted(url: try XCTUnwrap(url.string), token: minted.token, blobId: minted.blobId)
    }

    private func bucketSlot(_ bucketId: String, contentType: String = "text/plain") async throws -> Minted {
        try local(try await call("blobBuckets.signedUploadUrl", [
            "bucketId": .string(bucketId),
            "body": .object(["maxBytes": .number(64), "contentType": .string(contentType), "filename": .string("slot.txt")]),
        ]))
    }

    private func db3Slot(_ db3Id: String) async throws -> Minted {
        try local(try await call("db3.blobs.signedUploadUrl", [
            "db3Id": .string(db3Id),
            "body": .object(["maxBytes": .number(64), "contentType": .string("text/plain"), "filename": .string("slot.txt")]),
        ]))
    }

    private func bucketBytes(_ bucketId: String, _ blobId: String) async throws -> String {
        let bytes: Bytes = try await call("blobBuckets.download", ["bucketId": .string(bucketId), "blobId": .string(blobId)])
        return String(data: try XCTUnwrap(Data(base64Encoded: bytes.bytesB64)), encoding: .utf8) ?? ""
    }

    private func db3Bytes(_ db3Id: String, _ blobId: String) async throws -> String {
        let bytes: Bytes = try await call("db3.blobs.download", ["db3Id": .string(db3Id), "blobId": .string(blobId)])
        return String(data: try XCTUnwrap(Data(base64Encoded: bytes.bytesB64)), encoding: .utf8) ?? ""
    }

    /// Record every request either method of `client` sends, and forward it.
    private func record(_ client: JsBaoClient) -> LockedBox<[URLRequest]> {
        let sent = LockedBox<[URLRequest]>([])
        let intercept: SignedUploadSender.Intercept = { request, send in
            sent.withValue { $0.append(request) }
            return try await send(request)
        }
        client.blobBuckets.signedUploads.interceptSendForTest(intercept)
        client.db3.signedUploads.interceptSendForTest(intercept)
        return sent
    }

    private func signedIn() async throws -> JsBaoClient {
        let user = try await ctx.createTestUser(appId: live.app.appId)
        return try await live.client("member-\(user.userId.prefix(6))", models: [], token: user.jwt)
    }

    private func thrown(_ body: () async throws -> Void) async -> Error? {
        do {
            try await body()
            return nil
        } catch {
            return error
        }
    }

    // MARK: - Behavior 12

    func testTheBucketMethodSendsOneCredentialLessPutFromASignedOutAndASignedInClient() async throws {
        let signedOut = await live.signedOutClient("out", models: [])
        for client in [signedOut, try await signedIn()] {
            let sent = record(client)
            let bucketId = try await bucket()
            let minted = try await bucketSlot(bucketId)
            let result: BucketSignedUploadResult = try await client.blobBuckets.uploadSigned(url: minted.url, data: Data("swift bucket".utf8))
            XCTAssertEqual(result.blobId, minted.blobId)
            XCTAssertEqual(result.bucketId, bucketId)
            XCTAssertEqual(result.filename, "slot.txt")
            XCTAssertEqual(result.contentType, "text/plain")
            XCTAssertEqual(result.numBytes, 12)
            XCTAssertFalse(result.tokenId.isEmpty)
            XCTAssertFalse(result.createdAt.isEmpty)
            let requests = sent.value
            XCTAssertEqual(requests.count, 1)
            XCTAssertEqual(requests.first?.httpMethod, "PUT")
            XCTAssertEqual(requests.first?.url?.absoluteString, minted.url)
            XCTAssertEqual(requests.first?.value(forHTTPHeaderField: "Content-Type"), "text/plain")
            XCTAssertNil(requests.first?.value(forHTTPHeaderField: "Authorization"))
            XCTAssertNil(requests.first?.value(forHTTPHeaderField: "X-Blob-Uploader"))
            let stored: Stored = try await call("blobBuckets.get", ["bucketId": .string(bucketId), "blobId": .string(minted.blobId)])
            XCTAssertEqual(stored.numBytes, 12)
            let bytes = try await bucketBytes(bucketId, minted.blobId)
            XCTAssertEqual(bytes, "swift bucket")
        }
    }

    // MARK: - Behavior 13

    func testTheDb3MethodSendsOneCredentialLessPutFromASignedOutAndASignedInClient() async throws {
        let signedOut = await live.signedOutClient("out", models: [])
        for client in [signedOut, try await signedIn()] {
            let sent = record(client)
            let db3Id = try await appHeldDb3()
            let minted = try await db3Slot(db3Id)
            let result: Db3SignedUploadResult = try await client.db3.uploadSigned(url: minted.url, data: Data("swift db3".utf8))
            XCTAssertEqual(result.blobId, minted.blobId)
            XCTAssertEqual(result.filename, "slot.txt")
            XCTAssertEqual(result.contentType, "text/plain")
            XCTAssertEqual(result.numBytes, 9)
            let requests = sent.value
            XCTAssertEqual(requests.count, 1)
            XCTAssertEqual(requests.first?.httpMethod, "PUT")
            XCTAssertEqual(requests.first?.value(forHTTPHeaderField: "Content-Type"), "text/plain")
            XCTAssertNil(requests.first?.value(forHTTPHeaderField: "Authorization"))
            let bytes = try await db3Bytes(db3Id, minted.blobId)
            XCTAssertEqual(bytes, "swift db3")
        }
    }

    // MARK: - Behavior 14

    func testARefusalThrowsHttpErrorWithTheServersStatusAndCode() async throws {
        let client = await live.signedOutClient("out", models: [])
        let bucketId = try await bucket()
        let used = try await bucketSlot(bucketId)
        _ = try await client.blobBuckets.uploadSigned(url: used.url, data: Data("first".utf8))
        let second = await thrown { _ = try await client.blobBuckets.uploadSigned(url: used.url, data: Data("second".utf8)) }
        XCTAssertEqual((second as? HttpError)?.status, 409, "\(String(describing: second))")
        XCTAssertEqual((second as? HttpError)?.serverCode, "SIGNED_UPLOAD_ALREADY_USED")

        let typed = try await bucketSlot(bucketId)
        let mismatch = await thrown {
            _ = try await client.blobBuckets.uploadSigned(url: typed.url, data: Data("png?".utf8), contentType: "image/png")
        }
        XCTAssertEqual((mismatch as? HttpError)?.status, 415, "\(String(describing: mismatch))")
        XCTAssertEqual((mismatch as? HttpError)?.serverCode, "SIGNED_UPLOAD_TYPE_MISMATCH")

        let db3Id = try await appHeldDb3()
        let db3Used = try await db3Slot(db3Id)
        _ = try await client.db3.uploadSigned(url: db3Used.url, data: Data("first".utf8))
        let db3Second = await thrown { _ = try await client.db3.uploadSigned(url: db3Used.url, data: Data("second".utf8)) }
        XCTAssertEqual((db3Second as? HttpError)?.status, 409, "\(String(describing: db3Second))")
        XCTAssertEqual((db3Second as? HttpError)?.serverCode, "SIGNED_UPLOAD_ALREADY_USED")
    }

    // MARK: - Behavior 15

    func testOfflineBothMethodsThrowOfflineSendNothingQueueNothingAndTheUrlWorksOnceOnline() async throws {
        let client = try await signedIn()
        let sent = record(client)
        let bucketId = try await bucket()
        let bucketMinted = try await bucketSlot(bucketId)
        let db3Id = try await appHeldDb3()
        let db3Minted = try await db3Slot(db3Id)

        client.setNetworkMode(.offline)
        let bucketError = await thrown { _ = try await client.blobBuckets.uploadSigned(url: bucketMinted.url, data: Data("offline".utf8)) }
        XCTAssertEqual((bucketError as? JsBaoError)?.code, .offline, "\(String(describing: bucketError))")
        let db3Error = await thrown { _ = try await client.db3.uploadSigned(url: db3Minted.url, data: Data("offline".utf8)) }
        XCTAssertEqual((db3Error as? JsBaoError)?.code, .offline, "\(String(describing: db3Error))")
        XCTAssertTrue(sent.value.isEmpty)
        let bucketQueued = await client.blobBuckets.blobs(bucketId).uploadsAsync()
        XCTAssertTrue(bucketQueued.isEmpty)
        let db3Queued = await client.db3.blobs(db3Id).uploadsAsync()
        XCTAssertTrue(db3Queued.isEmpty)

        client.setNetworkMode(.online)
        let bucketResult = try await client.blobBuckets.uploadSigned(url: bucketMinted.url, data: Data("online".utf8))
        XCTAssertEqual(bucketResult.blobId, bucketMinted.blobId)
        let db3Result = try await client.db3.uploadSigned(url: db3Minted.url, data: Data("online".utf8))
        XCTAssertEqual(db3Result.blobId, db3Minted.blobId)
        XCTAssertEqual(sent.value.count, 2)
    }

    // MARK: - E3

    func testTheBucketMethodRefusesADb3UrlAndTheDb3MethodTakesEitherKind() async throws {
        let client = await live.signedOutClient("out", models: [])
        let sent = record(client)
        let db3Id = try await appHeldDb3()
        let db3Minted = try await db3Slot(db3Id)
        let refused = await thrown { _ = try await client.blobBuckets.uploadSigned(url: db3Minted.url, data: Data("wrong door".utf8)) }
        XCTAssertEqual((refused as? JsBaoError)?.code, .invalidArgument, "\(String(describing: refused))")
        XCTAssertTrue((refused as? JsBaoError)?.message.contains("client.db3.uploadSigned") ?? false)
        XCTAssertTrue(sent.value.isEmpty)
        let db3Result = try await client.db3.uploadSigned(url: db3Minted.url, data: Data("right door".utf8))
        XCTAssertEqual(db3Result.blobId, db3Minted.blobId)
        let db3Stored = try await db3Bytes(db3Id, db3Minted.blobId)
        XCTAssertEqual(db3Stored, "right door")

        let bucketId = try await bucket()
        let bucketMinted = try await bucketSlot(bucketId)
        let lenient: Db3SignedUploadResult = try await client.db3.uploadSigned(url: bucketMinted.url, data: Data("lenient".utf8))
        XCTAssertEqual(lenient.blobId, bucketMinted.blobId)
        XCTAssertEqual(lenient.numBytes, 7)
        let bucketStored = try await bucketBytes(bucketId, bucketMinted.blobId)
        XCTAssertEqual(bucketStored, "lenient")
    }
}
