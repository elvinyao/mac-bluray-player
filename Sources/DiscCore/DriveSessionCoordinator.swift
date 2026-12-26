import Foundation

/// Exclusive role holding access to a physical optical drive.
public enum DriveLeaseRole: String, Sendable, Equatable {
    case inspecting
    case playing
    case ripping
    case burning
}

/// Active exclusive lease on an optical drive.
public struct DriveLease: Sendable, Equatable, Identifiable {
    public let id: UUID
    public let driveID: String
    public let role: DriveLeaseRole
    public let acquiredAt: Date

    public init(id: UUID = UUID(), driveID: String, role: DriveLeaseRole, acquiredAt: Date = Date()) {
        self.id = id
        self.driveID = driveID
        self.role = role
        self.acquiredAt = acquiredAt
    }
}

/// Errors thrown when optical drive exclusivity rules are violated.
public enum DriveSessionError: Error, Sendable, Equatable, LocalizedError {
    case driveBusy(driveID: String, currentRole: DriveLeaseRole, requestedRole: DriveLeaseRole)

    public var errorDescription: String? {
        switch self {
        case let .driveBusy(driveID, currentRole, requestedRole):
            return "Optical drive '\(driveID)' is currently busy with '\(currentRole.rawValue)' and cannot start '\(requestedRole.rawValue)'."
        }
    }
}

/// Serializes exclusive access to each physical optical drive across inspection, playback,
/// ripping (`makemkvcon`), and burning (`DiscRecording` / `drutil`), and filters out
/// virtual disk images (`IOHDIXHDDrive`) created during UDF mastering.
public actor DriveSessionCoordinator {
    private var activeLeases: [String: DriveLease] = [:]

    public init() {}

    /// Acquire an exclusive lease on `driveID` for the requested `role`.
    public func acquire(driveID: String, role: DriveLeaseRole) throws -> DriveLease {
        if let existing = activeLeases[driveID] {
            throw DriveSessionError.driveBusy(
                driveID: driveID,
                currentRole: existing.role,
                requestedRole: role
            )
        }
        let lease = DriveLease(driveID: driveID, role: role)
        activeLeases[driveID] = lease
        return lease
    }

    /// Release a previously acquired lease. Only matches if the lease ID is still active.
    public func release(_ lease: DriveLease) {
        if activeLeases[lease.driveID]?.id == lease.id {
            activeLeases.removeValue(forKey: lease.driveID)
        }
    }

    /// Return the current lease for `driveID`, if any.
    public func currentLease(for driveID: String) -> DriveLease? {
        activeLeases[driveID]
    }

    /// Returns true if an IOKit / DiskArbitration device represents a virtual disk image
    /// (such as a temporary `.dmg` / UDF staging image mounted during burning) rather than
    /// a physical optical drive.
    public static func isVirtualDiskImage(
        ioRegistryClass: String? = nil,
        deviceModel: String? = nil,
        protocolName: String? = nil,
        devicePath: String? = nil
    ) -> Bool {
        for candidate in [ioRegistryClass, devicePath].compactMap({ $0 }) {
            if candidate.localizedCaseInsensitiveContains("IOHDIXHDDrive") ||
               candidate.localizedCaseInsensitiveContains("AppleDiskImage") {
                return true
            }
        }
        if let model = deviceModel,
           model.localizedCaseInsensitiveContains("Disk Image") {
            return true
        }
        if let proto = protocolName,
           proto.localizedCaseInsensitiveContains("Disk Image") ||
           proto.localizedCaseInsensitiveContains("Virtual Interface") {
            return true
        }
        return false
    }
}
