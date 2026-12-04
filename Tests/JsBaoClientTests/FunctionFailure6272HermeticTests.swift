import Foundation
import XCTest

@testable import JsBaoClient

/// The Swift client types the server's one `failure` object — #6272
/// behavior 25 and the Swift edge case.
///
/// The server answers `failure: { kind, code?, message? }` on an invoke
/// result, a run status and a listed run. The client holds no failure logic:
/// `FunctionInvokeResult`, `FunctionResult<Output>`, `FunctionRunStatus` and
/// `FunctionRunResult<Output>` decode `failure` as sent and conform to
/// `FunctionOutcome`, and all four decode a JSON `null` output and an absent
/// output as `nil`. The typed twins come through `FunctionsAPI` over a
/// recording transport, so the real decoders run.
final class FunctionFailure6272HermeticTests: XCTestCase {

    // MARK: - Builders

    private func invokeResult(_ json: String) throws -> FunctionInvokeResult {
        try JSONCoding.decodeData(FunctionInvokeResult.self, from: Data(json.utf8))
    }

    private func typedInvokeResult(_ json: String) async throws -> FunctionResult<JSONValue> {
        let api = FunctionsAPI(transport: RecordingTransport(json: json))
        return try await api.invoke("k", input: nil as JSONValue?)
    }

    private func runStatus(_ json: String) throws -> FunctionRunStatus {
        try JSONCoding.decodeData(FunctionRunStatus.self, from: Data(json.utf8))
    }

    private func typedRunResult(_ json: String) async throws -> FunctionRunResult<JSONValue> {
        let api = FunctionsAPI(transport: RecordingTransport(json: json))
        return try await api.getStatus(runId: "run-1")
    }

    private func invokeBody(_ status: String, _ rest: String) -> String {
        #"{"status":"\#(status)"\#(rest.isEmpty ? "" : ",")\#(rest)}"#
    }

    private func runBody(_ status: String, _ rest: String) -> String {
        #"{"status":{"status":"\#(status)"\#(rest.isEmpty ? "" : ",")\#(rest)},"run":{"runId":"run-1","runKey":"rk-1","status":"\#(status)"}}"#
    }

    /// Every one of the four types, for the same `failure` body.
    private func failures(_ rest: String, status: String = "failed") async throws -> [FunctionFailure?] {
        [
            try invokeResult(invokeBody(status, rest)).failure,
            try await typedInvokeResult(invokeBody(status, rest)).failure,
            try runStatus(runBody(status, rest)).failure,
            try await typedRunResult(runBody(status, rest)).failure,
        ]
    }

    // MARK: - failure decodes on all four types

    func testAFailureObjectDecodesOnAllFourTypes() async throws {
        let expected = FunctionFailure(kind: "failed", code: "ORDER_LOCKED", message: "x")
        for failure in try await failures(#""failure":{"kind":"failed","code":"ORDER_LOCKED","message":"x"}"#) {
            XCTAssertEqual(failure, expected)
        }
    }

    func testANullOrAbsentFailureDecodesAsNilOnAllFourTypes() async throws {
        for failure in try await failures(#""failure":null"#) { XCTAssertNil(failure) }
        for failure in try await failures("") { XCTAssertNil(failure) }
    }

    func testAnUnknownKindIsKeptAsSent() async throws {
        for failure in try await failures(#""failure":{"kind":"a-newer-word"}"#) {
            XCTAssertEqual(failure, FunctionFailure(kind: "a-newer-word", code: nil, message: nil))
        }
    }

    func testAFailureWithAnExtraKeyDecodes() async throws {
        for failure in try await failures(#""failure":{"kind":"timeout","code":"FUNCTION_TIMEOUT","extra":{"n":1}}"#, status: "timeout") {
            XCTAssertEqual(failure, FunctionFailure(kind: "timeout", code: "FUNCTION_TIMEOUT", message: nil))
        }
    }

    // MARK: - output decodes a null and an absent value as nil

    func testANullOrAbsentOutputIsNilOnAllFourTypes() async throws {
        for rest in [#""output":null"#, ""] {
            let typedInvoke = try await typedInvokeResult(invokeBody("completed", rest))
            let typedRun = try await typedRunResult(runBody("completed", rest))
            XCTAssertNil(try invokeResult(invokeBody("completed", rest)).output, "FunctionInvokeResult \(rest)")
            XCTAssertNil(typedInvoke.output, "FunctionResult \(rest)")
            XCTAssertNil(try runStatus(runBody("completed", rest)).output, "FunctionRunStatus \(rest)")
            XCTAssertNil(typedRun.output, "FunctionRunResult \(rest)")
        }
    }

    /// Edge case: `FunctionInvokeResult` decoded from `"output": null` has
    /// `output == nil`, not `.null`.
    func testInvokeResultNullOutputIsNilNotJSONNull() throws {
        let result = try invokeResult(#"{"status":"completed","output":null}"#)
        XCTAssertNil(result.output)
        XCTAssertNotEqual(result.output, .null)
    }

    func testARealOutputStillDecodes() async throws {
        XCTAssertEqual(try invokeResult(invokeBody("completed", #""output":{"n":1}"#)).output, .object(["n": .number(1)]))
        XCTAssertEqual(try runStatus(runBody("completed", #""output":3"#)).output, .number(3))
    }

    // MARK: - FunctionRunInfo

    func testFunctionRunInfoDecodesFailure() throws {
        let info = try JSONCoding.decodeData(
            FunctionRunInfo.self,
            from: Data(#"{"runId":"r","runKey":"k","status":"failed","failure":{"kind":"failed","code":"FUNCTION_THREW","message":"boom"}}"#.utf8)
        )
        XCTAssertEqual(info.failure, FunctionFailure(kind: "failed", code: "FUNCTION_THREW", message: "boom"))
        let completed = try JSONCoding.decodeData(
            FunctionRunInfo.self,
            from: Data(#"{"runId":"r","runKey":"k","status":"completed","failure":null}"#.utf8)
        )
        XCTAssertNil(completed.failure)
    }

    // MARK: - One generic function reads both paths

    private struct Reading: Equatable {
        let status: String
        let code: String?
        let message: String?
    }

    private func read(_ outcome: some FunctionOutcome) -> Reading {
        Reading(status: outcome.status, code: outcome.failure?.code, message: outcome.failure?.message)
    }

    func testOneGenericFunctionReadsAnInvokeResultAndARunResult() async throws {
        let failure = #""failure":{"kind":"failed","code":"FUNCTION_THREW","message":"boom"}"#
        let expected = Reading(status: "failed", code: "FUNCTION_THREW", message: "boom")
        XCTAssertEqual(read(try invokeResult(invokeBody("failed", failure))), expected)
        let typedInvoke = try await typedInvokeResult(invokeBody("failed", failure))
        let typedRun = try await typedRunResult(runBody("failed", failure))
        XCTAssertEqual(read(typedInvoke), expected)
        XCTAssertEqual(read(try runStatus(runBody("failed", failure))), expected)
        XCTAssertEqual(read(typedRun), expected)
    }
}
