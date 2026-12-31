import AgentDeckDomain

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
                record.hardwareConflict = record.hardwareConflict || device.hardwareConflict ||
                    identities.values.contains { $0.hardwareID == hardware && $0.hardwareConflict }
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

    func switching(to mode: Mode, displays: [ConnectedDisplayInfo]) -> Self? {
        if mode == .specific && displayIDs.isEmpty {
            guard let primary = displays.first(where: { $0.isPrimary && $0.canSelect }) else { return nil }
            return only(primary)
        }
        var next = self
        next.mode = mode
        return next
    }

    func only(_ display: ConnectedDisplayInfo) -> Self? {
        // Resolve the choice before dropping offline records. A reused serial must
        // keep its conflict flag and use the chosen display's own UUID as its key.
        guard let id = displayIDs.first(where: { matches($0, display: display) }) ?? availableID(for: display)
        else { return nil }
        var next = self
        next.mode = .specific
        next.displayIDs = [id]
        next.displayNames = [id: display.displayLabel]
        return next.observing([display]).normalized()
    }

    func availableID(for display: ConnectedDisplayInfo) -> String? {
        guard display.canSelect else { return nil }
        if let hardware = display.hardwareID,
           identities.values.contains(where: { $0.hardwareID == hardware && $0.hardwareConflict }) {
            guard let uuid = display.uuid, !display.uuidConflict, !displayIDs.contains(uuid),
                  !identities.values.contains(where: { $0.uuid == uuid && $0.uuidConflict }) else { return nil }
            return uuid
        }
        return displayIDs.contains(display.id) ? nil : display.id
    }

    func setting(_ display: ConnectedDisplayInfo, selected: Bool) -> Self {
        var next = self
        next.mode = .specific
        if selected {
            if !isChecked(display), let id = availableID(for: display) {
                next.displayIDs.append(id)
                next.displayNames[id] = display.displayLabel
            }
        } else {
            next.displayIDs.removeAll { matches($0, display: display) }
        }
        return next.normalized()
    }

    func removing(_ savedID: String) -> Self {
        var next = self
        next.displayIDs.removeAll { $0 == savedID }
        return next.normalized()
    }
}
