import Combine
import DiskArbitration
import Foundation

/// Parsed, Sendable optical disk notification extracted off the main thread on `daQueue`.
public struct OpticalDiskEventPayload: Sendable, Equatable {
    public let bsdName: String
    public let isRemoval: Bool
    public let mediaKind: String?
    public let vendor: String
    public let model: String
    public let firmwareRevision: String?
    public let protocolName: String?
    public let mountPath: String?
    public let volumeName: String?
    public let isEjectable: Bool
    public let preclassifiedMediaType: MediaType

    public init(
        bsdName: String,
        isRemoval: Bool,
        mediaKind: String? = nil,
        vendor: String = "",
        model: String = "",
        firmwareRevision: String? = nil,
        protocolName: String? = nil,
        mountPath: String? = nil,
        volumeName: String? = nil,
        isEjectable: Bool = true,
        preclassifiedMediaType: MediaType = .unknown
    ) {
        self.bsdName = bsdName
        self.isRemoval = isRemoval
        self.mediaKind = mediaKind
        self.vendor = vendor
        self.model = model
        self.firmwareRevision = firmwareRevision
        self.protocolName = protocolName
        self.mountPath = mountPath
        self.volumeName = volumeName
        self.isEjectable = isEjectable
        self.preclassifiedMediaType = preclassifiedMediaType
    }
}

/// Monitors physical USB/internal optical drives and mounted Blu-ray/DVD discs via macOS
/// `DiskArbitration`, filtering out virtual disk images (`IOHDIXHDDrive`), classifying optical
/// volumes off `@MainActor`, and deduplicating whole-disk (`disk4`) + partition (`disk4s1`) nodes.
@MainActor
public final class OpticalDriveMonitor: ObservableObject {
    @Published public private(set) var drives: [OpticalDrive] = []
    @Published public private(set) var lastError: String?

    private nonisolated(unsafe) var session: DASession?
    private nonisolated let daQueue = DispatchQueue(label: "com.elvinyao.mac-bluray-player.diskarbitration")
    private nonisolated(unsafe) var boxPointer: UnsafeMutableRawPointer?
    private var drivesByWholeDisk: [String: OpticalDrive] = [:]

    public init() {}

    deinit {
        if let daSession = session {
            DASessionSetDispatchQueue(daSession, nil)
            session = nil
        }
        if let ptr = boxPointer {
            let box = Unmanaged<OpticalMonitorBox>.fromOpaque(ptr).takeRetainedValue()
            box.invalidate()
            boxPointer = nil
            daQueue.async { withExtendedLifetime(box) {} }
        }
    }

    /// Starts observing optical drives and mounted optical volumes.
    public func start() {
        guard session == nil else { return }
        guard let daSession = DASessionCreate(kCFAllocatorDefault) else {
            lastError = "Failed to initialize macOS DiskArbitration session."
            return
        }

        let box = OpticalMonitorBox(monitor: self)
        let ptr = Unmanaged.passRetained(box).toOpaque()
        self.boxPointer = ptr
        self.session = daSession

        DARegisterDiskAppearedCallback(daSession, nil, opticalDiskAppearedCallback, ptr)
        DARegisterDiskDisappearedCallback(daSession, nil, opticalDiskDisappearedCallback, ptr)
        DARegisterDiskDescriptionChangedCallback(daSession, nil, nil, opticalDiskChangedCallback, ptr)
        DASessionSetDispatchQueue(daSession, daQueue)
    }

    /// Stops DiskArbitration monitoring and releases the callback box without retain cycles.
    public func stop() {
        guard let daSession = session else { return }
        if let ptr = boxPointer {
            DAUnregisterCallback(daSession, unsafeBitCast(opticalDiskAppearedCallback as DADiskAppearedCallback, to: UnsafeMutableRawPointer.self), ptr)
            DAUnregisterCallback(daSession, unsafeBitCast(opticalDiskDisappearedCallback as DADiskDisappearedCallback, to: UnsafeMutableRawPointer.self), ptr)
            DAUnregisterCallback(daSession, unsafeBitCast(opticalDiskChangedCallback as DADiskDescriptionChangedCallback, to: UnsafeMutableRawPointer.self), ptr)
            DASessionSetDispatchQueue(daSession, nil)
            let box = Unmanaged<OpticalMonitorBox>.fromOpaque(ptr).takeRetainedValue()
            box.invalidate()
            self.boxPointer = nil
            daQueue.async { withExtendedLifetime(box) {} }
        } else {
            DASessionSetDispatchQueue(daSession, nil)
        }
        self.session = nil
    }

