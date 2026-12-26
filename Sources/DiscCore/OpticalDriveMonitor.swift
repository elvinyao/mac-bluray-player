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
    public let devicePath: String?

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
        preclassifiedMediaType: MediaType = .unknown,
        devicePath: String? = nil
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
        self.devicePath = devicePath
    }
}

/// Monitors physical USB/internal optical drives and mounted Blu-ray/DVD discs via macOS
/// `DiskArbitration`, filtering out virtual disk images (`IOHDIXHDDrive` / `AppleDiskImage` /
/// `Virtual Interface`), classifying optical volumes off `@MainActor`, and deduplicating
/// whole-disk (`disk4`) + partition (`disk4s1`) nodes.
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

    /// Unmounts all volumes on the given optical disc (`disk4` or `disk4s1`) using an isolated
    /// short-lived `DASession` with a bounded timeout so `stop()` or hung callbacks never deadlock.
    public func unmount(bsdName: String, timeoutSeconds: TimeInterval = 10.0) async throws {
        let wholeBSD = Self.wholeDiskBSDName(from: bsdName)
        try await runDiskArbitrationOperation(.unmount, wholeBSD: wholeBSD, timeoutSeconds: timeoutSeconds)
    }

    /// Safely unmounts and ejects the optical disc with the given BSD name (e.g. `disk4` or `disk4s1`)
    /// using isolated short-lived `DASession`s with bounded timeouts.
    public func eject(bsdName: String, timeoutSeconds: TimeInterval = 10.0) async throws {
        let wholeBSD = Self.wholeDiskBSDName(from: bsdName)
        // Best-effort unmount first so Finder/Spotlight release handles before ejecting.
        try? await unmount(bsdName: wholeBSD, timeoutSeconds: timeoutSeconds)
        try await runDiskArbitrationOperation(.eject, wholeBSD: wholeBSD, timeoutSeconds: timeoutSeconds)
    }

    private enum DAOperation: Sendable {
        case unmount
        case eject

        var verb: String {
            switch self {
            case .unmount: return "Unmount"
            case .eject: return "Eject"
            }
        }
    }

    private func runDiskArbitrationOperation(
        _ operation: DAOperation,
        wholeBSD: String,
        timeoutSeconds: TimeInterval
    ) async throws {
        let queue = self.daQueue
        let box = DADissenterContinuationBox()

        do {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                box.install(continuation: continuation)
                queue.async { [box] in
                    guard let tempSession = DASessionCreate(kCFAllocatorDefault) else {
                        box.complete(
                            .failure(
                                NSError(
                                    domain: "OpticalDriveMonitor",
                                    code: -1,
                                    userInfo: [NSLocalizedDescriptionKey: "DiskArbitration unavailable"]
                                )
                            )
                        )
                        return
                    }
                    guard let disk = DADiskCreateFromBSDName(kCFAllocatorDefault, tempSession, wholeBSD) else {
                        box.complete(
                            .failure(
                                NSError(
                                    domain: "OpticalDriveMonitor",
                                    code: -2,
                                    userInfo: [NSLocalizedDescriptionKey: "Unable to resolve optical drive \(wholeBSD)"]
                                )
                            )
                        )
                        return
                    }

                    let timeoutItem = DispatchWorkItem { [weak box = box] in
                        box?.complete(
                            .failure(
                                NSError(
                                    domain: "OpticalDriveMonitor",
                                    code: -3,
                                    userInfo: [
                                        NSLocalizedDescriptionKey: "\(operation.verb) timed out after \(Int(timeoutSeconds))s for \(wholeBSD)"
                                    ]
                                )
                            )
                        )
                    }

                    box.attach(session: tempSession, timeoutItem: timeoutItem)
                    DASessionSetDispatchQueue(tempSession, queue)
                    queue.asyncAfter(deadline: .now() + timeoutSeconds, execute: timeoutItem)

                    let ptr = Unmanaged.passUnretained(box).toOpaque()
                    switch operation {
                    case .unmount:
                        DADiskUnmount(disk, DADiskUnmountOptions(kDADiskUnmountOptionWhole), opticalDiskUnmountCallback, ptr)
                    case .eject:
                        DADiskEject(disk, DADiskEjectOptions(kDADiskEjectOptionDefault), opticalDiskEjectCallback, ptr)
                    }
                }
            }
            // Drain any already-enqueued DiskArbitration callback on `daQueue` before releasing `box`.
            queue.async { withExtendedLifetime(box) {} }
        } catch {
            queue.async { withExtendedLifetime(box) {} }
            throw error
        }
    }

    /// Strips `/dev/r` or `/dev/` prefixes from a BSD device node (e.g., `/dev/disk4` -> `disk4`).
    public nonisolated static func normalizedBSDName(from bsdName: String) -> String {
        if bsdName.hasPrefix("/dev/r") {
            return String(bsdName.dropFirst("/dev/r".count))
        }
        if bsdName.hasPrefix("/dev/") {
            return String(bsdName.dropFirst("/dev/".count))
        }
        return bsdName
    }

    /// Normalizes a BSD partition slice (e.g. `disk4s1`, `/dev/disk4s2`) to its whole-disk BSD name (`disk4`).
    public nonisolated static func wholeDiskBSDName(from bsdName: String) -> String {
        let name = normalizedBSDName(from: bsdName)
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
        let normalizedBSD = normalizedBSDName(from: payload.bsdName)
        let wholeKey = wholeDiskBSDName(from: normalizedBSD)
        let isSlice = (normalizedBSD != wholeKey)

        if payload.isRemoval {
            if isSlice, let existing = drivesByWholeDisk[wholeKey] {
                // Partition unmounted while physical drive remains: clear mount metadata if this slice owned it.
                if existing.mountPath != nil && (existing.mountedBSDName == nil || existing.mountedBSDName == normalizedBSD) {
                    drivesByWholeDisk[wholeKey] = OpticalDrive(
                        id: wholeKey,
                        bsdName: wholeKey,
                        vendor: existing.vendor,
                        model: existing.model,
                        firmwareRevision: existing.firmwareRevision,
                        mountPath: nil,
                        volumeName: nil,
                        mediaType: .blankDisc,
                        isEjectable: existing.isEjectable,
                        mountedBSDName: nil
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
            protocolName: payload.protocolName,
            devicePath: payload.devicePath
        ) {
            return
        }

        // Only physical optical media kinds may register as optical drives.
        guard isOpticalMediaKind(payload.mediaKind) else {
            return
        }

        let existing = drivesByWholeDisk[wholeKey]
        let detectedMediaType = payload.preclassifiedMediaType
        let mergedVendor = payload.vendor.isEmpty ? (existing?.vendor ?? "") : payload.vendor
        let mergedModel = payload.model.isEmpty ? (existing?.model ?? "") : payload.model
        let mergedRevision = payload.firmwareRevision ?? existing?.firmwareRevision

        let mergedMountPath: String?
        let mergedVolumeName: String?
        let mergedMediaType: MediaType
        let mergedMountedBSD: String?

        if let newMountPath = payload.mountPath {
            mergedMountPath = newMountPath
            mergedVolumeName = payload.volumeName
            mergedMediaType = detectedMediaType
            mergedMountedBSD = normalizedBSD
        } else if !isSlice {
            // Whole-disk notification with `mountPath == nil`:
            // - Preserve metadata ONLY if a separate partition slice (e.g. `disk4s1`) currently owns the mount.
            // - Otherwise (whole-disk UDF unmounted via DADiskUnmount), clear mount metadata and reset to `.blankDisc`.
            let hasActiveSliceMount = (existing?.mountPath != nil)
                && (existing?.mountedBSDName != nil)
                && (existing?.mountedBSDName != wholeKey)
            if hasActiveSliceMount, let existing {
                mergedMountPath = existing.mountPath
                mergedVolumeName = existing.volumeName
                mergedMediaType = existing.mediaType
                mergedMountedBSD = existing.mountedBSDName
            } else {
                mergedMountPath = nil
                mergedVolumeName = nil
                mergedMediaType = detectedMediaType == .unknown ? .blankDisc : detectedMediaType
                mergedMountedBSD = nil
            }
        } else {
            // Slice notification with `mountPath == nil`: clear mount only if this slice (or unknown owner) owned it.
            let ownedByOtherNode = (existing?.mountPath != nil)
                && (existing?.mountedBSDName != nil)
                && (existing?.mountedBSDName != normalizedBSD)
            if ownedByOtherNode, let existing {
                mergedMountPath = existing.mountPath
                mergedVolumeName = existing.volumeName
                mergedMediaType = existing.mediaType
                mergedMountedBSD = existing.mountedBSDName
            } else {
                mergedMountPath = nil
                mergedVolumeName = nil
                mergedMediaType = detectedMediaType == .unknown ? .blankDisc : detectedMediaType
                mergedMountedBSD = nil
            }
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
            isEjectable: payload.isEjectable,
            mountedBSDName: mergedMountedBSD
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

private final class DADissenterContinuationBox: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Void, Error>?
    private var session: DASession?
    private var timeoutItem: DispatchWorkItem?

    func install(continuation: CheckedContinuation<Void, Error>) {
        lock.lock()
        self.continuation = continuation
        lock.unlock()
    }

    func attach(session: DASession, timeoutItem: DispatchWorkItem) {
        lock.lock()
        self.session = session
        self.timeoutItem = timeoutItem
        lock.unlock()
    }

    func complete(_ result: Result<Void, Error>) {
        lock.lock()
        guard let cont = continuation else {
            lock.unlock()
            return
        }
        continuation = nil
        let item = timeoutItem
        timeoutItem = nil
        let sess = session
        session = nil
        lock.unlock()

        item?.cancel()
        if let sess {
            DASessionSetDispatchQueue(sess, nil)
        }
        cont.resume(with: result)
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
    let devicePath = rawDescription[kDADiskDescriptionDevicePathKey as String] as? String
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

    // Perform synchronous optical disc filesystem classification OFF @MainActor (on daQueue),
    // and ONLY after confirming this is a physical optical media kind (never touching APFS/USB/network volumes).
    var preclassified: MediaType = .unknown
    if !isRemoval {
        guard !DriveSessionCoordinator.isVirtualDiskImage(
            ioRegistryClass: mediaKind,
            deviceModel: model,
            protocolName: proto,
            devicePath: devicePath
        ) else {
            return
        }
        guard OpticalDriveMonitor.isOpticalMediaKind(mediaKind) else {
            return
        }
        if let mountURL {
            preclassified = OpticalDriveMonitor.classifyMedia(at: mountURL)
        } else {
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
        preclassifiedMediaType: preclassified,
        devicePath: devicePath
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
    let box = Unmanaged<DADissenterContinuationBox>.fromOpaque(context).takeUnretainedValue()
    if let dissenter {
        let status = DADissenterGetStatus(dissenter)
        let reason = (DADissenterGetStatusString(dissenter) as String?) ?? "\(verb) blocked (status \(status))"
        box.complete(.failure(NSError(domain: "OpticalDriveMonitor", code: Int(status), userInfo: [NSLocalizedDescriptionKey: reason])))
    } else {
        box.complete(.success(()))
    }
}
