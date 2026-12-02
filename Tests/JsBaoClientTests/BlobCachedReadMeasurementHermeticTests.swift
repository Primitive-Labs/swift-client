import XCTest
@testable import JsBaoClient

/// #6247 behavior 41 (a measurement, recorded, not asserted) — what a fresh
/// cached read of a db3 blob costs: the median of 1,000 reads of one cached
/// 1 MB copy. The same file runs against `main`'s manager and this branch's
/// so the two figures compare one machine's reads.
///
/// Skipped unless `BLOB_CACHE_MEASUREMENTS=1`.
final class BlobCachedReadMeasurementHermeticTests: XCTestCase {

    override func setUpWithError() throws {
        try super.setUpWithError()
        try XCTSkipUnless(
            ProcessInfo.processInfo.environment["BLOB_CACHE_MEASUREMENTS"] == "1",
            "a measurement: set BLOB_CACHE_MEASUREMENTS=1 to run it"
        )
    }

    func testTheMedianOfAThousandCachedReadsOfOneMegabyte() async throws {
        let transport = RecordingTransport { _ in
            TransportResponse(status: 201, headers: ["Content-Type": "application/json"], body: Data("{}".utf8))
        }
        let manager = BlobManager(
            logger: createLogger(level: .error, scope: "measure"), transport: transport,
            getApiUrl: { "https://api.test" }, getAppId: { "app1" },
            currentIdentity: { UploadIdentity(token: "token-u-a", userId: "u-a") },
            networkingAllowed: { true }
        )
        let data = Data(repeating: 0x5A, count: 1024 * 1024)
        let uploaded = try await manager.uploadFromSource(
            documentId: "D1", source: data, options: BlobUploadSourceOptions(), family: .db3
        )
        for _ in 0..<50 { _ = try await manager.read(family: .db3, documentId: "D1", blobId: uploaded.blobId) }

        var samples: [UInt64] = []
        samples.reserveCapacity(1000)
        for _ in 0..<1000 {
            let start = DispatchTime.now().uptimeNanoseconds
            let bytes = try await manager.read(family: .db3, documentId: "D1", blobId: uploaded.blobId)
            samples.append(DispatchTime.now().uptimeNanoseconds - start)
            XCTAssertEqual(bytes.count, data.count)
        }
        samples.sort()
        let median = Double(samples[500]) / 1000
        let p90 = Double(samples[900]) / 1000
        print("BLOB_CACHE_MEASUREMENT median_us=\(median) p90_us=\(p90) reads=1000 bytes=\(data.count)")
        XCTAssertEqual(transport.calls.count, 1, "one PUT, and every read is the copy")
        await manager.shutdown()
    }
}
