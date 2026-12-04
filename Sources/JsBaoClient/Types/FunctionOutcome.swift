import Foundation

// MARK: - One failure shape for an invoked function and a run (#6272)
//
// The server answers one `failure` object wherever it reports how a function
// ended: an invoke result, a start replay, a run status and a listed run. The
// client decodes it as sent and holds no failure logic of its own.

/// Why a function call did not complete, as the server reports it. Mirrors
/// the JS client's `FunctionFailure`.
///
/// `kind` is `"failed"`, `"timeout"`, `"terminated"` or `"denied"`; a plain
/// `String`, so a word a newer server adds is kept as sent rather than failing
/// the decode. `code` is a platform code or the code a handler passed to
/// `fail(code)`; a value passed to `fail` that is not a code (it contains
/// `:`, is over 128 bytes, or is a platform code) reads `"FUNCTION_THREW"`.
/// A value the server does not have is `nil`.
public struct FunctionFailure: Decodable, Sendable, Equatable {
    /// How the call ended.
    public let kind: String
    /// A platform code, or the handler's own `fail` code.
    public let code: String?
    /// What went wrong.
    public let message: String?

    public init(kind: String, code: String? = nil, message: String? = nil) {
        self.kind = kind
        self.code = code
        self.message = message
    }
}

/// Either answer a function call can give: an invoke result or a run result.
///
/// All four result types conform — ``FunctionInvokeResult``,
/// ``FunctionResult``, ``FunctionRunStatus`` and ``FunctionRunResult`` — so
/// one function generic over this protocol reads the failure of either path:
///
/// ```swift
/// func describe(_ outcome: some FunctionOutcome) -> String {
///     if outcome.failure?.kind == "timeout" { return "timed out" }
///     if let failure = outcome.failure {
///         return "\(failure.code ?? "?"): \(failure.message ?? "")"
///     }
///     return outcome.status
/// }
/// ```
///
/// A completed call carries no failure. All four types decode a JSON `null`
/// output and an absent one as `nil`, so a completion with no output reads
/// `status == "completed"` with `output == nil`.
public protocol FunctionOutcome {
    /// The server's status for the call.
    var status: String { get }
    /// How the call ended when it did not complete; `nil` when it did.
    var failure: FunctionFailure? { get }
}

extension FunctionInvokeResult: FunctionOutcome {}
extension FunctionResult: FunctionOutcome {}
extension FunctionRunStatus: FunctionOutcome {}
extension FunctionRunResult: FunctionOutcome {}
