import Foundation
import Network

extension NWListener {
    /// A listener on 127.0.0.1 and an ephemeral port, never on every
    /// interface (#7323).
    ///
    /// `NWListener(using:on:)` on its own listens on every interface, and
    /// handing clients a `127.0.0.1` URL does not change that. A listener on a
    /// non-loopback interface is reachable from the network a worker sits on.
    /// Every test harness builds its listener here, and the pipeline guard
    /// (tests/unit/workflows/loopback-only-7323.test.ts) flags any other
    /// `NWListener` construction.
    ///
    /// The `parameters` passed in are changed: their required local endpoint
    /// becomes 127.0.0.1 with any port.
    static func loopbackOnly(using parameters: NWParameters = .tcp) throws -> NWListener {
        parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: .any)
        return try NWListener(using: parameters)
    }
}
