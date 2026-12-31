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
                if let json = encodeException(
                    path: exceptionPath, sessionId: sessionId, images: loadImages(imagesPath)
                ) {
                    try? json.write(to: URL(fileURLWithPath: jsonPath), options: .atomic)
                    converted += 1
                    continue
                }
            }

            guard manager.fileExists(atPath: nativePath) else { continue }
            defer { try? manager.removeItem(atPath: nativePath) }

            guard !manager.fileExists(atPath: jsonPath) else { continue }

            // Decoded leniently: the message may have been cut in the middle of a character.
            guard let raw = try? Data(contentsOf: URL(fileURLWithPath: nativePath)),
                  let record = parse(String(decoding: raw, as: UTF8.self)) else { continue }

            guard let json = encode(
                record: record, sessionId: sessionId, images: loadImages(imagesPath)
            ) else {
                continue
            }
            try? json.write(to: URL(fileURLWithPath: jsonPath), options: .atomic)
            converted += 1
        }
        return converted
    }

    private static func loadImages(_ path: String) -> [TFKitBinaryImage] {
        (try? Data(contentsOf: URL(fileURLWithPath: path)))
            .flatMap { try? JSONDecoder().decode([TFKitBinaryImage].self, from: $0) } ?? []
    }

    private static func payload(for images: [TFKitBinaryImage]) -> [[String: Any]] {
        images.map { image in
            var dict: [String: Any] = ["name": image.name, "base": image.base, "size": image.size]
            if let uuid = image.uuid { dict["uuid"] = uuid }
            if let arch = image.arch { dict["arch"] = arch }
            return dict
        }
    }

    struct Record {
        var signal: Int32 = 0
        var code: Int32 = 0
        var faultAddress: String = "0x0"
        var timestampMs: Int64 = 0
        var frames: [String] = []
        /// What the runtime said, such as "Fatal error: Index out of range". Empty when it said nothing.
        var message = ""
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
            case line.hasPrefix("ms="):
                record.timestampMs = Int64(line.dropFirst(3)) ?? 0
            case line.hasPrefix("time="):
                // Seconds: a crash of the version before an update, read by the one after it.
                record.timestampMs = (Int64(line.dropFirst(5)) ?? 0) * 1000
            default:
                break
            }
        }

        if let marker = raw.range(of: "\nend\nmessage\n") {
            record.message = raw[marker.upperBound...].trimmingCharacters(in: .whitespacesAndNewlines)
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
        let payload: [String: Any] = [
            "session": sessionId,
            "event": [
                "id": UUID().uuidString,
                "kind": "native_crash",
                "ts": record.timestampMs,
                "fatal": true,
                "exception": [
                    "type": signalName,
                    "value": record.message.isEmpty
                        ? "Fatal signal \(signalName) (code \(record.code)) at \(record.faultAddress)"
                        : record.message,
                    "layer": "native",
                    "frames": frames,
                    "signal": signalName,
                    "signalCode": Int(record.code),
                    "faultAddr": record.faultAddress,
                ] as [String: Any],
                "images": payload(for: images),
            ] as [String: Any],
        ]

        return try? JSONSerialization.data(withJSONObject: payload)
    }
}

/// One parsed line of a call stack.
public struct TFKitStackFrame {
    public let symbol: String?
    public let module: String
    public let address: String
    public let isApp: Bool
}

extension TFNativeCrashConverter {

