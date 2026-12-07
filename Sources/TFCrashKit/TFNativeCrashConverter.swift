import Foundation

/// Turns the signal handler's minimal record into the shared JSON crash record.
///
/// Runs on the **next** launch, before the Kotlin core starts, where allocation is free again.
/// Having this be a separate, ordinary-Swift step is what allows the handler itself to stay
/// allocation-free.
public enum TFNativeCrashConverter {

    private static let signalNames: [Int32: String] = [
        SIGABRT: "SIGABRT", SIGBUS: "SIGBUS", SIGFPE: "SIGFPE", SIGILL: "SIGILL",
        SIGSEGV: "SIGSEGV", SIGSYS: "SIGSYS", SIGTRAP: "SIGTRAP",
    ]

    /// Scans every persisted session for a native record and rewrites it as `crash.json`.
    ///
    /// - Parameter rootDirectory: the SDK's private directory, i.e. the Kotlin `TFFileStore` base.
    /// - Returns: how many records were converted.
    @discardableResult
    public static func convertPending(rootDirectory: String) -> Int {
        let sessionsDir = (rootDirectory as NSString).appendingPathComponent("tfcrash/sessions")
        let manager = FileManager.default

        guard let sessionIds = try? manager.contentsOfDirectory(atPath: sessionsDir) else {
            return 0
        }

        var converted = 0
        for sessionId in sessionIds {
            let sessionDir = (sessionsDir as NSString).appendingPathComponent(sessionId)
            let nativePath = (sessionDir as NSString).appendingPathComponent("crash.native")
            let jsonPath = (sessionDir as NSString).appendingPathComponent("crash.json")
            let imagesPath = (sessionDir as NSString).appendingPathComponent("images.json")

            let exceptionPath = (sessionDir as NSString)
                .appendingPathComponent("crash.exception.json")

            // An NSException record wins over the signal record for the same crash. An
            // uncaught Obj-C exception ends in abort(), so both handlers fire — but the
            // exception one carries `callStackSymbols`, already symbolicated by the runtime,
            // where the signal handler can only record raw return addresses.
            if manager.fileExists(atPath: exceptionPath) {
                defer {
                    try? manager.removeItem(atPath: exceptionPath)
                    try? manager.removeItem(atPath: nativePath)
                }
                if manager.fileExists(atPath: jsonPath) { continue }
                if let json = encodeException(path: exceptionPath, sessionId: sessionId) {
                    try? json.write(to: URL(fileURLWithPath: jsonPath), options: .atomic)
                    converted += 1
                    continue
                }
            }

            guard manager.fileExists(atPath: nativePath) else { continue }
            defer { try? manager.removeItem(atPath: nativePath) }

            guard !manager.fileExists(atPath: jsonPath) else { continue }

            guard let raw = try? String(contentsOfFile: nativePath, encoding: .utf8),
                  let record = parse(raw) else { continue }

            let images = (try? Data(contentsOf: URL(fileURLWithPath: imagesPath)))
                .flatMap { try? JSONDecoder().decode([TFKitBinaryImage].self, from: $0) }
                ?? []

            guard let json = encode(record: record, sessionId: sessionId, images: images) else {
                continue
            }
            try? json.write(to: URL(fileURLWithPath: jsonPath), options: .atomic)
            converted += 1
        }
        return converted
    }

    struct Record {
        var signal: Int32 = 0
        var code: Int32 = 0
        var faultAddress: String = "0x0"
        var timestampSeconds: Int64 = 0
        var frames: [String] = []
    }

    /// Parses the line format emitted by `TFSignalHandler`. Tolerant by design: a record
    /// truncated by the kill is still worth reporting, so parsing stops rather than fails.
    static func parse(_ raw: String) -> Record? {
        var record = Record()
        var inFrames = false
        var sawVersion = false

        for line in raw.split(separator: "\n", omittingEmptySubsequences: true) {
            if inFrames {
                if line == "end" { break }
                record.frames.append(String(line))
                continue
            }
            switch true {
            case line == "v1":
                sawVersion = true
            case line == "frames":
                inFrames = true
            case line.hasPrefix("sig="):
                record.signal = Int32(line.dropFirst(4)) ?? 0
            case line.hasPrefix("code="):
                record.code = Int32(line.dropFirst(5)) ?? 0
            case line.hasPrefix("addr="):
                record.faultAddress = String(line.dropFirst(5))
            case line.hasPrefix("time="):
                record.timestampSeconds = Int64(line.dropFirst(5)) ?? 0
            default:
                break
            }
        }

        guard sawVersion, record.signal != 0 else { return nil }
        return record
    }

