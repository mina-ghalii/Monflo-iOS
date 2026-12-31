import Foundation
import MachO

/// A loaded Mach-O image, as the backend needs it to symbolicate.
///
/// `TFKit`-prefixed to stay distinct from the Kotlin core's `TFBinaryImage`.
public struct TFKitBinaryImage: Codable {
    public let name: String
    public let uuid: String?
    /// Where `__TEXT` is actually mapped: the segment's link-time `vmaddr` plus the ASLR slide.
    ///
    /// Not the slide on its own. The slide only equals the load address for images linked at
    /// vmaddr 0 (most dylibs); the main executable is linked at 0x100000000, so recording the
    /// slide made its frames attribute to the wrong image and symbolicate to plausible-looking
    /// nonsense.
    public let base: String
    /// `__TEXT` size, so an address can be tested against a real range instead of guessed at
    /// by "nearest base below" — which silently picks the wrong image for any address that
    /// falls in a gap between mappings.
    public let size: UInt64
    public let arch: String?

    func contains(_ address: UInt64) -> Bool {
        guard let start = UInt64(base.dropFirst(2), radix: 16) else { return false }
        return address >= start && address - start < size
    }
}

/// Captures the loaded-image table.
///
/// This has to be written **at install time, not at crash time**, and not on the next launch:
///  - a signal handler cannot walk the dyld table safely (it takes a lock and allocates);
///  - the next launch has different ASLR slides, so its table would map the crashed process's
///    addresses to the wrong symbols — quietly, and with plausible-looking results.
///
/// The table is effectively fixed for a process once the app has finished launching; `dlopen`
/// after that point is rare in an app like TRANSFLO, and a missing late image degrades one frame
/// rather than the whole report.
public enum TFBinaryImages {

    /// The table as first asked for. Walking several hundred images for every handled error would
    /// cost milliseconds, and what loads later is almost never the app's own code.
    public static let loaded = snapshot()

    public static func snapshot() -> [TFKitBinaryImage] {
        var images: [TFKitBinaryImage] = []
        let count = _dyld_image_count()

        for index in 0..<count {
            guard let rawName = _dyld_get_image_name(index),
                  let header = _dyld_get_image_header(index) else { continue }

            let path = String(cString: rawName)
            let slide = _dyld_get_image_vmaddr_slide(index)
            guard let text = textSegment(of: header) else { continue }

            images.append(
                TFKitBinaryImage(
                    name: (path as NSString).lastPathComponent,
                    uuid: uuid(of: header),
                    base: "0x" + String(UInt(bitPattern: slide) &+ UInt(text.vmaddr), radix: 16),
                    size: text.vmsize,
                    arch: architecture(of: header)
                )
            )
        }
        return images
    }

    /// Reads `LC_UUID` out of the Mach-O load commands. Without this the backend cannot pick the
    /// matching dSYM, and every native frame stays an unresolved hex address.
    private static func uuid(of header: UnsafePointer<mach_header>) -> String? {
        let is64 = header.pointee.magic == MH_MAGIC_64 || header.pointee.magic == MH_CIGAM_64
        let headerSize = is64 ? MemoryLayout<mach_header_64>.size : MemoryLayout<mach_header>.size

        var cursor = UnsafeRawPointer(header).advanced(by: headerSize)

        for _ in 0..<header.pointee.ncmds {
            let command = cursor.assumingMemoryBound(to: load_command.self).pointee
            if command.cmd == LC_UUID {
                let uuidCommand = cursor.assumingMemoryBound(to: uuid_command.self).pointee
                // By value. A pointer taken with `withUnsafeBytes` and used after its closure is
                // dangling: an optimised build then gave every image the same leftover bytes, a new
                // set on each launch, and no release crash ever matched its dSYM.
                return UUID(uuid: uuidCommand.uuid).uuidString
            }
            guard command.cmdsize > 0 else { return nil }
            cursor = cursor.advanced(by: Int(command.cmdsize))
        }
        return nil
    }

    /// Reads the `__TEXT` segment's link-time address and size from the load commands.
    ///
    /// Walks the same command list as `uuid(of:)`; kept separate rather than merged so each
    /// reads as one idea, since this runs once at launch and not on any hot path.
    private static func textSegment(
        of header: UnsafePointer<mach_header>
    ) -> (vmaddr: UInt64, vmsize: UInt64)? {
        let is64 = header.pointee.magic == MH_MAGIC_64 || header.pointee.magic == MH_CIGAM_64
        let headerSize = is64 ? MemoryLayout<mach_header_64>.size : MemoryLayout<mach_header>.size
        var cursor = UnsafeRawPointer(header).advanced(by: headerSize)

        for _ in 0..<header.pointee.ncmds {
            let command = cursor.assumingMemoryBound(to: load_command.self).pointee
            if command.cmd == LC_SEGMENT_64 {
                let segment = cursor.assumingMemoryBound(to: segment_command_64.self).pointee
                if withUnsafeBytes(of: segment.segname, { raw in
                    raw.prefix(6).elementsEqual("__TEXT".utf8)
                }) {
                    return (segment.vmaddr, segment.vmsize)
                }
            } else if command.cmd == LC_SEGMENT {
                let segment = cursor.assumingMemoryBound(to: segment_command.self).pointee
                if withUnsafeBytes(of: segment.segname, { raw in
                    raw.prefix(6).elementsEqual("__TEXT".utf8)
                }) {
                    return (UInt64(segment.vmaddr), UInt64(segment.vmsize))
                }
            }
            guard command.cmdsize > 0 else { return nil }
            cursor = cursor.advanced(by: Int(command.cmdsize))
        }
        return nil
    }

    private static func architecture(of header: UnsafePointer<mach_header>) -> String? {
        switch header.pointee.cputype {
        case CPU_TYPE_ARM64: return "arm64"
        case CPU_TYPE_X86_64: return "x86_64"
        default: return nil
        }
    }
}
