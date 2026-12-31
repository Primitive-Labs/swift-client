import XCTest
@testable import JsBaoClient

/// #6253 behaviors 30 (live half) and 32 and edge case E14 — blobs over
/// 10 MB in the Swift client, against the dev server.
///
/// `uploadSigned` on both namespaces stores 12 MiB through a 100 MiB slot
/// (the door stores it only with `X-Blob-Sha256`). Through `Db3BlobContext`,
/// a 12 MiB upload lands and its own copy is dropped; `read` returns its
/// bytes and keeps no copy, also for a response that declares no length (a
/// compressible type the dev server sends compressed); `prefetch` skips it.
final class Db3BlobLargeLiveTests: XCTestCase {
    private var ctx: TestContext!
    private var live: RecordLogLiveApp!
    private var owner: JsBaoClient!
    private var functionKey = ""
    private static let mib = 1024 * 1024

    private static let bundle = """
    export default async function (input, ctx) {
      let fn = ctx.api;
      for (const part of input.call.split(".")) fn = fn[part];
      return await fn(input.args);
    }
    """

    private struct Minted: Decodable, Sendable {
        let url: String
        let blobId: String
    }

    override func setUp() async throws {
        ctx = TestContext()
        try await ctx.initialize()
        live = try RecordLogLiveApp(ctx: ctx, app: try await ctx.createTestApp(name: "swift-db3-blob-large-6253"))
        owner = try await live.client("owner", models: [])
        functionKey = "db3-blob-large-6253-\(UUID().uuidString.prefix(8).lowercased())"
        try await ctx.pushFunction(appId: live.app.appId, functionKey: functionKey, bundle: Self.bundle)
    }

    override func tearDown() async throws {
        await live?.destroy()
        await ctx?.cleanup()
    }

    private func call<T: Decodable & Sendable>(_ name: String, _ args: [String: JSONValue], as _: T.Type = T.self) async throws -> T {
        let result: FunctionResult<JSONValue> = try await owner.functions.invoke(
            functionKey, input: JSONValue.object(["call": .string(name), "args": .object(args)]), timeout: 60
        )
        guard result.failure == nil, let output = result.output else {
            throw TestSetupError("\(name) failed: \(String(describing: result.failure))")
        }
        return try JSONDecoder().decode(T.self, from: JSONEncoder().encode(output))
    }

    private func local(_ minted: Minted) throws -> Minted {
        let parsed = try XCTUnwrap(URLComponents(string: minted.url))
        var url = try XCTUnwrap(URLComponents(string: TestConfig.httpUrl))
        url.percentEncodedPath = parsed.percentEncodedPath
        return Minted(url: try XCTUnwrap(url.string), blobId: minted.blobId)
    }

    /// A db3 the app holds, which only the console creates (#6968).
    private func appHeldDb3() async throws -> String {
        var request = URLRequest(url: try XCTUnwrap(URL(string: "\(TestConfig.httpUrl)/app/\(live.app.appId)/api/db3")))
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("Bearer \(live.app.consoleJWT)", forHTTPHeaderField: "Authorization")
        request.setValue(TestConfig.globalAdminAppId, forHTTPHeaderField: "X-Global-Admin-App-Id")
        request.httpBody = try JSONSerialization.data(withJSONObject: ["title": "Swift 6253", "custodian": "app"])
        let (data, response) = try await URLSession(configuration: .ephemeral).data(for: request)
        XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 201)
        let body = try XCTUnwrap(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        return try XCTUnwrap(body["id"] as? String)
    }

    private static func bytes(_ count: Int, seed: UInt8) -> Data {
        var data = Data(count: count)
        data.withUnsafeMutableBytes { raw in
            let buffer = raw.bindMemory(to: UInt8.self)
            for i in stride(from: 0, to: count, by: 4096) { buffer[i] = UInt8(truncatingIfNeeded: i / 4096) &+ seed }
        }
        return data
    }

    // MARK: - Behavior 30