    private static func encode(
        record: Record,
        sessionId: String,
        images: [TFKitBinaryImage]
    ) -> Data? {
        let signalName = signalNames[record.signal] ?? "SIG\(record.signal)"

        let frames: [[String: Any]] = record.frames.map { ["addr": $0] }
        let imagePayload: [[String: Any]] = images.map { image in
            var dict: [String: Any] = [
                "name": image.name, "base": image.base, "size": image.size,
            ]
            if let uuid = image.uuid { dict["uuid"] = uuid }
            if let arch = image.arch { dict["arch"] = arch }
            return dict
        }

        let payload: [String: Any] = [
            "session": sessionId,
            "event": [
                "id": UUID().uuidString,
                "kind": "native_crash",
                "ts": record.timestampSeconds * 1000,
                "fatal": true,
                "exception": [
                    "type": signalName,
                    "value": "Fatal signal \(signalName) (code \(record.code)) at \(record.faultAddress)",
                    "layer": "native",
                    "frames": frames,
                    "signal": signalName,
                    "signalCode": Int(record.code),
                    "faultAddr": record.faultAddress,
                ] as [String: Any],
                "images": imagePayload,
            ] as [String: Any],
        ]

        return try? JSONSerialization.data(withJSONObject: payload)
    }
}

extension TFNativeCrashConverter {

    /// Converts an `NSException` record into the shared crash JSON.
    ///
    /// `callStackSymbols` lines look like:
    ///
    ///     3   TRANSFLO   0x000000010b2b1c40 -[AddRecipientController viewDidLoad] + 128
    ///
    /// The runtime has already resolved the symbol, so these frames are readable in the
    /// dashboard immediately, with no dSYM lookup. Addresses are kept alongside so the backend
    /// symbolicator can still improve them (file and line) once it exists.
    static func encodeException(path: String, sessionId: String) -> Data? {
        guard let data = try? Data(contentsOf: URL(fileURLWithPath: path)),
              let record = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { return nil }

        let symbols = record["frames"] as? [String] ?? []
        let addresses = record["returnAddresses"] as? [String] ?? []

        let frames: [[String: Any]] = symbols.enumerated().map { index, line in
            var frame: [String: Any] = [:]
            if let parsed = parseSymbolLine(line) {
                frame["symbol"] = parsed.symbol
                frame["module"] = parsed.module
                // Anything outside a system framework path is worth showing un-folded.
                frame["app"] = !parsed.module.hasPrefix("lib") && parsed.module != "CoreFoundation"
                    && parsed.module != "UIKitCore" && parsed.module != "Foundation"
            } else {
                frame["symbol"] = line
            }
            if index < addresses.count { frame["addr"] = addresses[index] }
            return frame
        }

        let payload: [String: Any] = [
            "session": sessionId,
            "event": [
                "id": UUID().uuidString,
                "kind": "crash",
                "ts": record["ts"] as? Int64 ?? Int64(Date().timeIntervalSince1970 * 1000),
                "fatal": true,
                "exception": [
                    "type": record["type"] as? String ?? "NSException",
                    "value": record["value"] as? String ?? "",
                    "layer": "ios",
                    "frames": frames,
                    "raw": symbols.joined(separator: "\n"),
                ] as [String: Any],
            ] as [String: Any],
        ]
        return try? JSONSerialization.data(withJSONObject: payload)
    }

    /// Splits `"3   TRANSFLO   0x10b2b1c40 -[Foo bar] + 128"` into its module and symbol.
    /// Returns nil for anything that does not match, so the raw line is kept verbatim rather
    /// than mangled.
    static func parseSymbolLine(_ line: String) -> (module: String, symbol: String)? {
        let parts = line.split(separator: " ", omittingEmptySubsequences: true).map(String.init)
        guard parts.count >= 4, Int(parts[0]) != nil else { return nil }
        let module = parts[1]
        var symbol = parts[3...].joined(separator: " ")
        // Drop the trailing "+ 128" byte offset; the address already carries it.
        if let plus = symbol.range(of: " + ", options: .backwards) {
            symbol = String(symbol[..<plus.lowerBound])
        }
        return (module, symbol)
    }
}
