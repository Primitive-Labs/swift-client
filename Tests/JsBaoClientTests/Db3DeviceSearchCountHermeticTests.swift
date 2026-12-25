import XCTest
@testable import JsBaoClient

/// #7150 — on a device, a count whose filter holds a `$search` runs the plan
/// the query with that filter runs: the text index's matches drive the read,
/// each record looked up by rowid, so the count reads no more than the query.
///
/// A store holds 1,000 notes, and another 32, with a device text index on
/// `title`, one in 16 holding `safeway`. The count and the query of the same
/// filter are explained (`explainView`): the count's plan must be the
/// query's, less the query's own sort, and its answer the query's number of
/// rows. The count answered the matches as a `rowid IN (…)` condition, a
/// plan of its own that the planner may drive from the model instead; a free
/// join of the matches may walk the model too, probing the text index once
/// per record.
final class Db3DeviceSearchCountHermeticTests: XCTestCase {

    private var worlds: [Db3DeviceIndexWorld] = []

    override func tearDown() {
        for world in worlds { world.remove() }
        worlds = []
        super.tearDown()
    }

    private static let every = 16

    /// A synced store holding `rows` notes through catch-up pages, its text index over `title`.
    private func loaded(_ rows: Int) async throws -> RecordLogStore {
        let world = try await Db3DeviceIndexWorld.make("search-count-7150-\(rows)")
        worlds.append(world)
        let store = try world.store("db3-a")
        let notes: [RecordLogCatchUpRow] = (0..<rows).map { i in
            let id = String(format: "n%04d", i)
            return RecordLogCatchUpRow(model: "Note", id: id, row: [
                "id": .string(id),
                "title": .string("\(i % Self.every == 0 ? "safeway" : "market") purchase \(i)"),
                "n": .number(Double(i % 10)),
            ])
        }
        for start in stride(from: 0, to: notes.count, by: 250) {
            _ = try store.applyCatchUpPage(writer: world.writer("db3-a"), rows: Array(notes[start..<min(start + 250, notes.count)]), lsn: start + 250)
        }
        try store.syncIndexes([Db3TextIndexFixture.textEntry(["title"])])
        return store
    }

    /// The plan of the explained read's one statement, without the query's own sort.
    private func steps(_ explained: Db3Explain) -> [String] {
        XCTAssertEqual(explained.statements.count, 1, "\(explained.statements)")
        return (explained.statements.first?.plan ?? []).filter { !$0.contains("TEMP B-TREE FOR ORDER BY") }
    }

    func testCountWithSearchPlansAsTheQueryDoes() async throws {
        try await countPlansAsTheQuery(1000)
    }

    func testCountWithSearchOverFewRecordsPlansAsTheQueryDoes() async throws {
        try await countPlansAsTheQuery(32)
    }

    private func countPlansAsTheQuery(_ rows: Int) async throws {
        let store = try await loaded(rows)
        let filters: [(String, DocumentFilter, Bool)] = [
            ("a $search alone", ["$search": .string("safeway")], true),
            ("a $search beside a companion filter", ["n": .number(0), "$search": .string("safeway")], true),
            ("a $search matching nothing", ["$search": .string("nowhere")], false),
        ]
        for (name, filter, matches) in filters {
            let count = try store.explainView("Note", Db3ExplainRequest(op: .count, filter: filter))
            let query = try store.explainView("Note", Db3ExplainRequest(op: .query, filter: filter, options: QueryOptions(limit: rows)))
            let figures = "\(name) over \(rows): count \(count.statements), query \(query.statements)"
            XCTAssertTrue(steps(query).first?.hasPrefix("SCAN ") == true && steps(query).first?.contains("VIRTUAL TABLE") == true, figures)
            XCTAssertEqual(steps(count), steps(query), figures)
            if matches { XCTAssertGreaterThan(query.answered, 0, figures) } else { XCTAssertEqual(query.answered, 0, figures) }
            XCTAssertEqual(count.answered, query.answered, figures)
        }
    }
}