    /// Unmounts all volumes on the given optical disc (`disk4` or `disk4s1`).
    public func unmount(bsdName: String) async throws {
        let wholeBSD = Self.wholeDiskBSDName(from: bsdName)
        let (daSession, isTemporary) = try activeOrTemporarySession()
        defer {
            if isTemporary {
                DASessionSetDispatchQueue(daSession, nil)
            }
        }
        guard let disk = DADiskCreateFromBSDName(kCFAllocatorDefault, daSession, wholeBSD) else {
            throw NSError(domain: "OpticalDriveMonitor", code: -2, userInfo: [NSLocalizedDescriptionKey: "Unable to resolve optical drive \(wholeBSD)"])
        }

        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            let box = DADissenterContinuationBox(continuation: continuation)
            let ptr = Unmanaged.passRetained(box).toOpaque()
            DADiskUnmount(disk, DADiskUnmountOptions(kDADiskUnmountOptionWhole), opticalDiskUnmountCallback, ptr)
        }
    }

    /// Safely unmounts and ejects the optical disc with the given BSD name (e.g. `disk4` or `disk4s1`).
    public func eject(bsdName: String) async throws {
        let wholeBSD = Self.wholeDiskBSDName(from: bsdName)
        // Best-effort unmount first so Finder/Spotlight release handles before ejecting.
        try? await unmount(bsdName: wholeBSD)

        let (daSession, isTemporary) = try activeOrTemporarySession()
        defer {
            if isTemporary {
                DASessionSetDispatchQueue(daSession, nil)
            }
        }
        guard let disk = DADiskCreateFromBSDName(kCFAllocatorDefault, daSession, wholeBSD) else {
            throw NSError(domain: "OpticalDriveMonitor", code: -2, userInfo: [NSLocalizedDescriptionKey: "Unable to resolve optical drive \(wholeBSD)"])
        }

        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            let box = DADissenterContinuationBox(continuation: continuation)
            let ptr = Unmanaged.passRetained(box).toOpaque()
            DADiskEject(disk, DADiskEjectOptions(kDADiskEjectOptionDefault), opticalDiskEjectCallback, ptr)
        }
    }

    private func activeOrTemporarySession() throws -> (session: DASession, isTemporary: Bool) {
        if let existing = session {
            return (existing, false)
        }
        guard let temp = DASessionCreate(kCFAllocatorDefault) else {
            throw NSError(domain: "OpticalDriveMonitor", code: -1, userInfo: [NSLocalizedDescriptionKey: "DiskArbitration unavailable"])
        }
        // Critical: attach temporary session to daQueue so callbacks actually fire.
        DASessionSetDispatchQueue(temp, daQueue)
        return (temp, true)
    }

    /// Normalizes a BSD partition slice (e.g. `disk4s1`, `/dev/disk4s2`) to its whole-disk BSD name (`disk4`).
    public nonisolated static func wholeDiskBSDName(from bsdName: String) -> String {
        var name = bsdName
        if name.hasPrefix("/dev/r") {
            name = String(name.dropFirst("/dev/r".count))
        } else if name.hasPrefix("/dev/") {
            name = String(name.dropFirst("/dev/".count))
        }
        guard name.hasPrefix("disk") else { return name }
        let suffix = name.dropFirst(4)
        if let sliceIdx = suffix.firstIndex(of: "s") {
            let diskDigits = suffix[..<sliceIdx]
            if !diskDigits.isEmpty && diskDigits.allSatisfy(\.isNumber) {
                return "disk\(diskDigits)"
            }
        }
        return name
    }

    /// Pure state reducer deduplicating whole-disk (`disk4`) and slice (`disk4s1`) DiskArbitration events.
    public nonisolated static func applyEvent(
        _ payload: OpticalDiskEventPayload,
        to drivesByWholeDisk: inout [String: OpticalDrive]
    ) {
        let wholeKey = wholeDiskBSDName(from: payload.bsdName)
        let isSlice = (payload.bsdName != wholeKey)

        if payload.isRemoval {
            if isSlice, let existing = drivesByWholeDisk[wholeKey] {
                // Partition unmounted while physical drive remains: clear mount metadata instead of duplicating.
                if existing.mountPath != nil {
                    drivesByWholeDisk[wholeKey] = OpticalDrive(
                        id: wholeKey,
                        bsdName: wholeKey,
                        vendor: existing.vendor,
                        model: existing.model,
                        firmwareRevision: existing.firmwareRevision,
                        mountPath: nil,
                        volumeName: nil,
                        mediaType: .blankDisc,
                        isEjectable: existing.isEjectable
                    )
                }
            } else {
                drivesByWholeDisk.removeValue(forKey: wholeKey)
            }
            return
        }

        // Strictly ignore virtual disk images (e.g. temporary UDF staging images).
        if DriveSessionCoordinator.isVirtualDiskImage(
            ioRegistryClass: payload.mediaKind,
            deviceModel: payload.model,
            protocolName: payload.protocolName
        ) {
            return
        }

        let opticalByKind = isOpticalMediaKind(payload.mediaKind)
        let detectedMediaType = payload.preclassifiedMediaType
        let isOpticalVolume = detectedMediaType == .uhdBluRay || detectedMediaType == .bluRay || detectedMediaType == .dvdVideo
        guard opticalByKind || isOpticalVolume else {
            return
        }

        let existing = drivesByWholeDisk[wholeKey]
        let mergedVendor = payload.vendor.isEmpty ? (existing?.vendor ?? "") : payload.vendor
        let mergedModel = payload.model.isEmpty ? (existing?.model ?? "") : payload.model
        let mergedRevision = payload.firmwareRevision ?? existing?.firmwareRevision

        // Never let an unmounted whole-disk notification clobber an already-mounted slice's volume metadata.
        let mergedMountPath = payload.mountPath ?? (isSlice ? nil : existing?.mountPath)
        let mergedVolumeName = payload.volumeName ?? (isSlice ? nil : existing?.volumeName)
        let mergedMediaType: MediaType
        if payload.mountPath != nil {
            mergedMediaType = detectedMediaType
        } else if let existing, existing.mountPath != nil, !isSlice {
            mergedMediaType = existing.mediaType
        } else {
            mergedMediaType = detectedMediaType == .unknown ? .blankDisc : detectedMediaType
        }

        drivesByWholeDisk[wholeKey] = OpticalDrive(
            id: wholeKey,
            bsdName: wholeKey,
            vendor: mergedVendor,
            model: mergedModel,
            firmwareRevision: mergedRevision,
            mountPath: mergedMountPath,
            volumeName: mergedVolumeName,
            mediaType: mergedMediaType,
            isEjectable: payload.isEjectable
        )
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

    fileprivate func handleDiskEvent(_ payload: OpticalDiskEventPayload) {
        Self.applyEvent(payload, to: &drivesByWholeDisk)
        publishSortedDrives()
    }

    private func publishSortedDrives() {
        drives = drivesByWholeDisk.values.sorted { lhs, rhs in
            if (lhs.mountPath != nil) != (rhs.mountPath != nil) {
                return lhs.mountPath != nil
            }
            return lhs.bsdName < rhs.bsdName
        }
    }
}

