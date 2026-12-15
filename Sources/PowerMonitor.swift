import Foundation
import IOKit

enum MonitorError: Error { case unavailable, invalidState }

protocol Inputs {
    var now: Int { get }
    var thermal: ProcessInfo.ThermalState { get }
    func power() -> PowerReading
    func lidClosed() throws -> Bool
    func pmset(_ arguments: [String]) throws -> String
}

func execute(_ path: String, _ arguments: [String]) throws -> String {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: path)
    process.arguments = arguments
    let pipe = Pipe()
    process.standardOutput = pipe
    process.standardError = FileHandle.nullDevice
    try process.run()
    let data = pipe.fileHandleForReading.readDataToEndOfFile()
    process.waitUntilExit()
    guard process.terminationStatus == 0 else { throw MonitorError.unavailable }
    return String(decoding: data, as: UTF8.self)
}

struct MacInputs: Inputs {
    var now: Int { Int(Date().timeIntervalSince1970) }
    var thermal: ProcessInfo.ThermalState { ProcessInfo.processInfo.thermalState }
    func power() -> PowerReading { PowerReading.current() }
    func pmset(_ arguments: [String]) throws -> String { try execute("/usr/bin/pmset", arguments) }
    func lidClosed() throws -> Bool {
        let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOPMrootDomain"))
        guard service != 0 else { throw MonitorError.unavailable }
        defer { IOObjectRelease(service) }
        guard let closed = IORegistryEntryCreateCFProperty(service, "AppleClamshellState" as CFString,
            kCFAllocatorDefault, 0)?.takeRetainedValue() as? Bool else { throw MonitorError.unavailable }
        return closed
    }
}

final class Monitor {
    let input: Inputs
    let directory: URL
    let preference: URL
    private var verifiedAt: Int?
    private var previousTarget: String?
    private var effective = "unknown"

    init(_ input: Inputs, directory: URL, preference: URL) {
        self.input = input
        self.directory = directory
        self.preference = preference
    }