    func testUploadSignedStores12MiBThroughASlotOfEitherKind() async throws {
        let data = Self.bytes(12 * Self.mib, seed: 3)
        let bucketId = try await ctx.createBlobBucket(appId: live.app.appId, params: CreateBlobBucketParams(
            bucketKey: "swift6253-\(ULID.generate().lowercased())", name: "Swift 6253", ttlTier: .permanent, preset: .authenticated
        )).bucketId
        let db3Id = try await appHeldDb3()
        let body: JSONValue = .object(["maxBytes": .number(Double(100 * Self.mib)), "contentType": .string("application/octet-stream"), "filename": .string("big.bin")])

        let bucketSlot = try local(try await call("blobBuckets.signedUploadUrl", ["bucketId": .string(bucketId), "body": body]))
        let stored: BucketSignedUploadResult = try await owner.blobBuckets.uploadSigned(url: bucketSlot.url, data: data)
        XCTAssertEqual(stored.blobId, bucketSlot.blobId)
        XCTAssertEqual(stored.numBytes, 12 * Self.mib)

        let db3Slot = try local(try await call("db3.blobs.signedUploadUrl", ["db3Id": .string(db3Id), "body": body]))
        let db3Stored: Db3SignedUploadResult = try await owner.db3.uploadSigned(url: db3Slot.url, data: data)
        XCTAssertEqual(db3Stored.blobId, db3Slot.blobId)
        XCTAssertEqual(db3Stored.numBytes, 12 * Self.mib)
    }

    // MARK: - Behavior 32, E14

    func testA12MiBDb3BlobLandsAndIsReadAndPrefetchedWithoutACopy() async throws {
        let db3Id = try await createdOnServer(owner, title: "Large 6253").id
        let blobs = owner.db3.blobs(db3Id)
        let data = Self.bytes(12 * Self.mib, seed: 5)
        let uploaded = try await blobs.upload(data: data, options: BlobUploadSourceOptions(filename: "big.bin", contentType: "application/octet-stream"))
        try await eventually(timeout: 120, description: "the upload lands and its own copy is dropped") {
            let pending = await blobs.uploadsAsync()
            let copy = await self.owner.blobManager.localCopy(family: .db3, documentId: db3Id, blobId: uploaded.blobId, disposition: .inline)
            return pending.isEmpty && copy == nil
        }
        let meta = try await blobs.get(blobId: uploaded.blobId)
        XCTAssertEqual(meta.numBytes, 12 * Self.mib)

        let read = try await blobs.read(blobId: uploaded.blobId, force: true)
        XCTAssertEqual(read, data)
        let afterRead = await owner.blobManager.localCopy(family: .db3, documentId: db3Id, blobId: uploaded.blobId, disposition: .inline)
        XCTAssertNil(afterRead)

        try await blobs.prefetch(blobIds: [uploaded.blobId])
        let afterPrefetch = await owner.blobManager.localCopy(family: .db3, documentId: db3Id, blobId: uploaded.blobId, disposition: .inline)
        XCTAssertNil(afterPrefetch)
    }

    func testA12MiBDb3BlobWhoseResponseDeclaresNoLengthIsReadWithoutACopy() async throws {
        let db3Id = try await createdOnServer(owner, title: "Large text 6253").id
        let blobs = owner.db3.blobs(db3Id)
        let text = Data(String(repeating: "compressible text 6253 ", count: 12 * Self.mib / 23 + 1).utf8.prefix(12 * Self.mib))
        let uploaded = try await blobs.upload(data: text, options: BlobUploadSourceOptions(filename: "big.txt", contentType: "text/plain"))
        try await eventually(timeout: 120, description: "the upload lands") {
            await blobs.uploadsAsync().isEmpty
        }
        var probe = URLRequest(url: try XCTUnwrap(URL(string: try blobs.downloadUrl(blobId: uploaded.blobId))))
        probe.setValue("Bearer \(live.app.ownerJWT)", forHTTPHeaderField: "Authorization")
        probe.setValue(TestConfig.globalAdminAppId, forHTTPHeaderField: "X-Global-Admin-App-Id")
        probe.setValue("gzip", forHTTPHeaderField: "Accept-Encoding")
        let (_, probed) = try await URLSession(configuration: .ephemeral).data(for: probe)
        XCTAssertNil((probed as? HTTPURLResponse)?.value(forHTTPHeaderField: "Content-Length"), "the response declares no length")

        let read = try await blobs.read(blobId: uploaded.blobId, force: true)
        XCTAssertEqual(read, text)
        let copy = await owner.blobManager.localCopy(family: .db3, documentId: db3Id, blobId: uploaded.blobId, disposition: .inline)
        XCTAssertNil(copy)
    }
}
