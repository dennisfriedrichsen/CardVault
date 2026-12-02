import Foundation
import IOKit

/// What a disk's bytes ultimately sit on, one layer at a time.
///
/// Disk Arbitration's "whole disk" is only the outermost disk *it* describes, and two kinds of
/// disk stop it short of the hardware. An APFS volume's whole disk is the synthesized container
/// (`disk3`), not the drive holding the container's physical store (`disk0`), so two APFS
/// containers on two partitions of one drive look like two devices. A disk image is a whole disk
/// of its own (`Protocol: Disk Image`) with nothing above it at all, so two images in one folder
/// look like two drives. Either way a Backup that dies with its Primary was reported as
/// independent of it. The physical device is found by walking the I/O Registry outward instead,
/// and for an image by continuing from the volume that holds the image file.
public enum StorageBacking: Hashable, Sendable {
    /// Outermost whole disk below which the registry shows nothing further, e.g. `disk0`.
    case device(String)
    /// The disk is a disk image whose bytes live in this file.
    case imageFile(String)
}

/// A mount as `getfsstat` lists it: the BSD device behind it, or nil for a mount with none,
/// such as a network share.
public struct MountedDevice: Hashable, Sendable {
    public let mountPoint: String
    public let device: String?

    public init(mountPoint: String, device: String?) {
        self.mountPoint = mountPoint
        self.device = device
    }
}

/// Resolves a BSD name to the physical device it lives on, or nil when that cannot be known.
/// Nil never means "separate": an identity without a physical device can prove neither sharing
/// nor separation, which is the same promise the URL-metadata fallback keeps.
public struct PhysicalDeviceResolver: Sendable {
    private let backing: @Sendable (String) -> StorageBacking?
    private let mounts: @Sendable () -> [MountedDevice]

    public init(backing: @escaping @Sendable (String) -> StorageBacking?,
                mounts: @escaping @Sendable () -> [MountedDevice]) {
        self.backing = backing
        self.mounts = mounts
    }

    public static let system = PhysicalDeviceResolver(backing: IORegistryBacking.backing(of:),
                                                      mounts: MountTable.devices)

    public func physicalDevice(of bsdName: String) -> String? {
        var current = bsdName
        var visited: Set<String> = []
        // An image inside an image is legitimate but rare; a cycle is not, and the bound keeps a
        // registry that answers inconsistently from hanging preflight.
        for _ in 0..<8 {
            guard visited.insert(current).inserted, let step = backing(current) else { return nil }
            switch step {
            case .device(let device):
                return device
            case .imageFile(let path):
                guard let host = hostDevice(ofFile: path) else { return nil }
                current = host
            }
        }
        return nil
    }

    /// The device of the mount holding a file, by the longest mount point that contains its path.
    /// Matched against the mount table rather than asked of the file, because a sandboxed app has
    /// no access to an image file the user never chose, only to the volume mounted from it. A
    /// file whose nearest mount has no device — an image on a network share — has no answer;
    /// falling through to a shorter mount point would name the boot disk instead.
    func hostDevice(ofFile path: String) -> String? {
        let components = URL(filePath: path).standardizedFileURL.pathComponents
        let holder = mounts()
            .filter { mount in
                let prefix = URL(filePath: mount.mountPoint).standardizedFileURL.pathComponents
                return components.count > prefix.count && Array(components.prefix(prefix.count)) == prefix
            }
            .max { URL(filePath: $0.mountPoint).pathComponents.count < URL(filePath: $1.mountPoint).pathComponents.count }
        return holder?.device
    }
}

enum IORegistryBacking {
    /// Walks from the disk's `IOMedia` toward the registry root. The last whole `IOMedia` passed is
    /// the outermost disk — for APFS the physical store's drive, since the container sits on top of
    /// it — unless a disk-image driver is passed first, in which case the image file is the answer.
    ///
    /// Both disk-image drivers are recognised: `AppleDiskImageDevice` (DiskImages2, `DiskImageURL`)
    /// and `IOHDIXHDDriveOutKernel` (`hdiutil`'s own, `image-path`). Each is followed by its first
    /// parent only, so a Fusion or RAID set resolves to one of its members; a member is still a
    /// device the others depend on, so sharing it is still a fact.
    static func backing(of bsdName: String) -> StorageBacking? {
        guard let matching = IOBSDNameMatching(kIOMainPortDefault, 0, bsdName) else { return nil }
        var entry = IOServiceGetMatchingService(kIOMainPortDefault, matching)
        guard entry != IO_OBJECT_NULL else { return nil }
        var outermost: String?
        while entry != IO_OBJECT_NULL {
            if let image = imagePath(of: entry) {
                IOObjectRelease(entry)
                return .imageFile(image)
            }
            if IOObjectConformsTo(entry, "IOMedia") != 0,
               property("Whole", of: entry) as? Bool == true,
               let name = property("BSD Name", of: entry) as? String {
                outermost = name
            }
            var parent: io_registry_entry_t = IO_OBJECT_NULL
            let result = IORegistryEntryGetParentEntry(entry, kIOServicePlane, &parent)
            IOObjectRelease(entry)
            entry = result == KERN_SUCCESS ? parent : IO_OBJECT_NULL
        }
        return outermost.map(StorageBacking.device)
    }

    private static func imagePath(of entry: io_registry_entry_t) -> String? {
        if let url = property("DiskImageURL", of: entry) as? String {
            return URL(string: url)?.path(percentEncoded: false)
        }
        switch property("image-path", of: entry) {
        case let data as Data: return String(decoding: data.prefix { $0 != 0 }, as: UTF8.self)
        case let text as String: return text
        default: return nil
        }
    }

    private static func property(_ key: String, of entry: io_registry_entry_t) -> Any? {
        IORegistryEntryCreateCFProperty(entry, key as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue()
    }
}

enum MountTable {
    /// `getmntinfo_r_np` rather than `getmntinfo`, whose shared buffer the next caller on any
    /// thread may overwrite while this one is still reading it.
    static func devices() -> [MountedDevice] {
        var table: UnsafeMutablePointer<statfs>?
        let count = getmntinfo_r_np(&table, MNT_NOWAIT)
        guard count > 0, let table else { return [] }
        defer { free(table) }
        return UnsafeBufferPointer(start: table, count: Int(count)).map { entry in
            var entry = entry
            let mountPoint = withUnsafeBytes(of: &entry.f_mntonname) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
            let source = withUnsafeBytes(of: &entry.f_mntfromname) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
            return MountedDevice(mountPoint: mountPoint,
                                 device: source.hasPrefix("/dev/") ? String(source.dropFirst(5)) : nil)
        }
    }
}
