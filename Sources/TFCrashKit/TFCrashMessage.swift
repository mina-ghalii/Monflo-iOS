import Darwin
import MachO

/// The sentence the system left behind for the crash report: `fatalError("no route")`, "Index out of
/// range", "BUG IN CLIENT OF LIBDISPATCH…".
///
/// A Swift trap is a bare SIGTRAP; its message goes to stderr and to a `__crash_info` section that
/// Apple's crash reporter reads from the dead process. This reads the same place. The addresses are
/// looked up at install time, because walking the loaded images is not safe inside a handler.
enum TFCrashMessage {

    /// The libraries whose message explains the crash. libsystem_c is left out: "abort() called" says
    /// what the signal already did, and would hide a better one.
    private static let libraries = ["/libswiftCore.dylib", "/libswift_Concurrency.dylib", "/libdispatch.dylib", "/libobjc.A.dylib"]
    private static let segments = ["__DATA", "__DATA_DIRTY", "__DATA_CONST", "__AUTH", "__AUTH_CONST"]

    /// Offsets in `crashreporter_annotations_t`: a version, then five pointer-sized fields.
    private static let messageOffsets: (Int, Int) = (8, 32)
    private static let annotationSize: UInt = 40

    private static let maxAnnotations = 8
    static let maxLength = 2048
    private nonisolated(unsafe) static let annotations = UnsafeMutablePointer<UInt>.allocate(capacity: maxAnnotations)
    private nonisolated(unsafe) static var annotationCount = 0
    private nonisolated(unsafe) static let buffer = UnsafeMutablePointer<UInt8>.allocate(capacity: maxLength)
    private nonisolated(unsafe) static let pointer = UnsafeMutablePointer<UInt>.allocate(capacity: 1)
    private nonisolated(unsafe) static let copied = UnsafeMutablePointer<vm_size_t>.allocate(capacity: 1)
    private nonisolated(unsafe) static var pageSize: UInt = 4096

    /// Finds the annotations. Ordinary code: call when installing the handlers.
    static func prepare() {
        pageSize = UInt(getpagesize())
        annotationCount = 0
        for library in libraries {
            for index in 0..<_dyld_image_count() where annotationCount < maxAnnotations {
                guard let name = _dyld_get_image_name(index), String(cString: name).hasSuffix(library),
                      let header = _dyld_get_image_header(index) else { continue }
                let header64 = UnsafeRawPointer(header).assumingMemoryBound(to: mach_header_64.self)
                for segment in segments {
                    var size: UInt = 0
                    guard let section = getsectiondata(header64, segment, "__crash_info", &size), size >= annotationSize else { continue }
                    annotations[annotationCount] = UInt(bitPattern: section)
                    annotationCount += 1
                    break
                }
            }
        }
    }

    /// Hands the first message found to `body`, as bytes. Async-signal-safe: no allocation, and
    /// memory is copied by the kernel, so a bad pointer is an error code and not a second crash.
    static func withMessage(_ body: (UnsafePointer<UInt8>, Int) -> Void) {
        var index = 0
        while index < annotationCount {
            let base = annotations[index]
            index += 1
            if send(at: base + UInt(messageOffsets.0), body) { return }
            if send(at: base + UInt(messageOffsets.1), body) { return }
        }
    }

    private static func send(at field: UInt, _ body: (UnsafePointer<UInt8>, Int) -> Void) -> Bool {
        guard copy(field, 8, UnsafeMutableRawPointer(pointer)), pointer.pointee != 0 else { return false }
        let length = readString(pointer.pointee)
        guard length > 0 else { return false }
        body(buffer, length)
        return true
    }

    /// Copies page by page: a string near the end of a mapping has nothing readable after it.
    private static func readString(_ address: UInt) -> Int {
        var length = 0
        while length < maxLength {
            let from = address + UInt(length)
            let chunk = min(maxLength - length, Int(pageSize - from % pageSize))
            guard copy(from, chunk, UnsafeMutableRawPointer(buffer + length)) else { return length }
            var offset = 0
            while offset < chunk {
                if buffer[length + offset] == 0 { return length + offset }
                offset += 1
            }
            length += chunk
        }
        return length
    }

    private static func copy(_ address: UInt, _ size: Int, _ target: UnsafeMutableRawPointer) -> Bool {
        vm_read_overwrite(mach_task_self_, vm_address_t(address), vm_size_t(size),
                          vm_address_t(UInt(bitPattern: target)), copied) == KERN_SUCCESS
    }
}
