import Foundation
#if canImport(MetricKit)
import MetricKit
#endif

/// Subscribes to MetricKit for Apple-sanctioned diagnostics.
///
/// This is the low-risk half of iOS crash reporting. It installs no signal handler and claims no
/// Mach exception port, so it cannot conflict with another crash reporter, and the stacks arrive
/// already symbolicated on-device.
///
/// The trade-offs, and why it does not replace `TFSignalHandler`:
///  - payloads are delivered on Apple's schedule, typically once a day, not at the next launch;
///  - a payload cannot carry our breadcrumbs or wireframe frames, because by the time it arrives
///    the session it belongs to is long gone.
///
/// So MetricKit runs *alongside* the signal handler: it is the safety net that catches hangs,
/// disk-write exceptions and CPU terminations we would otherwise never see, and it corroborates
/// crashes the handler already reported.
public final class TFMetricKitCollector: NSObject {

    private weak var core: TFCrashCore?

    public init(core: TFCrashCore) {
        self.core = core
        super.init()
    }

    public func start() {
        #if canImport(MetricKit) && !targetEnvironment(simulator)
        MXMetricManager.shared.add(self)
        #endif
    }

    public func stop() {
        #if canImport(MetricKit) && !targetEnvironment(simulator)
        MXMetricManager.shared.remove(self)
        #endif
    }
}

#if canImport(MetricKit) && !targetEnvironment(simulator)
extension TFMetricKitCollector: MXMetricManagerSubscriber {

    public func didReceive(_ payloads: [MXMetricPayload]) {
        // Performance metrics are out of scope for Phase 1. Ignored deliberately rather than
        // forgotten — see PLAN.md Phase 5.
    }

    public func didReceive(_ payloads: [MXDiagnosticPayload]) {
        guard let core else { return }

        for payload in payloads {
            let timestampMs = Int64(payload.timeStampEnd.timeIntervalSince1970 * 1000)

            payload.crashDiagnostics?.forEach { diagnostic in
                core.recordPostMortem(
                    type: "MXCrashDiagnostic",
                    message: diagnostic.terminationReason
                        ?? "exception type \(diagnostic.exceptionType?.stringValue ?? "unknown")",
                    diagnostic: describe(diagnostic.callStackTree),
                    timestampMs: timestampMs
                )
            }

            payload.hangDiagnostics?.forEach { diagnostic in
                core.recordPostMortem(
                    type: "MXHangDiagnostic",
                    message: "main thread hung for \(diagnostic.hangDuration.description)",
                    diagnostic: describe(diagnostic.callStackTree),
                    timestampMs: timestampMs
                )
            }

            payload.cpuExceptionDiagnostics?.forEach { diagnostic in
                core.recordPostMortem(
                    type: "MXCPUExceptionDiagnostic",
                    message: "CPU time \(diagnostic.totalCPUTime.description)",
                    diagnostic: describe(diagnostic.callStackTree),
                    timestampMs: timestampMs
                )
            }

            payload.diskWriteExceptionDiagnostics?.forEach { diagnostic in
                core.recordPostMortem(
                    type: "MXDiskWriteExceptionDiagnostic",
                    message: "excessive disk writes: \(diagnostic.totalWritesCaused.description)",
                    diagnostic: describe(diagnostic.callStackTree),
                    timestampMs: timestampMs
                )
            }
        }
    }

    /// MetricKit's call-stack tree is already JSON. Truncated because a deep tree can be large
    /// and it crosses a driver's metered connection.
    private func describe(_ tree: MXCallStackTree) -> String? {
        String(data: tree.jsonRepresentation(), encoding: .utf8)
            .map { String($0.prefix(64_000)) }
    }
}
#endif
