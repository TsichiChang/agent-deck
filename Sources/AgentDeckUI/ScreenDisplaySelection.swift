import AgentDeckDomain

private extension ScreenLightDisplayTarget.DeviceIdentity {
    /// Old preferences used the UUID or serial as the dictionary key. Once a
    /// record has its own identity, the key is only a storage location.
    mutating func observe(key: String, displays: [ConnectedDisplayInfo], claimedHardware: Set<String>) {
        if hardwareID == nil, uuid == nil {
            if let hardware = displays.first(where: { $0.matchesHardware(key) }) {
                hardwareID = hardware.identity.hardwareID
            } else if displays.contains(where: { $0.identity.uuid == key }) {
                uuid = key
            }
        }
        if let uuid, let device = displays.first(where: { $0.identity.uuid == uuid })?.identity {
            uuidConflict = uuidConflict || device.uuidConflict
            if hardwareID == nil, let excluded = device.excludedHardwareID { excludedHardwareID = excluded }
            if let serial = device.hardwareID {
                if let hardwareID {
                    // A different serial invalidates this UUID as a fallback, even if
                    // that screen subsequently stops reporting hardware information.
                    if serial != hardwareID { uuidConflict = true }
                } else if !uuidConflict, serial != excludedHardwareID,
                          device.hardwareConflict || !claimedHardware.contains(serial) {
                    hardwareID = serial
                }
            }
        }
        guard let hardwareID else { return }
        // Port reuse can be reported after the move, even with the selected
        // screen offline. A missing serial alone does not establish a conflict.
        if let previousUUIDs {
            for display in displays {
                let identity = display.identity
                guard let port = identity.uuid, previousUUIDs.contains(port),
                      identity.uuidConflict || (identity.hardwareID != nil && identity.hardwareID != hardwareID)
                else { continue }
                previousUUIDConflicts = (previousUUIDConflicts ?? []).union([port])
            }
        }
        guard let device = displays.first(where: { $0.identity.hardwareID == hardwareID })?.identity else { return }
        hardwareConflict = hardwareConflict || device.hardwareConflict
        // Only an unambiguous serial can confirm a port change. A different
        // screen presenting our old UUID must not also match this record.
        guard !hardwareConflict else { return }
        if let current = device.uuid {
            if uuid != current {
                if let uuid {
                    if uuidConflict {
                        previousUUIDConflicts = (previousUUIDConflicts ?? []).union([uuid])
                    } else {
                        previousUUIDs = (previousUUIDs ?? []).union([uuid])
                    }
                }
                uuid = current
                uuidConflict = device.uuidConflict || previousUUIDConflicts?.contains(current) == true
                excludedHardwareID = device.excludedHardwareID
            } else if let excluded = device.excludedHardwareID {
                excludedHardwareID = excluded
            }
        } else if let uuid, displays.contains(where: { $0.identity.uuid == uuid }) {
            uuidConflict = true
        }
    }

    func matches(_ online: Self) -> Bool {
        let sameUUID = uuid != nil && uuid == online.uuid && !uuidConflict && !online.uuidConflict
        if hardwareConflict || online.hardwareConflict {
            return sameUUID && hardwareID != nil && hardwareID == online.hardwareID
        }
        if let current = online.hardwareID { return hardwareID == current }
        if let hardwareID, hardwareID == excludedHardwareID || hardwareID == online.excludedHardwareID {
            return false
        }
        return sameUUID
    }
}

extension ScreenLightDisplayTarget {
    func observing(_ displays: [ConnectedDisplayInfo]) -> Self {
        var next = self
        // An old port UUID can now belong to a second saved display. Never
        // teach it the first display's serial when that display returns alone.
        let claimedHardware = Set(identities.values.compactMap(\.hardwareID))
        for id in displayIDs {
            var record = identities[id] ?? DeviceIdentity()
            record.observe(key: id, displays: displays, claimedHardware: claimedHardware)
            // A UUID-only record already stored under that UUID needs no migration.
            if record != DeviceIdentity(), record != DeviceIdentity(uuid: id) {
                next.identities[id] = record
            }
        }
        return next
    }

    func matches(_ id: String, display: ConnectedDisplayInfo) -> Bool {
        guard display.canSelect else { return false }
        if let record = identities[id] { return record.matches(display.identity) }
        return display.identity.selectionID == id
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
        let next = setting(display, selected: true)
        guard let id = next.displayIDs.first(where: { next.matches($0, display: display) }) else { return nil }
        var single = next
        single.displayIDs = [id]
        single.displayNames = [id: display.displayLabel]
        return single.normalized()
    }

    func availableID(for display: ConnectedDisplayInfo) -> String? {
        guard let key = display.identity.selectionID else { return nil }
        guard displayIDs.contains(key) else { return key }
        // The original screen moved ports and its confirmed UUID changed. A
        // new screen can now use the old UUID without overwriting that choice.
        guard let previous = identities[key], let serial = previous.hardwareID,
              let uuid = display.identity.uuid, uuid == key,
              previous.uuid != uuid || display.identity.excludedHardwareID == serial else { return nil }
        var index = 1
        while displayIDs.contains("uuid-\(uuid)-\(index)") { index += 1 }
        return "uuid-\(uuid)-\(index)"
    }

    func setting(_ display: ConnectedDisplayInfo, selected: Bool) -> Self {
        var next = self
        next.mode = .specific
        if selected {
            if !isChecked(display), let id = availableID(for: display) {
                next.displayIDs.append(id)
                next.displayNames[id] = display.displayLabel
                var identity = display.identity
                if identity.hardwareID == nil, let uuid = identity.uuid, id != uuid {
                    // The old key can outlive the in-memory port history across a restart.
                    identity.excludedHardwareID = identities[uuid]?.hardwareID ?? identity.excludedHardwareID
                }
                if identity != DeviceIdentity(uuid: id) { next.identities[id] = identity }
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
