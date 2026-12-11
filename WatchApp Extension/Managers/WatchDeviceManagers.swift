//
//  WatchDeviceManagers.swift
//  WatchApp Extension
//
//  The device managers the watch can be passed, by identifier, for managers built from another
//  controller's exported configuration: the device kits `WatchPluginManager` loads.
//
//  Copyright © 2026 LoopKit Authors. All rights reserved.
//

import LoopKit
import LoopCore
import os

/// A CGM the watch reads itself, built from the phone's export: beside the phone (a manager that
/// follows the phone's configuration as it changes), or in the phone's place while the watch holds
/// the pod (SENSORLOAN, prototype: a sensor that serves one controller at a time).
typealias WatchCGMManager = CGMManager & PluginConfigurationSharing

/// By the manager's `pluginIdentifier`, which is what its export carries.
private func watchCGMManagerType(_ identifier: String) -> WatchCGMManager.Type? {
    WatchPluginManager.shared.cgmManagerType(withIdentifier: identifier) as? WatchCGMManager.Type
}

/// A CGM manager built from another controller's export and this watch's saved `localState`.
func watchCGMManager(adopting configuration: SharedPluginConfiguration, localState: [String: Any]?) -> WatchCGMManager? {
    watchCGMManagerType(configuration.managerIdentifier)?.init(adopting: configuration, localState: localState)
}

/// A CGM manager restored from its saved `managerIdentifier` and `state`.
func watchCGMManager(rawValue: [String: Any]) -> WatchCGMManager? {
    guard let identifier = rawValue["managerIdentifier"] as? String,
          let rawState = rawValue["state"] as? CGMManager.RawStateValue else { return nil }
    return watchCGMManagerType(identifier)?.init(rawState: rawState)
}

/// What the watch's CGM needs from the user (a code, or the app kept open while it searches); changes
/// reach the manager's status observers.
func watchCGMStatusNote(_ manager: CGMManager?) -> String? {
    manager?.shortStatusNote
}

/// Whether the watch's CGM is searching for its sensor, which on the watch needs the app kept open.
func watchCGMIsSearching(_ manager: CGMManager?) -> Bool {
    manager?.isSearchingForSensor == true
}

/// Whether the watch's CGM reports a valid sensor session, as every CGM manager does in its status; true when
/// the watch has no CGM. The kit says what is missing in its status note; `LoanControl` decides what it stops.
func watchCGMHasSensorSession(_ manager: CGMManager?) -> Bool {
    manager?.cgmManagerStatus.hasValidSensorSession ?? true
}

/// Whether the phone's reading is known to come from a sensor other than the one the watch's CGM reads: after
/// the phone moves to a new sensor, its latest reading is still the old sensor's.
func watchCGMReadingIsFromAnotherSensor(_ manager: CGMManager?, readingDeviceName: String?) -> Bool {
    guard let name = watchCGMSensorName(manager), let readingDeviceName else { return false }
    return name != readingDeviceName
}

func watchCGMSensorName(_ manager: CGMManager?) -> String? {
    manager?.cgmManagerStatus.device?.name
}

/// The model the CGM reports for its sensor ("G7", "ONE+", "Libre 3 Plus"): what the screens call it.
func watchCGMShortName(_ manager: CGMManager?) -> String? {
    manager?.cgmManagerStatus.device?.model
}

/// The watch's own sensor as the screens name and time it: the CGM's model, and how often the sensor
/// reaches the watch, measured from its connections (a G7 connects every 5 minutes, a Libre 3 holds the
/// link and sends every minute). Set by `WatchCGMHost`; read from any thread by the glance.
struct WatchSensorRhythm: Sendable, Equatable {
    var name: String
    var interval: TimeInterval

    static let unknown = WatchSensorRhythm(
        name: NSLocalizedString("CGM", comment: "What the watch calls its sensor before it knows the model"),
        interval: 5 * 60)

    private static let lock = OSAllocatedUnfairLock(initialState: unknown)
    static var current: WatchSensorRhythm {
        get { lock.withLock { $0 } }
        set { lock.withLock { $0 = newValue } }
    }

    /// The gap between two connections, as a whole number of minutes from 1 to 5; nil for a gap that
    /// is part of one connection (under 45 s) or spans missed readings (over 6 minutes).
    static func interval(fromGap gap: TimeInterval) -> TimeInterval? {
        guard gap >= 45, gap <= 6 * 60 else { return nil }
        return min(5 * 60, max(60, (gap / 60).rounded() * 60))
    }
}

/// When the watch last had a link to the sensor, readings or not.
func watchCGMLastConnection(_ manager: CGMManager?) -> Date? {
    manager?.cgmManagerStatus.lastCommunicationDate
}

extension DeviceManager {
    /// What the watch saves, as stock saves a manager: `managerIdentifier` and `state`.
    var watchRawValue: [String: Any] {
        ["managerIdentifier": pluginIdentifier, "state": rawState]
    }
}
