//
//  WatchCGMHost.swift
//  WatchApp Extension
//
//  Reads the phone's CGM directly, when the phone's CGM manager shares its configuration: the
//  watch builds its own manager from that export, keeps it across launches and stores its
//  readings beside the phone's.
//
//  Copyright © 2026 LoopKit Authors. All rights reserved.
//

import Foundation
import LoopKit
import LoopCore
import os.log
import WatchKit

@MainActor
@Observable
final class WatchCGMHost {
    static let shared = WatchCGMHost()

    @ObservationIgnored
    private let log = OSLog(category: "WatchCGMHost")

    /// The manager's `managerIdentifier`, `state`, and the export it was built from.
    @ObservationIgnored
    @PersistedProperty(key: "WatchCGMManager")
    private var rawManager: [String: Any]?

    @ObservationIgnored
    private(set) var cgmManager: WatchCGMManager?
    @ObservationIgnored
    private var builtFrom: [String: Any]?

    /// For the sensor page.
    private(set) var isReadingDirectly = false
    private(set) var sensorName: String?
    private(set) var statusNote: String?
    private(set) var lastConnection: Date?
    /// How often the sensor reaches the watch, from the gap between its connections.
    private(set) var readingInterval: TimeInterval = WatchSensorRhythm.unknown.interval
    private(set) var isSearchingForSensor = false

    /// Told when the CGM starts or stops searching for its sensor.
    @ObservationIgnored
    var searchDidChange: ((Bool) -> Void)?
    /// The CGM's alerts now showing on the watch.
    @ObservationIgnored
    private var standingAlerts: Set<Alert.Identifier> = []

    private init() {
        if let raw = rawManager, let manager = watchCGMManager(rawValue: raw) {
            builtFrom = raw["builtFrom"] as? [String: Any]
            install(manager)
        }
    }

    private func updateStatusNote() {
        isReadingDirectly = cgmManager != nil
        sensorName = watchCGMSensorName(cgmManager)
        statusNote = watchCGMStatusNote(cgmManager)
        let previousConnection = lastConnection
        lastConnection = watchCGMLastConnection(cgmManager)
        if let previousConnection, let lastConnection,
           let interval = WatchSensorRhythm.interval(fromGap: lastConnection.timeIntervalSince(previousConnection)) {
            readingInterval = interval
        }
        WatchSensorRhythm.current = WatchSensorRhythm(
            name: watchCGMShortName(cgmManager) ?? WatchSensorRhythm.unknown.name,
            interval: readingInterval)
        let searching = watchCGMIsSearching(cgmManager)
        if searching != isSearchingForSensor {
            isSearchingForSensor = searching
            searchDidChange?(searching)
        }
    }

    /// The phone's context arrived. When its export names a different sensor or code, the manager takes it
    /// in place; a manager is built when the watch has none, or has one for a different kind of CGM. Lets
    /// go of the sensor when the phone stopped sharing.
    func update(from context: WatchContext) {
        guard let raw = context.cgmConfiguration, let configuration = SharedPluginConfiguration(rawValue: raw) else {
            if cgmManager != nil {
                log.default("The phone stopped sharing its CGM; letting go of the sensor")
                remove()
            }
            return
        }
        if cgmManager != nil, let builtFrom, (builtFrom as NSDictionary).isEqual(to: configuration.state) {
            return
        }
        // A new sensor or code, as the phone does it: the same manager, pointed at it. A second manager
        // would claim the same Bluetooth restore identifier while the first still holds it; watchOS
        // then gives the new one an unusable central until Loop is relaunched.
        if let cgmManager = cgmManager as? (CGMManager & ShareableDeviceControl), cgmManager.pluginIdentifier == configuration.managerIdentifier {
            cgmManager.adoptConfiguration(configuration)
            log.default("CGM manager took the phone's new configuration in place (%{public}@)", configuration.managerIdentifier)
            builtFrom = configuration.state
            save(cgmManager)
            LoopDataManager.shared.directGlucoseDidEnd()
            updateStatusNote()
            return
        }
        guard let manager = watchCGMManager(adopting: configuration, localState: nil) else {
            log.default("The phone's CGM (%{public}@) can't be read from the watch", configuration.managerIdentifier)
            return
        }
        log.default("CGM manager built from the phone's configuration (%{public}@)", configuration.managerIdentifier)
        remove()
        builtFrom = configuration.state
        install(manager)
        save(manager)
    }

