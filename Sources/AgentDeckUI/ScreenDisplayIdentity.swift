import AgentDeckDomain
import AppKit
import ColorSync
import CoreGraphics
import IOKit.graphics

struct ConnectedDisplayInfo: Equatable, Sendable {
    let id: String
    let displayID: UInt32
    let name: String
    let frame: NSRect
    let visibleFrame: NSRect
    let isPrimary: Bool
    let isBuiltIn: Bool
    let positionLabel: String?
    var safeAreaTop: CGFloat = 0
    var canSelect = true
    var hardwareID: String?
    var uuid: String?
    var hardwareConflict = false
    var uuidConflict = false
    var mirrorSource: CGDirectDisplayID?
    var desktopID: CGDirectDisplayID { mirrorSource ?? displayID }

    func matchesHardware(_ savedID: String) -> Bool {
        guard let hardwareID else { return false }
        if savedID == hardwareID { return true }
        // Old cg-vendor-model-serial-displayID records contain a temporary last component.
        guard savedID.hasPrefix(hardwareID + "-") else { return false }
        return UInt32(savedID.dropFirst(hardwareID.count + 1)) != nil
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

extension ScreenLightDisplayTarget {
    /// Remember a collision even if only one participant remains after a disconnect or restart.
    func observing(_ displays: [ConnectedDisplayInfo]) -> Self {
        var next = self
        for id in displayIDs {
            var record = identities[id] ?? DeviceIdentity()
            if record.hardwareID == nil {
                if let hardware = displays.first(where: { $0.matchesHardware(id) }) {
                    record.hardwareID = hardware.hardwareID
                } else if let byUUID = displays.first(where: { $0.uuid == id }) {
                    record.uuid = id
                    record.uuidConflict = record.uuidConflict || byUUID.uuidConflict
                    // A duplicate UUID is never evidence for learning a serial, even
                    // once one of the two devices disappears.
                    if !record.uuidConflict { record.hardwareID = byUUID.hardwareID }
                }
            }
            if let hardware = record.hardwareID,
               let device = displays.first(where: { $0.hardwareID == hardware }) {
                record.hardwareConflict = record.hardwareConflict || device.hardwareConflict
                // A trustworthy serial follows port changes. Once that serial has
                // collided we can only use a UUID confirmed *before* the conflict.
                if !record.hardwareConflict, !device.uuidConflict, let uuid = device.uuid, record.uuid != uuid {
                    record.uuid = uuid
                    record.uuidConflict = false
                }
            }
            if let uuid = record.uuid, displays.contains(where: { $0.uuid == uuid && $0.uuidConflict }) {
                record.uuidConflict = true
            }
            if record != DeviceIdentity() { next.identities[id] = record }
        }
        return next
    }

    func matches(_ id: String, display: ConnectedDisplayInfo) -> Bool {
        guard display.canSelect else { return false }
        let record = identities[id]
        if record?.hardwareConflict == true {
            guard let uuid = record?.uuid, record?.uuidConflict == false, !display.uuidConflict else { return false }
            return display.uuid == uuid && display.hardwareID == record?.hardwareID
        }
        if let hardwareID = record?.hardwareID {
            return !display.hardwareConflict && display.hardwareID == hardwareID
        }
        if record?.uuidConflict == true { return false }
        return display.id == id || (!display.uuidConflict && display.uuid == id)
            || (!display.hardwareConflict && display.matchesHardware(id))
    }

    func isChecked(_ display: ConnectedDisplayInfo) -> Bool {
        displayIDs.contains { matches($0, display: display) }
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
        var visibleFrame: NSRect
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
                frame: screen?.frame ?? .zero, visibleFrame: screen?.visibleFrame ?? .zero,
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
            let selectionID = hardwareID ?? (uuidConflict ? nil : uuid)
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
                id: selectionID ?? "online-\(device.displayID)",
                displayID: device.displayID,
                name: device.name.isEmpty ? name : device.name,
                frame: desktop.frame,
                visibleFrame: desktop.visibleFrame,
                isPrimary: device.displayID == primary,
                isBuiltIn: device.isBuiltIn,
                positionLabel: label,
                safeAreaTop: desktop.safeAreaTop,
                canSelect: selectionID != nil,
                hardwareID: device.hardwareID, uuid: uuid,
                hardwareConflict: device.hardwareID != nil && hardwareID == nil, uuidConflict: uuidConflict,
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
