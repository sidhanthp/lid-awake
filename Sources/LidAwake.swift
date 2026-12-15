import AppKit
import CryptoKit
import Foundation

private enum AppConfig {
    static let label = "app.lidawake.LidAwake.power-monitor"
    static let helperPath = "/Library/PrivilegedHelperTools/app.lidawake.LidAwake.power-monitor"
    static let launchDaemonPath = "/Library/LaunchDaemons/app.lidawake.LidAwake.power-monitor.plist"
    static let systemSupportDirectory = URL(fileURLWithPath: "/Library/Application Support/Lid Awake (Public Build)", isDirectory: true)
    static let statusPath = systemSupportDirectory.appendingPathComponent("status")
    static let effectivePath = systemSupportDirectory.appendingPathComponent("effective")
    static let supportDirectory = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Application Support/Lid Awake (Public Build)", isDirectory: true)
    static let statePath = supportDirectory.appendingPathComponent("enabled")
    static let resourceHashes: [String: String] = [
        "power-monitor": "@POWER_MONITOR_SHA256@",
        "install-helper": "@INSTALL_HELPER_SHA256@",
        "uninstall-helper": "@UNINSTALL_HELPER_SHA256@"
    ]
}

private struct SystemSnapshot {
    let enabled: Bool
    let powerSource: PowerSource
    let sleepDisabled: Bool
    let helperInstalled: Bool
    let helperRunning: Bool
    let helperConflict: Bool
    var request = BatteryTimer()
    var session: Int?
    var deadline: Date? {
        guard let session, session > 0 else { return nil }
        return Date(timeIntervalSince1970: TimeInterval(session))
    }
    var needsUpdate = false
    let helperState: String
}

@main
final class LidAwakeApplication: NSObject, NSApplicationDelegate {
    private var statusItem: NSStatusItem!
    private var face: LidBuddy?
    private var blink: DispatchWorkItem?
    private var events: PowerEvents?
    private var refreshPending = false
    private var refreshTimer: Timer?
    private var snapshot = SystemSnapshot(
        enabled: false,
        powerSource: .unknown,
        sleepDisabled: false,
        helperInstalled: false,
        helperRunning: false,
        helperConflict: false,
        helperState: "off"
    )
    private var refreshInFlight = false
    private var actionInFlight = false
    private static let fallbackSleepLock = NSLock()
    private static var fallbackSleepCache: (checkedAt: Date, disabled: Bool)?

    static func main() {
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        let delegate = LidAwakeApplication()
        app.delegate = delegate
        app.run()
        _ = delegate
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        statusItem.button?.image = LidBuddy.sleeping.image
        observeChanges()
        refreshStatus()
    }

    private func scheduleRefresh() {
        refreshTimer?.invalidate()
        var delay: TimeInterval = 60
        if let end = snapshot.deadline, snapshot.helperState == "timed" {
            let seconds = end.timeIntervalSinceNow
            // Refresh as the displayed minute changes, including the final second.
            delay = BatteryTimer.nextRefresh(seconds: seconds)
        }
        let timer = Timer(fire: Date(timeIntervalSinceNow: delay), interval: 0, repeats: false) { [weak self] _ in
            self?.refreshStatus()
        }
        RunLoop.main.add(timer, forMode: .common)
        refreshTimer = timer
    }

    func applicationWillTerminate(_ notification: Notification) {
        blink?.cancel()
        refreshTimer?.invalidate()
    }

    private func observeChanges() {
        events = PowerEvents(directory: AppConfig.systemSupportDirectory) { [weak self] in
            self?.refreshStatus()
        }
    }

    private func refreshStatus() {
        guard !refreshInFlight else {
            refreshPending = true
            return
        }
        refreshInFlight = true
        DispatchQueue.global(qos: .utility).async { [weak self] in
            guard let self else { return }
            let result = Self.readSnapshot()
            DispatchQueue.main.async {
                self.snapshot = result
                self.scheduleRefresh()
                self.refreshInFlight = false
                self.rebuildMenu()
                if self.refreshPending {
                    self.refreshPending = false
                    self.refreshStatus()
                }
            }
        }
    }