    /// SENSORLOAN (prototype): a sensor that serves one controller at a time goes where the pod goes.
    /// Taken when the watch takes the pod, released when it lets the pod go; the phone does the reverse.
    nonisolated static func sensorFollowsPod(held: Bool) {
        Task { @MainActor in
            guard let control = shared.cgmManager as? ExclusiveDeviceControl else { return }
            if held { control.takeControl() } else { control.releaseControl() }
            shared.log.default("Sensor %{public}@ with the pod", held ? "taken" : "released")
            WatchLogFile.append("[cgm] sensor \(held ? "taken" : "released") with the pod")
            shared.updateStatusNote()
        }
    }

    /// Takes the person's acknowledgement of an alert the watch's CGM raised.
    func alertResponder(for managerIdentifier: String) -> AlertResponder? {
        cgmManager?.pluginIdentifier == managerIdentifier ? cgmManager : nil
    }

    private func install(_ manager: WatchCGMManager) {
        manager.cgmManagerDelegate = self
        manager.addStatusObserver(self, queue: .main)
        cgmManager = manager
        updateStatusNote()
    }

    private func remove() {
        guard let previous = cgmManager else { return }
        // It has no delegate to withdraw them through once it is let go.
        standingAlerts.forEach(WatchAlertPresenter.retract)
        standingAlerts = []
        previous.cgmManagerDelegate = nil
        previous.removeStatusObserver(self)
        Task { await previous.delete() }
        cgmManager = nil
        builtFrom = nil
        rawManager = nil
        updateStatusNote()
        LoopDataManager.shared.directGlucoseDidEnd()
    }

    private func save(_ manager: CGMManager) {
        var raw = manager.watchRawValue
        raw["builtFrom"] = builtFrom
        rawManager = raw
    }
}

/// Its `cgmManager(_:didUpdate:)`, below, serves as delegate and as status observer: the search and the note
/// change without the manager's state changing, and reach only status observers.
extension WatchCGMHost: CGMManagerStatusObserver {}

extension WatchCGMHost: CGMManagerDelegate {
    func startDateToFilterNewData(for manager: CGMManager) async -> Date? {
        LoopDataManager.shared.glucoseStore?.latestGlucose?.startDate
    }

    func cgmManager(_ manager: CGMManager, hasNew readingResult: CGMReadingResult) async {
        switch readingResult {
        case .newData(let samples):
            log.default("Direct reading: %d sample(s)", samples.count)
            LoopDataManager.shared.addDirectGlucose(samples)
        case .error(let error):
            log.error("CGM reading error: %{public}@", String(describing: error))
        case .unreliableData:
            LoopDataManager.shared.directGlucoseUnreliable()
        case .noData:
            break
        }
    }

    nonisolated func cgmManager(_ manager: CGMManager, hasNew events: [PersistedCgmEvent]) async {}

    /// The phone owns the sensor; a manager passed its configuration lets go when the phone stops sharing.
    nonisolated func cgmManagerWantsDeletion(_ manager: CGMManager) async {}

    func cgmManagerDidUpdateState(_ manager: CGMManager) async {
        guard manager === cgmManager else { return }
        save(manager)
        updateStatusNote()
    }

    nonisolated func credentialStoragePrefix(for manager: CGMManager) -> String {
        "com.loopkit.Loop.WatchCGMHost"
    }

    nonisolated func cgmManager(_ manager: CGMManager, didUpdate status: CGMManagerStatus) {
        Task { @MainActor in
            guard manager === cgmManager else { return }
            updateStatusNote()
        }
    }

    nonisolated func deviceManager(_ manager: DeviceManager, logEventForDeviceIdentifier deviceIdentifier: String?, type: DeviceLogEntryType, message: String, completion: ((Error?) -> Void)?) {
        os_log("%{public}@ %{public}@", log: OSLog(category: "WatchCGMDevice"), type: .default, String(describing: type), message)
        WatchLogFile.append("[cgm] \(deviceIdentifier ?? "-") \(type) \(message)")
        if message == "Sensor connected" { RadioLog.reached("sensor") }   // Testing
        if message.hasPrefix("notify #") { BenchHoldChain.packetArrived() }   // BENCH CHECK 5
        completion?(nil)
    }

