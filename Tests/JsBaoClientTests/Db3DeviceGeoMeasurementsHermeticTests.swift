import XCTest
@testable import JsBaoClient

/// #6589 behavior 39 (measurement) — what a geo index costs the Swift store:
/// local writes with no geo index and with one (2,000 writes, 4 alternating
/// rounds), and the time to build one over 100,000 rows. `GEO_MEASURE=1`
/// runs the measured sizes and prints the figures; otherwise a small run
/// proves the harness and checks the index equals a rebuild.
final class Db3DeviceGeoMeasurementsHermeticTests: XCTestCase {

    private var measured: Bool { ProcessInfo.processInfo.environment["GEO_MEASURE"] == "1" }

    private func median(_ values: [Double]) -> Double {
        let sorted = values.sorted()
        return sorted.count % 2 == 1 ? sorted[sorted.count / 2] : (sorted[sorted.count / 2 - 1] + sorted[sorted.count / 2]) / 2
    }

    /// µs per local write of `writes` creates into a local-only db3, with a geo index on `Place.at` when `geo`.
    private func writeCost(geo: Bool, writes: Int, round: Int) async throws -> Double {
        let world = try await Db3DeviceIndexWorld.make("geo-write-cost-\(geo)-\(round)")
        defer { world.remove() }
        let store = try world.store("db3-w", localOnly: true)
        try store.syncIndexes(geo ? [Db3GeoStoreFixture.entry(on: .device)] : [])
        let started = DispatchTime.now().uptimeNanoseconds
        for n in 0..<writes {
            try world.commit("db3-w", [RecordLogMutation(model: "Place", id: String(format: "p%05d", n), kind: .create, fields: [
                "name": .string("p\(n)"), "at": ["lat": .number(Double(n % 170) - 85), "lng": .number(Double(n % 350) - 175)],
            ])])
        }
        let micros = Double(DispatchTime.now().uptimeNanoseconds - started) / 1_000 / Double(writes)
        if geo { XCTAssertEqual(try world.drift(), []) }
        return micros
    }

    func testWriteCostWithNoGeoIndexAndWithOne() async throws {
        let writes = measured ? 2_000 : 50
        let rounds = measured ? 4 : 1
        var without: [Double] = []
        var with: [Double] = []
        for round in 0..<rounds {
            // Alternating, so drift in the machine falls on both.
            if round % 2 == 0 {
                without.append(try await writeCost(geo: false, writes: writes, round: round))
                with.append(try await writeCost(geo: true, writes: writes, round: round))
            } else {
                with.append(try await writeCost(geo: true, writes: writes, round: round))
                without.append(try await writeCost(geo: false, writes: writes, round: round))
            }
        }
        print("[#6589 behavior 39] writes: \(writes) × \(rounds) rounds, median µs/write with no geo index \(String(format: "%.1f", median(without))) "
            + "(\(without.map { String(format: "%.1f", $0) })), with one \(String(format: "%.1f", median(with))) (\(with.map { String(format: "%.1f", $0) }))")
    }

    func testTheTimeToBuildOneGeoIndex() async throws {
        let rows = measured ? 100_000 : 2_000
        let world = try await Db3DeviceIndexWorld.make("geo-build-time")
        defer { world.remove() }
        let store = try world.store("db3-b")
        try world.exec(
            """
            WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM n WHERE i < \(rows))
            INSERT INTO record_log_view (doc_id, _type, _id, _data)
              SELECT 'db3-b', 'Place', printf('p%06d', i), jsonb(json_object('at', json_object('lat', (i % 179) - 89.5, 'lng', (i % 359) - 179.5))) FROM n
            """
        )
        let started = DispatchTime.now().uptimeNanoseconds
        try store.syncIndexes([Db3GeoStoreFixture.entry()])
        let ms = Double(DispatchTime.now().uptimeNanoseconds - started) / 1_000_000
        XCTAssertEqual(try world.rows("SELECT COUNT(*) AS n FROM \"\(Db3GeoStoreFixture.table("db3-b"))\"").first?["n"].intValue, rows)
        print("[#6589 behavior 39] build: one geo index over \(rows) rows in \(String(format: "%.0f", ms)) ms")
    }
}
