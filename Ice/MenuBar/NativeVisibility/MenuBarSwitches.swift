//
//  MenuBarSwitches.swift
//  Ice
//

import Cocoa

/// Hides apps' menu bar items using macOS 27's own "Allow in the Menu Bar" switches,
/// the ones shown in System Settings > Menu Bar.
///
/// Unlike the restriction behind assessment mode, the switches leave Notification
/// Center and the microphone and camera indicator alone. `MenuBarAgent` stores them
/// in a group container that can only be read with Full Disk Access, and observes
/// changes made through CoreFoundation's container-aware preference functions.
///
/// The switches belong to the user and outlive Ice, so every app that Ice turns off is
/// recorded first, and only recorded apps are turned back on: when they're shown, when
/// Ice quits, and when it next launches, in case it didn't get to quit normally.
///
/// The storage format and approach come from Michael Yu's work in jordanbaird/Ice#995.
@MainActor
enum MenuBarSwitches {
    enum SwitchError: LocalizedError {
        case unreadable
        case notSynchronized

        var errorDescription: String? {
            switch self {
            case .unreadable: "The menu bar switches can't be read"
            case .notSynchronized: "The menu bar switches couldn't be saved"
            }
        }
    }

    /// A Boolean value that indicates whether the switches can be read.
    static var isAvailable: Bool {
        (try? Storage.read()) != nil
    }

    /// The apps that Ice has turned off and not yet turned back on.
    private static var recorded: Set<String> {
        get { Set(Defaults.stringArray(forKey: .menuBarSwitchesTurnedOff) ?? []) }
        set { Defaults.set(newValue.sorted(), forKey: .menuBarSwitchesTurnedOff) }
    }

    /// Turns off the given apps, and turns on the ones that Ice turned off earlier that
    /// aren't among them. Returns the given apps that don't have a switch.
    ///
    /// An app that is already off, but not by Ice, was turned off by the user, and is
    /// left alone.
    @discardableResult
    static func turnOff(_ bundleIdentifiers: Set<String>) throws -> Set<String> {
        var list = try Storage.read()
        let states = list.states
        let switches = Dictionary(uniqueKeysWithValues: bundleIdentifiers.map {
            ($0, switchIdentifier(for: $0, states: states))
        })

        let previous = recorded
        let turningOff = Set(switches.values.filter { states[$0] == true })
        let turningOn = previous.subtracting(switches.values)

        // Record before writing, so that nothing stays off if Ice quits in between.
        recorded = previous.union(turningOff)
        list.set(false, for: turningOff)
        list.set(true, for: turningOn)
        if !turningOff.isEmpty || !turningOn.isEmpty {
            try Storage.write(list)
            if missesChanges {
                restartAgent()
            }
        }
        recorded.subtract(turningOn)

        return bundleIdentifiers.filter { states[switches[$0] ?? $0] == nil }
    }

    /// Turns on every app that Ice turned off, including in an earlier run.
    static func restore() {
        guard !recorded.isEmpty else {
            return
        }
        do {
            try turnOff([])
        } catch {
            // The record is kept, so the next attempt can restore the apps.
            Logger.menuBarSwitches.error("Failed to restore menu bar switches: \(error.localizedDescription)")
        }
    }

    /// Restarts the process that draws the menu bar. The system relaunches it.
    static func restartAgent() {
        // It doesn't respond to a regular request to quit.
        for app in NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.MenuBarAgent") {
            Logger.menuBarSwitches.info("Restarting MenuBarAgent")
            kill(app.processIdentifier, SIGTERM)
        }
    }

    /// A Boolean value that indicates whether `MenuBarAgent` no longer notices changes
    /// to the switches.
    ///
    /// That's the case once Control Center has relaunched, until `MenuBarAgent` does too.
    /// Both launch around the same time during login, so allow for some difference.
    private static var missesChanges: Bool {
        guard
            let agentLaunch = launchTime(ofApp: "com.apple.MenuBarAgent"),
            let controlCenterLaunch = launchTime(ofApp: "com.apple.controlcenter")
        else {
            return false
        }
        return controlCenterLaunch - agentLaunch > 60
    }

    /// Returns the time at which the given app launched, in seconds.
    ///
    /// `NSRunningApplication` doesn't know the launch date of system agents.
    private static func launchTime(ofApp bundleIdentifier: String) -> Int? {
        guard let app = NSRunningApplication.runningApplications(withBundleIdentifier: bundleIdentifier).first else {
            return nil
        }
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.stride
        var name = [CTL_KERN, KERN_PROC, KERN_PROC_PID, app.processIdentifier]
        guard sysctl(&name, UInt32(name.count), &info, &size, nil, 0) == 0, size > 0 else {
            return nil
        }
        return info.kp_proc.p_starttime.tv_sec
    }

    /// Returns the identifier of the switch for the given app.
    ///
    /// Some items belong to a helper inside another app, and macOS keeps the switch for
    /// the outermost app, e.g. Docker Desktop.
    private static func switchIdentifier(for bundleIdentifier: String, states: [String: Bool]) -> String {
        guard
            states[bundleIdentifier] == nil,
            let url = NSRunningApplication.runningApplications(withBundleIdentifier: bundleIdentifier).first?.bundleURL,
            let index = url.pathComponents.firstIndex(where: { $0.hasSuffix(".app") }),
            let outermost = Bundle(path: NSString.path(withComponents: Array(url.pathComponents[...index])))?.bundleIdentifier,
            states[outermost] != nil
        else {
            return bundleIdentifier
        }
        return outermost
    }
}