    nonisolated func deviceManager(_ manager: DeviceManager, recordAnalyticsEvent name: String, properties: [AnyHashable: Any]?) {}

    // The kit decides what it raises on a watch: what the person has to do here, such as accept a pairing
    // request. The sensor's own alerts are the phone's. With Loop on screen the status note says it.
    func issueAlert(_ alert: Alert) async {
        guard WKApplication.shared().applicationState != .active else {
            log.default("Alert from the watch's CGM with Loop on screen, not shown: %{public}@", alert.identifier.value)
            return
        }
        log.default("Alert from the watch's CGM: %{public}@", alert.identifier.value)
        standingAlerts.insert(alert.identifier)
        WatchAlertPresenter.present(alert)
    }

    func retractAlert(identifier: Alert.Identifier) async {
        standingAlerts.remove(identifier)
        WatchAlertPresenter.retract(identifier)
    }

    nonisolated func doesIssuedAlertExist(identifier: Alert.Identifier) async throws -> Bool { false }

    nonisolated func lookupAllUnretracted(managerIdentifier: String) async throws -> [PersistedAlert] { [] }

    nonisolated func lookupAllUnacknowledgedUnretracted(managerIdentifier: String) async throws -> [PersistedAlert] { [] }

    nonisolated func recordRetractedAlert(_ alert: Alert, at date: Date) async throws {}
}


/// BENCH CHECK 5 (not for a pull request): can the app stay running behind the clock from one sensor packet
/// to the next? Going behind the clock, and then each sensor packet, asks the watch for a new process hold
/// (performExpiringActivity); once that hold is granted the one before it is let go. One log line per hold
/// says how long it lasted and how it ended. Nothing here wakes the app: a broken chain is mended only by
/// the next packet the watch chooses to wake the app for.
enum BenchHoldChain {
    private static let lock = NSLock()
    private static var behindTheClock = false
    private static var count = 0
    private static var letGoOfLatest: (() -> Void)?
    /// The longest one hold waits for the next packet.
    private static let longest: TimeInterval = 90

    static func wentBehindTheClock() {
        lock.lock(); behindTheClock = true; lock.unlock()
        take(why: "behind the clock")
    }

    static func cameToTheFront() {
        lock.lock()
        behindTheClock = false
        let letGo = letGoOfLatest; letGoOfLatest = nil
        lock.unlock()
        letGo?()
    }

    static func packetArrived() {
        lock.lock(); let behind = behindTheClock; lock.unlock()
        if behind { take(why: "packet") }
    }

    private static func take(why: String) {
        lock.lock()
        count += 1
        let n = count
        let letGoOfPrevious = letGoOfLatest
        let gate = DispatchSemaphore(value: 0)
        let ended = BenchHoldEnd()
        letGoOfLatest = { gate.signal() }
        lock.unlock()

        let asked = Date()
        DispatchQueue.global(qos: .userInitiated).async {
            ProcessInfo.processInfo.performExpiringActivity(withReason: "bench check 5 hold \(n)") { expired in
                let age = Date().timeIntervalSince(asked)
                if expired {
                    // Either the hold was refused (this is the only call) or the watch is ending it (the
                    // granted call below is still waiting and returns now).
                    ended.set()
                    WatchLogFile.append(String(format: "[hold] #%d (%@) ended by the watch %.1f s after it was asked for", n, why, age))
                    gate.signal()
                    return
                }
                letGoOfPrevious?()
                let result = gate.wait(timeout: .now() + longest)
                let held = Date().timeIntervalSince(asked)
                if ended.byWatch { return }
                if result == .timedOut {
                    WatchLogFile.append(String(format: "[hold] #%d (%@) ran its %.0f s with no packet after it", n, why, held))
                } else {
                    WatchLogFile.append(String(format: "[hold] #%d (%@) granted in %.2f s, held %.1f s, let go", n, why, age, held))
                }
            }
        }
    }
}

private final class BenchHoldEnd: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false
    func set() { lock.lock(); value = true; lock.unlock() }
    var byWatch: Bool { lock.lock(); defer { lock.unlock() }; return value }
}
