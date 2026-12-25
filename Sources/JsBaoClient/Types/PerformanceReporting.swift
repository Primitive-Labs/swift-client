import Foundation

/// Whether the client reports its request timings to the app's performance
/// records (``JsBaoClientOptions/performanceReporting``).
///
/// The client times every app-API call and emits a `requestTiming` event
/// whatever this says. With reporting on, it also sends calls slower than
/// `slowThresholdMs`, and a `sampleRate` sample of the rest as per-route
/// histograms, to `POST analytics/client-timings`. With it off (the default) it
/// sends nothing.
///
/// ```swift
/// JsBaoClientOptions(apiUrl: apiUrl, wsUrl: wsUrl, appId: appId, performanceReporting: true)
/// JsBaoClientOptions(apiUrl: apiUrl, wsUrl: wsUrl, appId: appId,
///                    performanceReporting: .on(slowThresholdMs: 800, sampleRate: 0.1))
/// ```
public struct PerformanceReporting: Sendable, Equatable, ExpressibleByBooleanLiteral {
    /// Whether reporting is on.
    public let enabled: Bool
    /// The slow threshold in milliseconds, or `nil` for 500.
    public let slowThresholdMs: Double?
    /// The share of other calls counted, or `nil` for 0.01.
    public let sampleRate: Double?

    private init(enabled: Bool, slowThresholdMs: Double?, sampleRate: Double?) {
        self.enabled = enabled
        self.slowThresholdMs = slowThresholdMs
        self.sampleRate = sampleRate
    }

    /// Reporting off: the client sends nothing. The default.
    public static let off = PerformanceReporting(enabled: false, slowThresholdMs: nil, sampleRate: nil)

    /// Reporting on, with a 500 ms slow threshold and a 1% sample.
    public static let on = PerformanceReporting(enabled: true, slowThresholdMs: nil, sampleRate: nil)

    /// Reporting on, with the given slow threshold (milliseconds, a positive
    /// number) and sample rate (the reciprocal of a whole number from 1 to
    /// 10,000, such as 1, 0.5, 0.1, 0.01 or 0.001). A `nil` keeps the default.
    public static func on(slowThresholdMs: Double? = nil, sampleRate: Double? = nil) -> PerformanceReporting {
        PerformanceReporting(enabled: true, slowThresholdMs: slowThresholdMs, sampleRate: sampleRate)
    }

    /// `true` is ``on``, `false` is ``off``.
    public init(booleanLiteral value: Bool) {
        self = value ? .on : .off
    }

    /// The option as the client applies it, with the defaults filled in.
    ///
    /// - Throws: `JsBaoError` with code `.invalidArgument`, naming the value,
    ///   for a threshold that is not a positive finite number or a sample rate
    ///   that is not the reciprocal of a whole number from 1 to 10,000. The
    ///   client refuses such an option at construction.
    public func resolved() throws -> PerformanceReportingSettings {
        var settings = PerformanceReportingSettings(
            enabled: enabled,
            slowThresholdMs: PerformanceReportingSettings.defaultSlowThresholdMs,
            sampleRate: PerformanceReportingSettings.defaultSampleRate
        )
        if let slowThresholdMs {
            guard slowThresholdMs.isFinite, slowThresholdMs > 0 else {
                throw Self.refusal(
                    "slowThresholdMs must be a positive number of milliseconds, not \(slowThresholdMs)",
                    key: "slowThresholdMs", value: slowThresholdMs
                )
            }
            settings.slowThresholdMs = slowThresholdMs
        }
        if let sampleRate {
            guard Self.isReportableSampleRate(sampleRate) else {
                throw Self.refusal(
                    "sampleRate must be the reciprocal of a whole number from 1 to 10000, such as 1, 0.5, 0.1, 0.01 or 0.001; not \(sampleRate)",
                    key: "sampleRate", value: sampleRate
                )
            }
            settings.sampleRate = sampleRate
        }
        return settings
    }

    /// True when `rate` is the reciprocal of a whole number from 1 to 10,000,
    /// as the server requires.
    static func isReportableSampleRate(_ rate: Double) -> Bool {
        guard rate.isFinite, rate > 0, rate <= 1 else { return false }
        let n = (1 / rate).rounded()
        return n >= 1 && n <= 10_000 && abs(rate * n - 1) <= 1e-9
    }

    private static func refusal(_ message: String, key: String, value: Double) -> JsBaoError {
        JsBaoError(
            code: .invalidArgument,
            message: "performanceReporting: \(message)",
            details: [key: .string(String(describing: value))]
        )
    }
}

/// The `performanceReporting` option resolved (``PerformanceReporting/resolved()``).
public struct PerformanceReportingSettings: Sendable, Equatable {
    /// The slow threshold when the option sets none, and while reporting is off.
    public static let defaultSlowThresholdMs: Double = 500
    /// The share of other calls counted when the option sets none.
    public static let defaultSampleRate: Double = 0.01

    /// Whether the client reports.
    public var enabled: Bool
    /// A call over this many milliseconds is slow.
    public var slowThresholdMs: Double
    /// The share of calls that are not slow counted into histograms.
    public var sampleRate: Double

    public init(enabled: Bool, slowThresholdMs: Double, sampleRate: Double) {
        self.enabled = enabled
        self.slowThresholdMs = slowThresholdMs
        self.sampleRate = sampleRate
    }
}