    private static func readSnapshot() -> SystemSnapshot {
        let launchDaemonURL = URL(fileURLWithPath: AppConfig.launchDaemonPath)
        let helperInstalled = FileManager.default.fileExists(atPath: launchDaemonURL.path)
        let configuredStatePath: String? = {
            guard let data = try? Data(contentsOf: launchDaemonURL),
                  let propertyList = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil) as? [String: Any],
                  let arguments = propertyList["ProgramArguments"] as? [String],
                  arguments.count >= 2 else { return nil }
            return arguments.last
        }()
        let launchdStatus = run("/bin/launchctl", ["print", "system/\(AppConfig.label)"]) ?? ""
        let helperRunning = launchdStatus.contains("state = running") && launchdStatus.contains("pid =")
        let helperConflict = (helperInstalled || helperRunning) && configuredStatePath != AppConfig.statePath.path
        let statePath = helperConflict ? (configuredStatePath ?? AppConfig.statePath.path) : AppConfig.statePath.path

        let fields = (try? String(contentsOfFile: statePath, encoding: .utf8))?
            .split(whereSeparator: \.isWhitespace) ?? []
        let enabled = fields.first == "1"
        let request = BatteryTimer(fields)
        let session = request.session(try? String(contentsOf:
            AppConfig.systemSupportDirectory.appendingPathComponent("battery-session"), encoding: .utf8))
        let installedData = try? Data(contentsOf: URL(fileURLWithPath: AppConfig.helperPath))
        let needsUpdate = helperInstalled && !(installedData.map { resourceHashMatches($0, named: "power-monitor") } ?? false)

        let powerSource = PowerReading.current().source

        var helperState = (try? String(contentsOf: AppConfig.statusPath, encoding: .utf8))?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? "unknown"
        let helperEffective = (try? String(contentsOf: AppConfig.effectivePath, encoding: .utf8))?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let sleepDisabled: Bool
        if helperRunning && (helperEffective == "0" || helperEffective == "1") {
            sleepDisabled = helperEffective == "1"
        } else {
            let fallback = readFallbackSleepState()
            sleepDisabled = fallback ?? false
            if fallback == nil || helperRunning { helperState = "error" }
        }

