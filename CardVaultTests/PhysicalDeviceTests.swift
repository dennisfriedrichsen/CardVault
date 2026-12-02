import Foundation
import Testing
@testable import CardVaultCore

/// The registry and mount table as this Mac might report them: an internal SSD behind the boot
/// container, an external drive with two APFS containers, and disk images in a folder on each.
private let registry: [String: StorageBacking] = [
    "disk3s1s1": .device("disk0"), "disk3s5": .device("disk0"),
    "disk6s1": .device("disk5"), "disk7s1": .device("disk5"),
    "disk10s1": .imageFile("/Users/me/CardVaultTestVolumes/CVT_APFS.sparseimage"),
    "disk12s1": .imageFile("/Users/me/CardVaultTestVolumes/CVT_HFS.sparseimage"),
    "disk14s1": .imageFile("/Volumes/Archive/Images/ON_DRIVE.sparseimage"),
    "disk16s1": .imageFile("/Volumes/share/OVER_NETWORK.sparseimage"),
    "disk18s1": .imageFile("/Volumes/CVT_APFS/NESTED.sparseimage"),
    "disk20s1": .imageFile("/Volumes/LOOP/LOOP.sparseimage")
]

private let mountTable: [MountedDevice] = [
    MountedDevice(mountPoint: "/", device: "disk3s1s1"),
    MountedDevice(mountPoint: "/System/Volumes/Data", device: "disk3s5"),
    MountedDevice(mountPoint: "/Volumes/Archive", device: "disk6s1"),
    MountedDevice(mountPoint: "/Volumes/Archive 2", device: "disk7s1"),
    MountedDevice(mountPoint: "/Volumes/CVT_APFS", device: "disk10s1"),
    MountedDevice(mountPoint: "/Volumes/share", device: nil),
    MountedDevice(mountPoint: "/Volumes/LOOP", device: "disk20s1")
]

private let resolver = PhysicalDeviceResolver(backing: { registry[$0] }, mounts: { mountTable })

@Suite("Physical device behind a volume")
struct PhysicalDeviceTests {
    @Test("Two APFS containers on partitions of one drive resolve to that drive")
    func apfsContainersShareTheirDrive() {
        #expect(resolver.physicalDevice(of: "disk6s1") == "disk5")
        #expect(resolver.physicalDevice(of: "disk7s1") == "disk5")
    }

    @Test("Two disk images in one folder resolve to the drive holding the folder")
    func imagesResolveToTheirHostDrive() {
        #expect(resolver.physicalDevice(of: "disk10s1") == "disk0")
        #expect(resolver.physicalDevice(of: "disk12s1") == "disk0")
        #expect(resolver.physicalDevice(of: "disk14s1") == "disk5")
    }

    @Test("An image inside an image resolves through both")
    func nestedImage() {
        #expect(resolver.physicalDevice(of: "disk18s1") == "disk0")
    }

    /// The share's mount point is the longest match, so the boot disk at `/` must not answer for it.
    @Test("An image on a network share, an unknown disk, or a cycle resolves to nothing")
    func unresolvable() {
        #expect(resolver.physicalDevice(of: "disk16s1") == nil)
        #expect(resolver.physicalDevice(of: "disk99s1") == nil)
        #expect(resolver.physicalDevice(of: "disk20s1") == nil)
    }

    @Test("A mount point matches whole path components, not a string prefix")
    func mountPointMatchesComponents() {
        #expect(resolver.hostDevice(ofFile: "/Volumes/Archive 2/x.dmg") == "disk7s1")
        #expect(resolver.hostDevice(ofFile: "/Volumes/Archive/x.dmg") == "disk6s1")
        #expect(resolver.hostDevice(ofFile: "/Volumes/ArchiveX/x.dmg") == "disk3s1s1")
    }

    @Test("Volumes on two images on one drive warn as the same device")
    func imagesOnOneDriveWarn() {
        let provider = StubTopology(nodes: [
            "/Volumes/CVT_APFS": ("disk10s1", "disk10"),
            "/Volumes/CVT_HFS": ("disk12s1", "disk12")
        ], physical: resolver)
        let identities = VolumeIdentityResolver(provider: provider, factsProvider: { _ in URLResourceVolumeFacts() },
                                                mountProvider: { _ in nil }, mountPointProvider: { $0 })
        let primary = identities.identity(for: URL(filePath: "/Volumes/CVT_APFS"), defaultName: "A")
        let backup = identities.identity(for: URL(filePath: "/Volumes/CVT_HFS"), defaultName: "B")
        #expect(primary.relation(to: backup) == .sameDevice)
        #expect(!primary.isOnSeparateHardware(from: backup))
    }

    @Test("A volume whose drive cannot be resolved claims neither sharing nor separation")
    func unresolvedIdentityProvesNothing() {
        let provider = StubTopology(nodes: [
            "/Volumes/OVER_NETWORK": ("disk16s1", "disk16"),
            "/Volumes/Archive": ("disk6s1", "disk6")
        ], physical: resolver)
        let identities = VolumeIdentityResolver(provider: provider, factsProvider: { _ in URLResourceVolumeFacts() },
                                                mountProvider: { _ in nil }, mountPointProvider: { $0 })
        let image = identities.identity(for: URL(filePath: "/Volumes/OVER_NETWORK"), defaultName: "A")
        let drive = identities.identity(for: URL(filePath: "/Volumes/Archive"), defaultName: "B")
        #expect(image.identitySource == .diskArbitration)
        #expect(image.physicalStoreIdentifier == nil)
        #expect(!image.isOnSeparateHardware(from: drive))
        #expect(image.relation(to: drive) != .sameDevice)
    }
}

