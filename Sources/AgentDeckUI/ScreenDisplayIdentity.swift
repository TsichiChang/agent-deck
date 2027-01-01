import AgentDeckDomain
import AppKit
import ColorSync
import CoreGraphics
import IOKit.graphics

struct ConnectedDisplayInfo: Equatable, Sendable {
    var identity: ScreenLightDisplayTarget.DeviceIdentity
    let displayID: UInt32
    let name: String
    let frame: NSRect
    let isPrimary: Bool
    let isBuiltIn: Bool
    let positionLabel: String?
    var safeAreaTop: CGFloat = 0
    var canSelect: Bool { identity.selectionID != nil }
    var mirrorSource: CGDirectDisplayID?
    var desktopID: CGDirectDisplayID { mirrorSource ?? displayID }

    func matchesHardware(_ savedID: String) -> Bool {
        guard let hardwareID = identity.hardwareID else { return false }
        return ScreenLightDisplayTarget.matchesHardware(savedID, hardwareID: hardwareID)
    }

    var resolutionText: String {
        guard !frame.isEmpty else { return "暂时没有可用画面" }
        return "\(Int(frame.width.rounded())) × \(Int(frame.height.rounded()))"
    }

    var displayLabel: String {
        if let positionLabel {
            return "\(name)（\(positionLabel)）"
        }
        return name
    }
}

extension ScreenLightDisplayTarget.DeviceIdentity {
    var selectionID: String? {
        if !hardwareConflict, let hardwareID { return hardwareID }
        return uuidConflict ? nil : uuid
    }
}

/// A collision observed while following the primary or all screens still matters
/// when the user later chooses a device. Only selected identities go to disk.
struct ScreenIdentityConflicts {
    private var hardwareIDs = Set<String>()
    private var uuids = Set<String>()
    private var hardwareByUUID: [String: String] = [:]
    private var lastUUIDByHardware: [String: String] = [:]
    private var excludedHardwareByUUID: [String: String] = [:]

    mutating func remember(_ identity: ScreenLightDisplayTarget.DeviceIdentity) {
        if identity.hardwareConflict, let id = identity.hardwareID { hardwareIDs.insert(id) }
        if let previous = identity.previousUUIDConflicts { uuids.formUnion(previous) }
        guard let uuid = identity.uuid else { return }
        if identity.uuidConflict { uuids.insert(uuid) }
        if let excluded = identity.excludedHardwareID { excludedHardwareByUUID[uuid] = excluded }
        if let id = identity.hardwareID {
            if let prior = hardwareByUUID[uuid], prior != id { uuids.insert(uuid) }
            hardwareByUUID[uuid] = id
            if !identity.hardwareConflict { lastUUIDByHardware[id] = uuid }
        }
    }

    mutating func observe(_ displays: inout [ConnectedDisplayInfo]) {
        for display in displays { remember(display.identity) }
        for index in displays.indices {
            let identity = displays[index].identity
            if let id = identity.hardwareID, hardwareIDs.contains(id) {
                displays[index].identity.hardwareConflict = true
            }
            guard let uuid = identity.uuid else { continue }
            if uuids.contains(uuid) { displays[index].identity.uuidConflict = true }
            // The previous owner may already be offline when the user chooses
            // the new screen at this port. Do not let it inherit that serial.
            if identity.hardwareID == nil, let previous = hardwareByUUID[uuid],
               let last = lastUUIDByHardware[previous], last != uuid {
                excludedHardwareByUUID[uuid] = previous
            }
            displays[index].identity.excludedHardwareID = excludedHardwareByUUID[uuid]
        }
    }
}

enum ScreenDisplayIdentity {
    private static let nilUUID = UUID(uuidString: "00000000-0000-0000-0000-000000000000")

    struct OnlineDisplay {
        var displayID: CGDirectDisplayID
        var vendor: UInt32
        var model: UInt32
        var serial: UInt32
        var uuid: UUID?
        var isBuiltIn = false
        var name: String
        var frame: NSRect
        var safeAreaTop: CGFloat = 0
        var mirrorSource: CGDirectDisplayID?
        var desktopID: CGDirectDisplayID { mirrorSource ?? displayID }

        var hardwareID: String? {
            guard vendor != 0, vendor != .max, vendor != kDisplayVendorIDUnknown,
                  model != 0, model != .max, model != kDisplayProductIDGeneric,
                  serial != 0, serial != .max else { return nil }
            return "cg-\(vendor)-\(model)-\(serial)"
        }
    }