    /// Converts an `NSException` record into the shared crash JSON.
    ///
    /// `callStackSymbols` lines look like:
    ///
    ///     3   TRANSFLO   0x000000010b2b1c40 -[AddRecipientController viewDidLoad] + 128
    ///
    /// The runtime has already resolved the symbol, so these frames are readable in the
    /// dashboard immediately, with no dSYM lookup. The addresses and the image table go with them:
    /// a dSYM adds the file and line, and the names of an App Store build, which the runtime
    /// cannot see because they are stripped from it.
    static func encodeException(
        path: String, sessionId: String, images: [TFKitBinaryImage] = [], appModules: Set<String> = Self.appModules()
    ) -> Data? {
        guard let data = try? Data(contentsOf: URL(fileURLWithPath: path)),
              let record = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { return nil }

        let symbols = record["frames"] as? [String] ?? []
        let addresses = record["returnAddresses"] as? [String] ?? []

        let frames: [[String: Any]] = symbols.enumerated().map { index, line in
            var frame: [String: Any] = [:]
            if let parsed = parseSymbolLine(line) {
                if let symbol = parsed.symbol { frame["symbol"] = symbol }
                frame["module"] = parsed.module
                frame["app"] = appModules.contains(parsed.module)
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
                "images": payload(for: images),
            ] as [String: Any],
        ]
        return try? JSONSerialization.data(withJSONObject: payload)
    }

    /// The binaries that are the app's own code: the executable and the frameworks it embeds.
    /// A list of Apple's would never be complete, and a missed one titles the issue "SwiftUI".
    public static func appModules(in bundle: Bundle = .main) -> Set<String> {
        var names = Set<String>()
        if let executable = bundle.executableURL?.lastPathComponent {
            names.insert(executable)
            // Debug builds keep the code in a dylib beside a stub executable.
            names.insert(executable + ".debug.dylib")
        }
        let embedded = bundle.privateFrameworksPath
            .flatMap { try? FileManager.default.contentsOfDirectory(atPath: $0) } ?? []
        for item in embedded where item.hasSuffix(".framework") {
            names.insert((item as NSString).deletingPathExtension)
        }
        return names
    }

    /// Splits `"3   TRANSFLO   0x10b2b1c40 -[Foo bar] + 128"` into its module and symbol. The
    /// module can contain spaces ("My App"), so the address is what separates the two.
    /// Returns nil for anything that does not match, so the raw line is kept verbatim rather
    /// than mangled. The symbol is nil when the runtime had none: it then prints the binary's own
    /// name, which would read as a function called "TRANSFLO".
    static func parseSymbolLine(_ line: String) -> (module: String, address: String, symbol: String?)? {
        let parts = line.split(separator: " ", omittingEmptySubsequences: true).map(String.init)
        guard parts.count >= 4, Int(parts[0]) != nil,
              let address = parts.firstIndex(where: { $0.hasPrefix("0x") }),
              address >= 2, address + 1 < parts.count else { return nil }
        let module = parts[1..<address].joined(separator: " ")
        var symbol = parts[(address + 1)...].joined(separator: " ")
        // Drop the trailing "+ 128" byte offset; the address already carries it.
        if let plus = symbol.range(of: " + ", options: .backwards) {
            symbol = String(symbol[..<plus.lowerBound])
        }
        return (module, parts[address], symbol == module || symbol.hasPrefix("0x") ? nil : symbol)
    }

    /// The frames of a `Thread.callStackSymbols` text, and only the images they are in: the whole
    /// table is several hundred entries, too much to send with every handled error.
    public static func parseCallStack(
        _ stack: String, images: [TFKitBinaryImage] = TFBinaryImages.loaded, appModules: Set<String> = Self.appModules()
    ) -> (frames: [TFKitStackFrame], images: [TFKitBinaryImage]) {
        var used: [String: TFKitBinaryImage] = [:]
        let frames = stack.split(separator: "\n").compactMap { line -> TFKitStackFrame? in
            guard let parsed = parseSymbolLine(String(line)) else { return nil }
            if let address = UInt64(parsed.address.dropFirst(2), radix: 16),
               let image = images.first(where: { $0.contains(address) }) {
                used[image.base] = image
            }
            return TFKitStackFrame(
                symbol: parsed.symbol, module: parsed.module, address: parsed.address,
                isApp: appModules.contains(parsed.module)
            )
        }
        return (frames, images.filter { used[$0.base] != nil })
    }
}