/// Disk Arbitration's answer reduced to the two names it supplies, with the physical device
/// filled in by the resolver under test, as `DiskArbitrationTopologyProvider` does.
private struct StubTopology: VolumeTopologyProvider {
    let nodes: [String: (partition: String, whole: String)]
    let physical: PhysicalDeviceResolver

    func topology(forVolumeAt url: URL) throws -> VolumeTopologyNode {
        guard let names = nodes[url.path] else { throw VolumeTopologyError.notFound(path: url.path) }
        return VolumeTopologyNode(partitionIdentifier: names.partition, wholeDeviceIdentifier: names.whole,
                                  physicalDeviceIdentifier: physical.physicalDevice(of: names.partition),
                                  volumeUUID: UUID())
    }
}

/// The real registry and mount table. The boot volume is an APFS volume on every supported Mac,
/// so its Disk Arbitration whole disk is a synthesized container and never the drive.
@Suite("Physical device on this Mac")
struct SystemPhysicalDeviceTests {
    @Test("The boot volume resolves past its APFS container to a physical drive")
    func bootVolumeResolvesToDrive() throws {
        let node = try DiskArbitrationTopologyProvider().topology(forVolumeAt: URL(filePath: "/"))
        let physical = try #require(node.physicalDeviceIdentifier)
        #expect(physical.wholeMatch(of: /disk[0-9]+/) != nil)
        #expect(physical != node.wholeDeviceIdentifier)
    }

    @Test("The mount table names the boot volume's device")
    func mountTableHasBootVolume() {
        let root = MountTable.devices().first { $0.mountPoint == "/" }
        #expect(root?.device?.hasPrefix("disk") == true)
    }

    /// Every image already mounted — the Simulator runtimes, on any Mac with Xcode — read through
    /// the same registry properties and mount table a sandboxed app uses, since this suite also
    /// runs hosted in the app. Only an image on a network share may stay unresolved.
    @Test("Every disk image mounted on this Mac resolves to a physical drive")
    func mountedImagesResolve() {
        let mounts = MountTable.devices()
        let images = mounts.compactMap { mount -> (String, String)? in
            guard let device = mount.device,
                  case .imageFile(let path) = IORegistryBacking.backing(of: device) else { return nil }
            return (device, path)
        }
        for (device, path) in images {
            let host = PhysicalDeviceResolver.system.hostDevice(ofFile: path)
            guard host != nil else { continue }
            let physical = PhysicalDeviceResolver.system.physicalDevice(of: device)
            #expect(physical?.wholeMatch(of: /disk[0-9]+/) != nil, "\(device) from \(path)")
            #expect(physical.map { IORegistryBacking.backing(of: $0) } == .device(physical!), "\(device) from \(path)")
        }
    }

    /// Mounts two real images from one temporary folder, which is what `make-test-volumes.sh`
    /// does and what #121 was found with. The sandboxed test host cannot run `hdiutil`.
    @Test("Two real disk images in one folder are the same device as the disk holding them",
          .enabled(if: ProcessInfo.processInfo.environment["APP_SANDBOX_CONTAINER_ID"] == nil),
          .timeLimit(.minutes(1)))
    func realImagesShareTheirHostDrive() throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "cardvault-images-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let names = ["CVI_A_\(UUID().uuidString.prefix(6))", "CVI_B_\(UUID().uuidString.prefix(6))"]
        var mounts: [URL] = []
        defer { for mount in mounts { _ = try? hdiutil(["detach", "-force", "-quiet", mount.path]) } }
        for name in names {
            let image = folder.appending(path: name).path
            _ = try hdiutil(["create", "-quiet", "-size", "20m", "-type", "SPARSE", "-fs", "APFS",
                             "-volname", name, image])
            let plist = try hdiutil(["attach", "-plist", "-nobrowse", "-mountrandom", folder.path, "\(image).sparseimage"])
            mounts.append(try #require(mountPoint(fromAttachPlist: plist)))
        }
        let identities = VolumeIdentityResolver(provider: DiskArbitrationTopologyProvider())
        let first = identities.identity(for: mounts[0], defaultName: "A")
        let second = identities.identity(for: mounts[1], defaultName: "B")
        let host = identities.identity(for: folder, defaultName: "host")
        #expect(first.physicalStoreIdentifier != nil)
        #expect(first.physicalStoreIdentifier == host.physicalStoreIdentifier)
        #expect(first.relation(to: second) == .sameDevice)
        #expect(!first.isOnSeparateHardware(from: second))
    }

    private func hdiutil(_ arguments: [String]) throws -> Data {
        let process = Process()
        process.executableURL = URL(filePath: "/usr/bin/hdiutil")
        process.arguments = arguments
        let output = Pipe()
        process.standardOutput = output
        try process.run()
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        try #require(process.terminationStatus == 0, "hdiutil \(arguments.first ?? "") failed")
        return data
    }

    private func mountPoint(fromAttachPlist data: Data) -> URL? {
        let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any]
        let entities = plist?["system-entities"] as? [[String: Any]] ?? []
        return entities.compactMap { $0["mount-point"] as? String }.first.map { URL(filePath: $0) }
    }
}