    private func read(_ name: String) throws -> String? {
        let url = directory.appendingPathComponent(name)
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        return try String(contentsOf: url, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func save(_ name: String, _ value: String?) throws {
        guard try read(name) != value else { return }
        let url = directory.appendingPathComponent(name)
        if let value {
            try (value + "\n").write(to: url, atomically: true, encoding: .utf8)
        } else {
            try FileManager.default.removeItem(at: url)
        }
    }

    // The user controls this file. Never follow a symlink or block on a FIFO.
    private func settings() -> [Substring] {
        let fd = open(preference.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
        guard fd >= 0 else { return [] }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_size <= 128 else { return [] }
        var bytes = [UInt8](repeating: 0, count: 129)
        let count = Darwin.read(fd, &bytes, bytes.count)
        guard count > 0, count <= 128 else { return [] }
        return String(decoding: bytes.prefix(count), as: UTF8.self).split(whereSeparator: \.isWhitespace)
    }

    private func readEffective() throws -> String {
        let lines = try input.pmset(["-g"]).split(separator: "\n")
        guard lines.first == "System-wide power settings:", lines.contains("Currently in use:") else {
            throw MonitorError.unavailable
        }
        var found: String?
        for line in lines {
            let parts = line.split(whereSeparator: \.isWhitespace)
            if parts.first == "SleepDisabled" {
                guard found == nil, parts.count == 2, ["0", "1"].contains(parts[1]) else {
                    throw MonitorError.invalidState
                }
                found = String(parts[1])
            }
        }
        return found ?? "0"
    }

    private func timer(_ fields: [Substring], charge: Int?, now: Int, paused: Bool) throws -> Int? {
        // Honor existing five-minute preferences from 1.1 without offering new ones.
        guard fields.count == 3, let minutes = Int(fields[1]), [5,15,30,60,120].contains(minutes),
              UUID(uuidString: String(fields[2])) != nil else { return nil }
        let id = fields[2]
        let saved = try read("battery-session")?.split(separator: " ") ?? []
        let limit = now + minutes * 60
        let end = saved.first == id ? (Int(saved.last ?? "") ?? 0) : limit
        let valid = !paused && (charge ?? 0) > 20 && end > now && end <= limit
        try save("battery-session", "\(id) \(valid ? end : 0)")
        return valid ? end : nil
    }

    // Reconcile on events and deadline expiry. Periodically verify the global
    // setting in case another utility changed it while our target stayed fixed.
    func update() -> Int {
        do {
            // A reconnect detected during the final lid check should take
            // effect immediately, even if its notification has already fired.
            let delay = try reconcile()
            return delay == 0 ? max(1, try reconcile()) : delay
        }
        catch {
            verifiedAt = nil
            try? save("effective", "unknown")
            try? save("status", "error")
            return 3
        }
    }

    private func reconcile() throws -> Int {
        let now = input.now
        let fields = settings()
        let enabled = fields.first == "1"
        let active = try read("override-active")
        var baseline = try read("baseline")
        guard active == "0" || active == "1",
              active != "1" || baseline != nil,
              baseline == nil || baseline == "0" || baseline == "1" else { throw MonitorError.invalidState }
        if enabled && baseline == nil {
            baseline = try readEffective()
            try save("baseline", baseline)
        }
        let power = input.power()
        let heat = input.thermal
        let wasPaused = try read("thermal-pause") == "1"
        var paused = heat == .serious || heat == .critical || wasPaused
        if wasPaused && heat == .nominal && (try? input.lidClosed()) == false { paused = false }
        var pending = try read("pending-lid-sleep") == "1"
        var deadline: Int?
        var target: String?
        var status = "off"
        if enabled {
            if power.source == .ac {
                try save("battery-session", nil)
                if !paused { pending = false }
            } else if power.source == .battery {
                deadline = try timer(fields, charge: power.charge, now: now, paused: paused)
                if try read("last-power") == "AC Power" || deadline != nil { pending = true }
            }
            if paused {
                if !wasPaused { pending = true }
                status = "thermal"
                target = "0"
            } else {
                switch power.source {
                case .ac: status = "active"; target = "1"
                case .battery:
                    status = deadline == nil ? "battery" : "timed"
                    target = deadline == nil ? "0" : "1"
                case .unknown: status = "unknown"; target = "0"
                }
            }
        } else {
            pending = false
            paused = false
            try save("battery-session", nil)
            if active == "1" { target = baseline }
        }
        try save("pending-lid-sleep", pending ? "1" : nil)
        try save("thermal-pause", paused ? "1" : nil)
        if !enabled || power.source != .unknown {
            try save("last-power", enabled ? power.source.rawValue : nil)
        }

        let checkLid = pending && (paused || status == "battery")
        if verifiedAt == nil || previousTarget != target || checkLid || abs(now - (verifiedAt ?? now)) >= 60 {
            effective = try readEffective()
            if let target, effective != target {
                if target != baseline { try save("override-active", "1") }
                _ = try input.pmset(["-a", "disablesleep", target])
                effective = try readEffective()
                guard effective == target else { throw MonitorError.unavailable }
            }
            if effective == baseline { try save("override-active", "0") }
            previousTarget = target
            verifiedAt = now
        }
        if !enabled { try save("baseline", nil) }
        try save("effective", effective)
        try save("status", status)
        if checkLid && effective == "0" {
            if try input.lidClosed() {
                let latest = input.power().source
                if !paused && latest == .unknown { throw MonitorError.unavailable }
                guard settings() == fields, paused || latest == .battery else { return 0 }
                if try input.lidClosed() { _ = try input.pmset(["sleepnow"]) }
            }
            try save("pending-lid-sleep", nil)
        }
        return min(paused ? 15 : 60, max(1, (deadline ?? (now + 60)) - now))
    }
}

#if !TESTING
@main struct Daemon {
    static func main() {
        guard CommandLine.arguments.count == 2, geteuid() == 0 else { exit(64) }
        umask(0o022)
        let preference = URL(fileURLWithPath: CommandLine.arguments[1])
        let monitor = Monitor(MacInputs(), directory: URL(fileURLWithPath: "/Library/Application Support/Lid Awake (Public Build)"),
                              preference: preference)
        var timer: Timer?
        var updating = false
        var pending = false
        func update() {
            // Process.waitUntilExit can service the run loop while pmset runs.
            guard !updating else { pending = true; return }
            updating = true
            timer?.invalidate()
            let delay = monitor.update()
            updating = false
            if pending {
                pending = false
                DispatchQueue.main.async { update() }
                return
            }
            timer = Timer.scheduledTimer(withTimeInterval: Double(delay), repeats: false) { _ in DispatchQueue.main.async { update() } }
        }
        let events = PowerEvents(directory: preference.deletingLastPathComponent(), change: update)
        update()
        withExtendedLifetime(events) { RunLoop.main.run() }
    }
}
#endif