private final class OpticalMonitorBox: @unchecked Sendable {
    private let lock = NSLock()
    private weak var monitor: OpticalDriveMonitor?

    init(monitor: OpticalDriveMonitor) {
        self.monitor = monitor
    }

    func invalidate() {
        lock.lock()
        monitor = nil
        lock.unlock()
    }

    func deliver(_ payload: OpticalDiskEventPayload) {
        lock.lock()
        let target = monitor
        lock.unlock()
        guard let target else { return }
        Task { @MainActor in
            target.handleDiskEvent(payload)
        }
    }
}

private final class DADissenterContinuationBox {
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
    let box = Unmanaged<OpticalMonitorBox>.fromOpaque(context).takeUnretainedValue()

    let mediaKind = rawDescription[kDADiskDescriptionMediaKindKey as String] as? String
    let model = (rawDescription[kDADiskDescriptionDeviceModelKey as String] as? String)?
        .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    let vendor = (rawDescription[kDADiskDescriptionDeviceVendorKey as String] as? String)?
        .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    let revision = (rawDescription[kDADiskDescriptionDeviceRevisionKey as String] as? String)?
        .trimmingCharacters(in: .whitespacesAndNewlines)
    let proto = rawDescription[kDADiskDescriptionDeviceProtocolKey as String] as? String
    let mountURL = rawDescription[kDADiskDescriptionVolumePathKey as String] as? URL
    let volumeName = rawDescription[kDADiskDescriptionVolumeNameKey as String] as? String
    let isEjectable = (rawDescription[kDADiskDescriptionMediaEjectableKey as String] as? Bool) ?? true

    // Perform synchronous optical disc filesystem classification OFF @MainActor (on daQueue).
    var preclassified: MediaType = .unknown
    if !isRemoval {
        if let mountURL {
            preclassified = OpticalDriveMonitor.classifyMedia(at: mountURL)
        } else if OpticalDriveMonitor.isOpticalMediaKind(mediaKind) {
            preclassified = .blankDisc
        }
    }

    let payload = OpticalDiskEventPayload(
        bsdName: bsdName,
        isRemoval: isRemoval,
        mediaKind: mediaKind,
        vendor: vendor,
        model: model,
        firmwareRevision: revision,
        protocolName: proto,
        mountPath: mountURL?.path,
        volumeName: volumeName,
        isEjectable: isEjectable,
        preclassifiedMediaType: preclassified
    )
    box.deliver(payload)
}

private func opticalDiskUnmountCallback(_ disk: DADisk, _ dissenter: DADissenter?, _ context: UnsafeMutableRawPointer?) {
    resolveDissenterCallback(dissenter: dissenter, context: context, verb: "Unmount")
}

private func opticalDiskEjectCallback(_ disk: DADisk, _ dissenter: DADissenter?, _ context: UnsafeMutableRawPointer?) {
    resolveDissenterCallback(dissenter: dissenter, context: context, verb: "Eject")
}

private func resolveDissenterCallback(dissenter: DADissenter?, context: UnsafeMutableRawPointer?, verb: String) {
    guard let context else { return }
    let box = Unmanaged<DADissenterContinuationBox>.fromOpaque(context).takeRetainedValue()
    if let dissenter {
        let status = DADissenterGetStatus(dissenter)
        let reason = (DADissenterGetStatusString(dissenter) as String?) ?? "\(verb) blocked (status \(status))"
        box.continuation.resume(throwing: NSError(domain: "OpticalDriveMonitor", code: Int(status), userInfo: [NSLocalizedDescriptionKey: reason]))
    } else {
        box.continuation.resume(returning: ())
    }
}
