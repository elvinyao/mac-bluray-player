import Combine
import DiskArbitration
import Foundation

/// Monitors physical USB/internal optical drives and mounted Blu-ray/DVD discs via macOS
/// `DiskArbitration`, filtering out virtual disk images (`IOHDIXHDDrive`) used during UDF staging.
@MainActor
public final class OpticalDriveMonitor: ObservableObject {
    @Published public private(set) var drives: [OpticalDrive] = []
    @Published public private(set) var lastError: String?

    private var session: DASession?
    private let daQueue = DispatchQueue(label: "com.elvinyao.mac-bluray-player.diskarbitration")
    private var contextPointer: UnsafeMutableRawPointer?
    private var drivesByBSD: [String: OpticalDrive] = [:]

    public init() {}

    deinit {
        if let session {
            DASessionSetDispatchQueue(session, nil)
        }
        if let contextPointer {
            Unmanaged<OpticalDriveMonitor>.fromOpaque(contextPointer).release()
        }
    }

    /// Starts observing optical drives and mounted optical volumes.
    public func start() {
        guard session == nil else { return }
        guard let daSession = DASessionCreate(kCFAllocatorDefault) else {
            lastError = "Failed to initialize macOS DiskArbitration session."
            return
        }

        let ptr = Unmanaged.passRetained(self).toOpaque()
        self.contextPointer = ptr
        self.session = daSession

        DARegisterDiskAppearedCallback(daSession, nil, opticalDiskAppearedCallback, ptr)
        DARegisterDiskDisappearedCallback(daSession, nil, opticalDiskDisappearedCallback, ptr)
        DARegisterDiskDescriptionChangedCallback(daSession, nil, nil, opticalDiskChangedCallback, ptr)
        DASessionSetDispatchQueue(daSession, daQueue)
    }

    /// Stops DiskArbitration monitoring and releases the retained callback context.
    public func stop() {
        guard let daSession = session else { return }
        if let ptr = contextPointer {
            DAUnregisterCallback(daSession, unsafeBitCast(opticalDiskAppearedCallback as DADiskAppearedCallback, to: UnsafeMutableRawPointer.self), ptr)
            DAUnregisterCallback(daSession, unsafeBitCast(opticalDiskDisappearedCallback as DADiskDisappearedCallback, to: UnsafeMutableRawPointer.self), ptr)
            DAUnregisterCallback(daSession, unsafeBitCast(opticalDiskChangedCallback as DADiskDescriptionChangedCallback, to: UnsafeMutableRawPointer.self), ptr)
            DASessionSetDispatchQueue(daSession, nil)
            Unmanaged<OpticalDriveMonitor>.fromOpaque(ptr).release()
            self.contextPointer = nil
        } else {
            DASessionSetDispatchQueue(daSession, nil)
        }
        self.session = nil
    }