    @MainActor
    static func connectedDisplays() -> [ConnectedDisplayInfo] {
        // AppKit supplies drawable desktops. Core Graphics also enumerates hardware mirrors
        // and sleeping displays, both of which must participate in identity matching.
        var screens: [CGDirectDisplayID: NSScreen] = [:]
        for screen in NSScreen.screens {
            if let number = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber {
                screens[number.uint32Value] = screen
            }
        }
        let ids = onlineDisplayIDs() ?? Array(screens.keys)
        let online = ids.map { id in
            let screen = screens[id]
            let uuid = CGDisplayCreateUUIDFromDisplayID(id)?.takeRetainedValue()
            let source = CGDisplayMirrorsDisplay(id)
            return OnlineDisplay(
                displayID: id, vendor: CGDisplayVendorNumber(id), model: CGDisplayModelNumber(id),
                serial: CGDisplaySerialNumber(id),
                uuid: uuid.flatMap { UUID(uuidString: CFUUIDCreateString(nil, $0) as String) },
                isBuiltIn: CGDisplayIsBuiltin(id) != 0,
                name: screen?.localizedName.trimmingCharacters(in: .whitespacesAndNewlines) ?? "",
                frame: screen?.frame ?? .zero,
                safeAreaTop: screen?.safeAreaInsets.top ?? 0,
                mirrorSource: source == kCGNullDirectDisplay ? nil : source
            )
        }
        return connectedDisplays(online: online, primary: CGMainDisplayID())
    }

    private static func onlineDisplayIDs() -> [CGDirectDisplayID]? {
        var count: UInt32 = 0
        guard CGGetOnlineDisplayList(0, nil, &count) == .success else { return nil }
        guard count > 0 else { return [] }
        var ids = [CGDirectDisplayID](repeating: 0, count: Int(count))
        guard CGGetOnlineDisplayList(count, &ids, &count) == .success else { return nil }
        return Array(ids.prefix(Int(count)))
    }

    static func connectedDisplays(online: [OnlineDisplay], primary: CGDirectDisplayID) -> [ConnectedDisplayInfo] {
        let labels = positionLabels(for: online.map { ($0.name, $0.frame) })
        let byHardware = Dictionary(grouping: online, by: \.hardwareID)
        let byUUID = Dictionary(grouping: online, by: \.uuid)
        let groups = Dictionary(grouping: online, by: \.desktopID)
        let mirrors = groups.filter { $0.value.count > 1 }.keys.sorted()
        return online.enumerated().map { index, device in
            let name = device.isBuiltIn ? "内置显示器" : "显示器 \(index + 1)"
            let hardwareID = byHardware[device.hardwareID]?.count == 1 ? device.hardwareID : nil
            let uuid = device.uuid != nilUUID ? device.uuid?.uuidString : nil
            let uuidConflict = uuid != nil && byUUID[device.uuid]?.count != 1
            let members = groups[device.desktopID] ?? []
            let desktop = members.first { $0.displayID == device.desktopID && !$0.frame.isEmpty }
                ?? members.first { !$0.frame.isEmpty } ?? device
            var label = labels[index]
            if let group = mirrors.firstIndex(of: device.desktopID) {
                let copies = members.filter { $0.mirrorSource != nil }
                let number = copies.firstIndex { $0.displayID == device.displayID }
                let role = number.map { "副屏 \($0 + 1)" } ?? "源屏"
                label = "镜像组 \(group + 1)，\(role)"
            }
            return ConnectedDisplayInfo(
                identity: .init(hardwareID: device.hardwareID, uuid: uuid,
                                hardwareConflict: device.hardwareID != nil && hardwareID == nil,
                                uuidConflict: uuidConflict),
                displayID: device.displayID,
                name: device.name.isEmpty ? name : device.name,
                frame: desktop.frame,
                isPrimary: device.displayID == primary,
                isBuiltIn: device.isBuiltIn,
                positionLabel: label,
                safeAreaTop: desktop.safeAreaTop,
                mirrorSource: device.mirrorSource
            )
        }
    }

    /// Assigns concise spatial labels (e.g. "左侧" / "右侧" / "上方" / "下方") when multiple
    /// connected displays share the same localized name.
    static func positionLabels(for items: [(name: String, frame: NSRect)]) -> [String?] {
        var result = Array<String?>(repeating: nil, count: items.count)
        var groups: [String: [Int]] = [:]
        for (idx, item) in items.enumerated() {
            groups[item.name, default: []].append(idx)
        }
        for (_, indices) in groups where indices.count > 1 {
            let xs = indices.map { items[$0].frame.midX }
            let ys = indices.map { items[$0].frame.midY }
            let xSpread = (xs.max() ?? 0) - (xs.min() ?? 0)
            let ySpread = (ys.max() ?? 0) - (ys.min() ?? 0)
            if xSpread >= ySpread {
                let sorted = indices.sorted { items[$0].frame.midX < items[$1].frame.midX }
                for (pos, idx) in sorted.enumerated() {
                    if sorted.count == 2 {
                        result[idx] = pos == 0 ? "左侧" : "右侧"
                    } else if sorted.count == 3 {
                        result[idx] = pos == 0 ? "左侧" : (pos == 1 ? "中间" : "右侧")
                    } else {
                        result[idx] = "左 \(pos + 1)"
                    }
                }
            } else {
                // macOS global screen Y increases upward.
                let sorted = indices.sorted { items[$0].frame.midY > items[$1].frame.midY }
                for (pos, idx) in sorted.enumerated() {
                    if sorted.count == 2 {
                        result[idx] = pos == 0 ? "上方" : "下方"
                    } else if sorted.count == 3 {
                        result[idx] = pos == 0 ? "上方" : (pos == 1 ? "中间" : "下方")
                    } else {
                        result[idx] = "上 \(pos + 1)"
                    }
                }
            }
        }
        return result
    }
}