        return SystemSnapshot(
            enabled: enabled,
            powerSource: powerSource,
            sleepDisabled: sleepDisabled,
            helperInstalled: helperInstalled,
            helperRunning: helperRunning,
            helperConflict: helperConflict,
            request: request,
            session: session,
            needsUpdate: needsUpdate,
            helperState: helperState
        )
    }

    private static func readFallbackSleepState() -> Bool? {
        fallbackSleepLock.lock()
        defer { fallbackSleepLock.unlock() }
        if let cache = fallbackSleepCache, Date().timeIntervalSince(cache.checkedAt) < 15 {
            return cache.disabled
        }
        guard let fullOutput = run("/usr/bin/pmset", ["-g"]),
              fullOutput.contains("Currently in use:") else { return nil }
        let disabled = fullOutput
            .split(whereSeparator: \.isNewline)
            .first(where: { $0.contains("SleepDisabled") })?
            .split(whereSeparator: \.isWhitespace)
            .last == "1"
        fallbackSleepCache = (Date(), disabled)
        return disabled
    }

    private static func run(_ path: String, _ arguments: [String]) -> String? {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: path)
        process.arguments = arguments
        let output = Pipe()
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        do {
            try process.run()
            let data = output.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            guard process.terminationStatus == 0 else { return nil }
            return String(data: data, encoding: .utf8)
        } catch {
            return nil
        }
    }

    private func showFace(_ next: LidBuddy, on button: NSStatusBarButton) {
        guard next != face else { return }
        blink?.cancel()
        let waking = face == .sleeping && next == .awake
        face = next
        button.image = next.image
        guard waking, !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else { return }

        // Blink once on wake. Status changes cancel either pending frame.
        let close = DispatchWorkItem { [weak self, weak button] in
            guard let self, let button else { return }
            button.image = LidBuddy.sleeping.image
            let reopen = DispatchWorkItem { [weak button] in button?.image = LidBuddy.awake.image }
            self.blink = reopen
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.1, execute: reopen)
        }
        blink = close
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.18, execute: close)
    }

    private func rebuildMenu() {
        guard let button = statusItem.button else { return }
        let thermal = snapshot.helperRunning && snapshot.helperState == "thermal"
        let duration = snapshot.request.minutes == 120 ? "2 hr" : "\(snapshot.request.minutes) min"
        let now = Int(Date().timeIntervalSince1970)
        let selected = snapshot.enabled ? snapshot.request.selectedMinutes(session: snapshot.session, now: now) : 0
        let timed = snapshot.powerSource == .battery && snapshot.helperState == "timed"
            && snapshot.sleepDisabled && snapshot.helperRunning && selected > 0 && (snapshot.session ?? 0) > now
        let remaining = timed ? Int(ceil(Double((snapshot.session ?? now) - now) / 60)) : 0
        let overdue = snapshot.powerSource == .battery && snapshot.sleepDisabled && !timed && snapshot.enabled
        let needsAttention = overdue || snapshot.helperConflict || snapshot.helperState == "error"
            || (snapshot.enabled && !snapshot.helperRunning)
            || (snapshot.helperInstalled && !snapshot.helperRunning)
        let awake = timed || (snapshot.enabled && snapshot.powerSource == .ac && snapshot.sleepDisabled)
        let next: LidBuddy = needsAttention ? .warning : thermal ? .cooling : awake ? .awake : .sleeping
        showFace(next, on: button)
        button.title = timed && remaining > 0 ? " \(remaining)m" : ""
        let tooltipStatus: String
        if snapshot.helperConflict {
            tooltipStatus = "monitor belongs to another account"
        } else if snapshot.helperState == "error" {
            tooltipStatus = "sleep setting could not be confirmed"
        } else if snapshot.helperInstalled && !snapshot.helperRunning {
            tooltipStatus = "background monitor is not running"
        } else if thermal {
            tooltipStatus = "paused to cool down"
        } else if snapshot.needsUpdate {
            tooltipStatus = "update the background monitor for one-time timers"
        } else if snapshot.enabled && snapshot.powerSource == .unknown {
            tooltipStatus = "power source unavailable"
        } else if timed {
            tooltipStatus = "awake on battery, \(remaining) min left"
        } else if overdue {
            tooltipStatus = "sleep is still disabled on battery"
        } else if snapshot.enabled && snapshot.powerSource == .battery {
            tooltipStatus = "normal sleep on battery"
        } else if snapshot.enabled && selected > 0 {
            tooltipStatus = "awake on AC and for \(duration) after unplugging"
        } else if snapshot.enabled {
            tooltipStatus = "enabled on AC; normal sleep on battery"
        } else if snapshot.sleepDisabled {
            tooltipStatus = "off; system sleep is still disabled"
        } else {
            tooltipStatus = "off; normal sleep"
        }
        button.toolTip = "Lid Awake — \(tooltipStatus)"

        button.setAccessibilityLabel("Lid Awake — \(tooltipStatus)")

        let menu = NSMenu()
        menu.autoenablesItems = false

        let toggle = NSMenuItem(
            title: "Keep Awake While Plugged In",
            action: #selector(toggleEnabled(_:)),
            keyEquivalent: ""
        )
        toggle.target = self
        toggle.state = snapshot.enabled ? .on : .off
        toggle.isEnabled = !actionInFlight && !snapshot.helperConflict
        menu.addItem(toggle)

        let battery = NSMenuItem(title: "Battery Timer", action: nil, keyEquivalent: "")
        let choices = NSMenu()
        choices.autoenablesItems = false
        for minutes in [0] + BatteryTimer.choices {
            let title = minutes == 0 ? "Sleep Normally" : minutes == 120 ? "Stay Awake for 2 Hours" : "Stay Awake for \(minutes) Minutes"
            let item = NSMenuItem(title: title, action: #selector(selectDuration(_:)), keyEquivalent: "")
            item.target = self
            item.tag = minutes
            item.isEnabled = !thermal || minutes == 0
            item.state = selected == minutes ? .on : .off
            choices.addItem(item)
        }
        choices.addItem(.separator())
        let remember = NSMenuItem(title: "Remember for Every Unplug", action: #selector(toggleRepeat), keyEquivalent: "")
        remember.target = self
        remember.state = snapshot.request.repeats ? .on : .off
        choices.addItem(remember)
        battery.submenu = choices
        battery.isEnabled = snapshot.enabled && !actionInFlight && !snapshot.helperConflict
        menu.addItem(battery)
        if snapshot.request.minutes > 0 && snapshot.enabled {
            let item = NSMenuItem(title: "Restart Last Timer (\(duration))", action: #selector(selectDuration(_:)), keyEquivalent: "")
            item.tag = snapshot.request.minutes
            item.target = self
            item.isEnabled = battery.isEnabled && !thermal
            menu.addItem(item)
        }
        menu.addItem(.separator())

        let power = NSMenuItem(title: "Power: \(snapshot.powerSource.description)", action: nil, keyEquivalent: "")
        power.isEnabled = false
        menu.addItem(power)

        let statusTitle: String
        if snapshot.helperConflict {
            statusTitle = "Status: Monitor belongs to another account"
        } else if actionInFlight {
            statusTitle = "Status: Applying change…"
        } else if snapshot.helperInstalled && !snapshot.helperRunning {
            statusTitle = snapshot.sleepDisabled
                ? "Status: Monitor stopped; sleep may still be disabled"
                : "Status: Background monitor isn’t running"
        } else if snapshot.enabled && !snapshot.helperRunning {
            statusTitle = "Status: Background monitor needs setup"
        } else if snapshot.helperState == "error" {
            statusTitle = "Status: Couldn’t confirm the sleep setting"
        } else if thermal {
            statusTitle = "Status: Cooling down · Open lid when cool"
        } else if snapshot.enabled && snapshot.powerSource == .unknown {
            statusTitle = "Status: Power source unavailable"
        } else if timed, let deadline = snapshot.deadline {
            statusTitle = "Status: Awake until " + DateFormatter.localizedString(from: deadline, dateStyle: .none, timeStyle: .short)
        } else if snapshot.enabled && snapshot.powerSource == .ac && snapshot.sleepDisabled {
            statusTitle = "Status: Awake with the lid closed"
        } else if snapshot.enabled && snapshot.powerSource == .battery && !snapshot.sleepDisabled {
            statusTitle = "Status: Normal sleep on battery"
        } else if snapshot.enabled && snapshot.powerSource == .battery {
            statusTitle = "Status: Sleep is still disabled on battery"
        } else if snapshot.enabled && snapshot.powerSource == .ac {
            statusTitle = "Status: Awake setting not confirmed"
        } else if !snapshot.enabled && snapshot.helperRunning && snapshot.helperState == "active" {
            statusTitle = "Status: Restoring saved sleep setting…"
        } else if !snapshot.enabled && snapshot.sleepDisabled {
            statusTitle = "Status: Sleep is disabled by another setting"
        } else {
            statusTitle = "Status: Normal sleep"
        }
        let status = NSMenuItem(title: statusTitle, action: nil, keyEquivalent: "")
        status.isEnabled = false
        menu.addItem(status)

        let detail: String
        if snapshot.request.repeats && snapshot.request.minutes > 0 {
            detail = "Every unplug: \(duration) or until 20% battery"
        } else if selected > 0 {
            detail = timed ? "One time · Stops at 20% battery" : "Next unplug only: \(duration) or until 20% battery"
        } else {
            detail = "No battery timer scheduled"
        }
        let behavior = NSMenuItem(title: snapshot.enabled ? detail : "Turn on to configure battery use", action: nil, keyEquivalent: "")
        behavior.isEnabled = false
        menu.addItem(behavior)

        menu.addItem(.separator())

        if snapshot.needsUpdate || (snapshot.helperInstalled && !snapshot.helperRunning) {
            let update = NSMenuItem(title: "Update Background Monitor…", action: #selector(updateHelper), keyEquivalent: "")
            update.target = self
            update.isEnabled = !actionInFlight && !snapshot.helperConflict
            menu.addItem(update)
        }

        let remove = NSMenuItem(
            title: "Remove Background Monitor…",
            action: #selector(removeHelper(_:)),
            keyEquivalent: ""
        )
        remove.target = self
        remove.isEnabled = snapshot.helperInstalled && !actionInFlight && !snapshot.helperConflict
        menu.addItem(remove)

        let quit = NSMenuItem(title: "Quit Menu Bar App", action: #selector(quitApp(_:)), keyEquivalent: "q")
        quit.target = self
        menu.addItem(quit)

        statusItem.menu = menu
    }

    @objc private func updateHelper() {
        guard !actionInFlight, !snapshot.helperConflict else { return }
        installHelper(afterUpdate: {})
    }

    @objc private func toggleEnabled(_ sender: NSMenuItem) {
        guard !actionInFlight, !snapshot.helperConflict else { return }
        if snapshot.enabled {
            do {
                try writeState(false)
                if snapshot.helperInstalled && !snapshot.helperRunning {
                    installHelper(recovering: true)
                } else {
                    refreshStatus()
                }
            } catch {
                showAlert(title: "Couldn’t save the setting", message: error.localizedDescription)
            }
            return
        }

        do {
            try writeState(true)
        } catch {
            showAlert(title: "Couldn’t save the setting", message: error.localizedDescription)
            return
        }

        if snapshot.helperRunning && !snapshot.needsUpdate {
            refreshStatus()
            return
        }
        installHelper()
    }

    @objc private func selectDuration(_ sender: NSMenuItem) {
        guard snapshot.enabled, !actionInFlight, !snapshot.helperConflict else { return }
        var request = snapshot.request
        request.select(sender.tag)
        apply(request)
    }

    @objc private func toggleRepeat() {
        guard snapshot.enabled, !actionInFlight, !snapshot.helperConflict else { return }
        var request = snapshot.request
        if request.id.isEmpty { request.id = UUID().uuidString }
        request.mode = request.repeats ? .once : .every
        apply(request)
    }

    private func apply(_ request: BatteryTimer) {
        let save = { [weak self] in
            guard let self else { return }
            do {
                try self.writeState(true, request: request)
            } catch {
                self.showAlert(title: "Couldn’t save the timer", message: error.localizedDescription)
            }
            self.refreshStatus()
        }
        if snapshot.needsUpdate || !snapshot.helperRunning {
            installHelper(afterUpdate: save)
        } else {
            save()
        }
    }

    private func writeState(_ enabled: Bool, request: BatteryTimer? = nil) throws {
        try FileManager.default.createDirectory(
            at: AppConfig.supportDirectory,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o755]
        )
        var preference = request ?? snapshot.request
        if request == nil && !preference.repeats { preference.mode = .idle }
        let state = preference.serialized(enabled: enabled)
        try state.write(to: AppConfig.statePath, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: AppConfig.statePath.path)
    }

    private func installHelper(recovering: Bool = false, afterUpdate: (() -> Void)? = nil) {
        guard let helperURL = Bundle.main.url(forResource: "power-monitor", withExtension: nil),
              let installerURL = Bundle.main.url(forResource: "install-helper", withExtension: "sh"),
              let helperData = try? Data(contentsOf: helperURL),
              let installerData = try? Data(contentsOf: installerURL),
              Self.resourceHashMatches(helperData, named: "power-monitor"),
              Self.resourceHashMatches(installerData, named: "install-helper") else {
            if afterUpdate == nil { try? writeState(false) }
            showAlert(title: "App files could not be verified", message: "Replace Lid Awake with a fresh copy and try again.")
            refreshStatus()
            return
        }

        do {
            let daemon: [String: Any] = [
                "Label": AppConfig.label,
                "ProgramArguments": [AppConfig.helperPath, AppConfig.statePath.path],
                "RunAtLoad": true,
                "KeepAlive": true,
                "ProcessType": "Background",
                "ThrottleInterval": 10,
                "StandardOutPath": "/var/log/app.lidawake.LidAwake.power-monitor.log",
                "StandardErrorPath": "/var/log/app.lidawake.LidAwake.power-monitor.log"
            ]
            let plistData = try PropertyListSerialization.data(fromPropertyList: daemon, format: .xml, options: 0)
            actionInFlight = true
            rebuildMenu()

            runAsAdministrator(
                scriptData: installerData,
                arguments: [helperData.base64EncodedString(), plistData.base64EncodedString()]
            ) { [weak self] success, details in
                guard let self else { return }
                self.actionInFlight = false
                if success {
                    self.observeChanges()
                    afterUpdate?()
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1) { self.refreshStatus() }
                } else {
                    if !recovering && afterUpdate == nil { try? self.writeState(false) }
                    self.showAlert(
                        title: recovering ? "Sleep setting couldn’t be restored" : "Background monitor wasn’t installed",
                        message: details.isEmpty
                            ? (recovering
                                ? "The monitor is stopped. Sign in as an administrator and try again."
                                : "The administrator request was cancelled.")
                            : details
                    )
                }
                self.refreshStatus()
            }
        } catch {
            if !recovering && afterUpdate == nil { try? writeState(false) }
            showAlert(title: "Couldn’t prepare the background monitor", message: error.localizedDescription)
            refreshStatus()
        }
    }

    @objc private func removeHelper(_ sender: NSMenuItem) {
        guard !actionInFlight, !snapshot.helperConflict,
              let uninstallerURL = Bundle.main.url(forResource: "uninstall-helper", withExtension: "sh"),
              let uninstallerData = try? Data(contentsOf: uninstallerURL),
              Self.resourceHashMatches(uninstallerData, named: "uninstall-helper") else {
            showAlert(title: "App files could not be verified", message: "Replace Lid Awake with a fresh copy and try again.")
            return
        }
        do {
            try writeState(false)
        } catch {
            showAlert(
                title: "Couldn’t turn off before removal",
                message: "The background monitor is still installed. Lid Awake could not save the off state: \(error.localizedDescription)"
            )
            return
        }
        actionInFlight = true
        rebuildMenu()
        runAsAdministrator(scriptData: uninstallerData, arguments: []) { [weak self] success, details in
            guard let self else { return }
            self.actionInFlight = false
            if !success {
                self.showAlert(
                    title: "Background monitor wasn’t removed",
                    message: details.isEmpty ? "The administrator request was cancelled." : details
                )
            }
            self.refreshStatus()
        }
    }

    private func runAsAdministrator(
        scriptData: Data,
        arguments: [String],
        completion: @escaping (Bool, String) -> Void
    ) {
        let encodedScript = scriptData.base64EncodedString()
        let argumentList = arguments.map(Self.shellQuote).joined(separator: " ")
        let shellCommand = "printf '%s' \(Self.shellQuote(encodedScript)) | /usr/bin/base64 -D | /bin/sh -s -- \(argumentList)"
        let appleScript = "do shell script \"\(Self.escapeAppleScript(shellCommand))\" with administrator privileges"

        DispatchQueue.global(qos: .userInitiated).async {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
            process.arguments = ["-e", appleScript]
            let output = Pipe()
            process.standardOutput = output
            process.standardError = output
            var message = ""
            var success = false
            do {
                try process.run()
                let data = output.fileHandleForReading.readDataToEndOfFile()
                process.waitUntilExit()
                message = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                success = process.terminationStatus == 0
            } catch {
                message = error.localizedDescription
            }
            DispatchQueue.main.async { completion(success, message) }
        }
    }

    private static func shellQuote(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    private static func escapeAppleScript(_ value: String) -> String {
        value.replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
    }

    private static func resourceHashMatches(_ data: Data, named name: String) -> Bool {
        let actual = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        return actual == AppConfig.resourceHashes[name]
    }

    @objc private func quitApp(_ sender: NSMenuItem) {
        NSApplication.shared.terminate(nil)
    }

    private func showAlert(title: String, message: String) {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = message
        alert.alertStyle = .warning
        alert.addButton(withTitle: "OK")
        alert.runModal()
    }
}
