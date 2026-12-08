import Foundation

/// Runs reads that touch a mount the user chose, away from the caller.
///
/// A URL resource or `statfs` read on a share whose server has stopped answering
/// blocks in the kernel until the server returns: macOS mounts NFS `hard` by
/// default. On the main actor that is a beachball with no way out. On Swift's
/// cooperative pool it is worse in a quieter way, because that pool has one
/// thread per core and a few stalled reads would starve every task in the app.
/// So the work runs on a queue of its own, whose threads can block without
/// holding up anything but the answer.
public enum MountIO {
    private static let queue = DispatchQueue(label: "CardVault.mount-io", qos: .userInitiated,
                                             attributes: .concurrent)

    public static func run<T: Sendable>(_ work: @escaping @Sendable () -> T) async -> T {
        await withCheckedContinuation { continuation in
            queue.async { continuation.resume(returning: work()) }
        }
    }
}

extension VolumeIdentityResolver {
    /// `identity(for:defaultName:assumeRemovable:)`, without blocking the caller
    /// while a stalled mount keeps it waiting.
    public func resolvedIdentity(for url: URL, defaultName: String,
                                 assumeRemovable: Bool = false) async -> VolumeIdentity {
        await MountIO.run { identity(for: url, defaultName: defaultName, assumeRemovable: assumeRemovable) }
    }
}

extension TransferPreflightService {
    /// `validate(_:)` reads capacity, readability, and case sensitivity at every
    /// destination, which can stall on a share just as identity can.
    public func validated(_ plan: TransferPlan) async -> PreflightResult {
        await MountIO.run { validate(plan) }
    }
}

/// A destination folder the user chose, with the volume identity once known.
public struct DestinationSelection: Sendable {
    public let label: String
    public let url: URL
    /// Nil while the identity is still being resolved.
    public let volume: VolumeIdentity?

    public init(label: String, url: URL, volume: VolumeIdentity?) {
        self.label = label
        self.url = url
        self.volume = volume
    }
}

extension TransferPlan {
    /// The plan for the current selections, or nil while anything it needs is
    /// missing — including a volume identity that is still being resolved.
    ///
    /// Preflight judges independence, capacity, and format by the identities in
    /// the plan. A stand-in identity built from the folder name alone would claim
    /// nothing about the device, so a same-device backup would pass unwarned; a
    /// plan with no identity yet is no plan at all.
    public static func assemble(name: String, mode: TransferMode, sourceURL: URL?,
                                sourceVolume: VolumeIdentity?, files: [SourceFile]?,
                                destinations: [DestinationSelection]) -> TransferPlan? {
        guard let sourceURL, let sourceVolume, let files, !destinations.isEmpty,
              !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        var plans: [DestinationPlan] = []
        for destination in destinations {
            guard let volume = destination.volume else { return nil }
            plans.append(DestinationPlan(label: destination.label, rootPath: destination.url.path, volume: volume))
        }
        return TransferPlan(name: name, mode: mode, sourceRootPath: sourceURL.path,
                            sourceVolume: sourceVolume, files: files, destinations: plans)
    }
}
