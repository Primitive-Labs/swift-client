import XCTest
@testable import JsBaoClient

/// #6589 behavior 38 (measurement) — the latency of non-geo reads on the
/// Swift store, to compare a build before geo with one after: queries and
/// counts by a scalar field over 2,000 records, on one file-backed store.
/// `GEO_MEASURE=1` runs the measured 20,000 reads and prints µs per read;
/// otherwise 200 reads prove the harness runs. Uses only what the store had
/// before geo, so the same file runs on both builds.
final class Db3DeviceNonGeoReadLatencyHermeticTests: XCTestCase {

    func testNonGeoReadsPerSecond() async throws {
        let measured = ProcessInfo.processInfo.environment["GEO_MEASURE"] == "1"
        let reads = measured ? 20_000 : 200
        let world = try await Db3DeviceIndexWorld.make("non-geo-latency")
        defer { world.remove() }
        let store = try world.store("db3-latency")
        try world.seed("db3-latency", "Note", (0..<2_000).map { n in
            ["id": .string(String(format: "n%05d", n)), "title": .string("t\(n % 50)"), "rank": .number(Double(n))]
        })
        try store.syncIndexes([RecordLogIndexEntry(name: "idx_records_note_title", model: "Note", fields: ["title"], unique: false)])
        // Warm the statement cache and the file's pages.
        for n in 0..<50 { _ = try store.queryView("Note", ["title": .string("t\(n % 50)")], options: QueryOptions(limit: 10)) }
        let started = DispatchTime.now().uptimeNanoseconds
        var answered = 0
        for n in 0..<reads {
            if n % 2 == 0 {
                answered += try store.queryView("Note", ["title": .string("t\(n % 50)")], options: QueryOptions(limit: 10)).data.count
            } else {
                answered += try store.countView("Note", ["rank": ["$gte": .number(Double(n % 2_000))]])
            }
        }
        let micros = Double(DispatchTime.now().uptimeNanoseconds - started) / 1_000 / Double(reads)
        XCTAssertGreaterThan(answered, 0)
        print("[#6589 behavior 38] non-geo reads: \(reads) reads, \(String(format: "%.2f", micros)) µs/read")
    }
}