// MARK: - SwitchList

extension MenuBarSwitches {
    /// The list of switches, as `MenuBarAgent` stores it.
    ///
    /// The list is a flat array of alternating keys and values. A key is
    /// `{"bundle": {"_0": "<bundle identifier>"}}`, or has a different shape for apps
    /// without one, and a value has an `isAllowed` flag. Everything else is kept as is.
    struct SwitchList {
        private(set) var array: [Any]

        init(array: [Any]) {
            self.array = array
        }

        /// The state of each app's switch, by bundle identifier.
        var states: [String: Bool] {
            var states = [String: Bool]()
            forEachApp { _, bundleIdentifier, value in
                if let isAllowed = value["isAllowed"] as? Bool {
                    states[bundleIdentifier] = (states[bundleIdentifier] ?? false) || isAllowed
                }
            }
            return states
        }

        /// Sets the switches of the given apps, ignoring apps that don't have one.
        mutating func set(_ isAllowed: Bool, for bundleIdentifiers: Set<String>) {
            var newArray = array
            forEachApp { index, bundleIdentifier, value in
                if bundleIdentifiers.contains(bundleIdentifier), value["isAllowed"] is Bool {
                    var value = value
                    value["isAllowed"] = isAllowed
                    newArray[index] = value
                }
            }
            array = newArray
        }

        private func forEachApp(_ body: (_ valueIndex: Int, _ bundleIdentifier: String, _ value: [String: Any]) -> Void) {
            for index in stride(from: 1, to: array.count, by: 2) {
                if
                    let key = array[index - 1] as? [String: Any],
                    let bundle = key["bundle"] as? [String: Any],
                    let bundleIdentifier = bundle["_0"] as? String,
                    let value = array[index] as? [String: Any]
                {
                    body(index, bundleIdentifier, value)
                }
            }
        }
    }
}

// MARK: - Storage

extension MenuBarSwitches {
    /// Access to the preference that stores the switches.
    private enum Storage {
        private typealias CopyValue = @convention(c) (CFString, CFString, CFString, CFString, CFString) -> Unmanaged<CFPropertyList>?
        private typealias SetValue = @convention(c) (CFString, CFPropertyList?, CFString, CFString, CFString, CFString) -> Void
        private typealias Synchronize = @convention(c) (CFString, CFString, CFString, CFString) -> DarwinBoolean

        private static let key = "trackedApplications" as CFString
        private static let suite = "group.com.apple.controlcenter" as CFString
        private static let container = NSHomeDirectory().appending("/Library/Group Containers/group.com.apple.controlcenter") as CFString

        /// The functions are private, so they're looked up at runtime.
        private static let functions: (copy: CopyValue, set: SetValue, synchronize: Synchronize)? = {
            guard
                let handle = dlopen("/System/Library/Frameworks/CoreFoundation.framework/CoreFoundation", RTLD_NOW),
                let copy = dlsym(handle, "_CFPreferencesCopyValueWithContainer"),
                let set = dlsym(handle, "_CFPreferencesSetValueWithContainer"),
                let synchronize = dlsym(handle, "_CFPreferencesSynchronizeWithContainer")
            else {
                return nil
            }
            return (
                unsafeBitCast(copy, to: CopyValue.self),
                unsafeBitCast(set, to: SetValue.self),
                unsafeBitCast(synchronize, to: Synchronize.self)
            )
        }()

        static func read() throws -> SwitchList {
            guard
                let data = functions?.copy(key, suite, kCFPreferencesCurrentUser, kCFPreferencesAnyHost, container)?.takeRetainedValue() as? Data,
                let array = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [Any]
            else {
                throw SwitchError.unreadable
            }
            return SwitchList(array: array)
        }

        static func write(_ list: SwitchList) throws {
            guard let functions else {
                throw SwitchError.unreadable
            }
            let data = try PropertyListSerialization.data(fromPropertyList: list.array, format: .binary, options: 0)
            functions.set(key, data as CFData, suite, kCFPreferencesCurrentUser, kCFPreferencesAnyHost, container)
            guard functions.synchronize(suite, kCFPreferencesCurrentUser, kCFPreferencesAnyHost, container).boolValue else {
                throw SwitchError.notSynchronized
            }
        }
    }
}

// MARK: - Logger

private extension Logger {
    static let menuBarSwitches = Logger(category: "MenuBarSwitches")
}