    /// Safely unmounts and ejects the optical disc with the given BSD name (e.g. `disk4`).
    public func eject(bsdName: String) async throws {
        guard let daSession = session ?? DASessionCreate(kCFAllocatorDefault) else {
            throw NSError(domain: "OpticalDriveMonitor", code: -1, userInfo: [NSLocalizedDescriptionKey: "DiskArbitration unavailable"])
        }
        guard let disk = DADiskCreateFromBSDName(kCFAllocatorDefault, daSession, bsdName) else {
            throw NSError(domain: "OpticalDriveMonitor", code: -2, userInfo: [NSLocalizedDescriptionKey: "Unable to resolve optical drive \(bsdName)"])
        }

        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            let box = EjectContinuationBox(continuation: continuation)
            let ptr = Unmanaged.passRetained(box).toOpaque()
            DADiskEject(disk, DADiskEjectOptions(kDADiskEjectOptionDefault), opticalDiskEjectCallback, ptr)
        }
    }

    /// Classifies a mounted directory or disc root into `.uhdBluRay`, `.bluRay`, `.dvdVideo`, or `.dataDisc`.
    public nonisolated static func classifyMedia(at rootURL: URL) -> MediaType {
        let fm = FileManager.default
        let bdmvURL = rootURL.appendingPathComponent("BDMV", isDirectory: true)
        let videoTSURL = rootURL.appendingPathComponent("VIDEO_TS", isDirectory: true)

        if fm.fileExists(atPath: bdmvURL.path) {
            let aacs2URL = rootURL.appendingPathComponent("AACS2", isDirectory: true)
            if fm.fileExists(atPath: aacs2URL.path) {
                return .uhdBluRay
            }
            // UHD Blu-ray index.bdmv begins with ASCII signature "INDX0300".
            let indexURL = bdmvURL.appendingPathComponent("index.bdmv")
            if let handle = try? FileHandle(forReadingFrom: indexURL),
               let header = try? handle.read(upToCount: 8) {
                try? handle.close()
                if let magic = String(data: header, encoding: .ascii), magic.hasPrefix("INDX0300") {
                    return .uhdBluRay
                }
            }
            return .bluRay
        }

        if fm.fileExists(atPath: videoTSURL.path) {
            return .dvdVideo
        }

        if let contents = try? fm.contentsOfDirectory(atPath: rootURL.path), contents.isEmpty {
            return .blankDisc
        }
        return .dataDisc
    }

    /// Returns true if a DiskArbitration media kind represents an optical disc/drive (BD, DVD, CD).
    public nonisolated static func isOpticalMediaKind(_ mediaKind: String?) -> Bool {
        guard let kind = mediaKind else { return false }
        let opticalMarkers = [
            "IOBDMedia",
            "IODVDMedia",
            "IOCDMedia",
            "IOBDBlockStorageDevice",
            "IODVDBlockStorageDevice",
            "IOCDBlockStorageDevice"
        ]
        return opticalMarkers.contains { kind.localizedCaseInsensitiveContains($0) }
    }

    fileprivate func handleDiskEvent(bsdName: String, description: [String: Any], isRemoval: Bool) {
        if isRemoval {
            drivesByBSD.removeValue(forKey: bsdName)
            publishSortedDrives()
            return
        }

        let mediaKind = description[kDADiskDescriptionMediaKindKey as String] as? String
        let model = (description[kDADiskDescriptionDeviceModelKey as String] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let vendor = (description[kDADiskDescriptionDeviceVendorKey as String] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let revision = (description[kDADiskDescriptionDeviceRevisionKey as String] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let proto = description[kDADiskDescriptionDeviceProtocolKey as String] as? String
        let mountURL = description[kDADiskDescriptionVolumePathKey as String] as? URL
        let volumeName = description[kDADiskDescriptionVolumeNameKey as String] as? String
        let isEjectable = (description[kDADiskDescriptionMediaEjectableKey as String] as? Bool) ?? true

        // Strictly ignore virtual disk images (e.g. temporary UDF staging images).
        if DriveSessionCoordinator.isVirtualDiskImage(
            ioRegistryClass: mediaKind,
            deviceModel: model,
            protocolName: proto
        ) {
            return
        }

        // Accept if DiskArbitration reports optical media OR a mounted volume containing BDMV/VIDEO_TS.
        let opticalByKind = Self.isOpticalMediaKind(mediaKind)
        var detectedMediaType: MediaType = .unknown
        if let mountURL {
            detectedMediaType = Self.classifyMedia(at: mountURL)
        } else if opticalByKind {
            detectedMediaType = .blankDisc
        }

        let isOpticalVolume = detectedMediaType == .uhdBluRay || detectedMediaType == .bluRay || detectedMediaType == .dvdVideo
        guard opticalByKind || isOpticalVolume else {
            return
        }

        let drive = OpticalDrive(
            id: bsdName,
            bsdName: bsdName,
            vendor: vendor,
            model: model,
            firmwareRevision: revision,
            mountPath: mountURL?.path,
            volumeName: volumeName,
            mediaType: detectedMediaType,
            isEjectable: isEjectable
        )
        drivesByBSD[bsdName] = drive
        publishSortedDrives()
    }

    private func publishSortedDrives() {
        drives = drivesByBSD.values.sorted { lhs, rhs in
            if (lhs.mountPath != nil) != (rhs.mountPath != nil) {
                return lhs.mountPath != nil
            }
            return lhs.bsdName < rhs.bsdName
        }
    }
}

private final class EjectContinuationBox {
    let continuation: CheckedContinuation<Void, Error>
    init(continuation: CheckedContinuation<Void, Error>) {
        self.continuation = continuation
    }
}

private func opticalDiskAppearedCallback(_ disk: DADisk, _ context: UnsafeMutableRawPointer?) {
    dispatchOpticalDiskEvent(disk: disk, context: context, isRemoval: false)
}

private func opticalDiskDisappearedCallback(_ disk: DADisk, _ context: UnsafeMutableRawPointer?) {
    dispatchOpticalDiskEvent(disk: disk, context: context, isRemoval: true)
}

private func opticalDiskChangedCallback(_ disk: DADisk, _ keys: CFArray, _ context: UnsafeMutableRawPointer?) {
    dispatchOpticalDiskEvent(disk: disk, context: context, isRemoval: false)
}

private func dispatchOpticalDiskEvent(disk: DADisk, context: UnsafeMutableRawPointer?, isRemoval: Bool) {
    guard let context else { return }
    guard let rawBSD = DADiskGetBSDName(disk) else { return }
    let bsdName = String(cString: rawBSD)
    let rawDescription = (DADiskCopyDescription(disk) as? [String: Any]) ?? [:]
    let monitor = Unmanaged<OpticalDriveMonitor>.fromOpaque(context).takeUnretainedValue()

    // Extract Sendable primitives before hopping to MainActor.
    let mediaKind = rawDescription[kDADiskDescriptionMediaKindKey as String] as? String
    let model = rawDescription[kDADiskDescriptionDeviceModelKey as String] as? String
    let vendor = rawDescription[kDADiskDescriptionDeviceVendorKey as String] as? String
    let revision = rawDescription[kDADiskDescriptionDeviceRevisionKey as String] as? String
    let proto = rawDescription[kDADiskDescriptionDeviceProtocolKey as String] as? String
    let mountURL = rawDescription[kDADiskDescriptionVolumePathKey as String] as? URL
    let volumeName = rawDescription[kDADiskDescriptionVolumeNameKey as String] as? String
    let isEjectable = rawDescription[kDADiskDescriptionMediaEjectableKey as String] as? Bool

    Task { @MainActor in
        var safeDict: [String: Any] = [:]
        if let mediaKind { safeDict[kDADiskDescriptionMediaKindKey as String] = mediaKind }
        if let model { safeDict[kDADiskDescriptionDeviceModelKey as String] = model }
        if let vendor { safeDict[kDADiskDescriptionDeviceVendorKey as String] = vendor }
        if let revision { safeDict[kDADiskDescriptionDeviceRevisionKey as String] = revision }
        if let proto { safeDict[kDADiskDescriptionDeviceProtocolKey as String] = proto }
        if let mountURL { safeDict[kDADiskDescriptionVolumePathKey as String] = mountURL }
        if let volumeName { safeDict[kDADiskDescriptionVolumeNameKey as String] = volumeName }
        if let isEjectable { safeDict[kDADiskDescriptionMediaEjectableKey as String] = isEjectable }
        monitor.handleDiskEvent(bsdName: bsdName, description: safeDict, isRemoval: isRemoval)
    }
}

private func opticalDiskEjectCallback(_ disk: DADisk, _ dissenter: DADissenter?, _ context: UnsafeMutableRawPointer?) {
    guard let context else { return }
    let box = Unmanaged<EjectContinuationBox>.fromOpaque(context).takeRetainedValue()
    if let dissenter {
        let status = DADissenterGetStatus(dissenter)
        let reason = (DADissenterGetStatusString(dissenter) as String?) ?? "Eject blocked (status \(status))"
        box.continuation.resume(throwing: NSError(domain: "OpticalDriveMonitor", code: Int(status), userInfo: [NSLocalizedDescriptionKey: reason]))
    } else {
        box.continuation.resume(returning: ())
    }
}
