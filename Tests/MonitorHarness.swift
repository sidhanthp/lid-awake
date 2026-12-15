import Foundation

struct TestInputs: Inputs {
    let root: URL
    func value(_ key: String) -> String {
        (try! String(contentsOf: root.appendingPathComponent(key), encoding: .utf8))
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }
    var now: Int { Int(value("now"))! }
    var thermal: ProcessInfo.ThermalState { ProcessInfo.ThermalState(rawValue: Int(value("thermal"))!)! }
    func power() -> PowerReading { PowerReading(source: PowerSource(rawValue: value("power"))!, charge: Int(value("charge"))) }
    func pmset(_ arguments: [String]) throws -> String {
        try execute(root.appendingPathComponent("bin/pmset").path, arguments)
    }
    func lidClosed() throws -> Bool {
        try execute(root.appendingPathComponent("bin/ioreg").path, []).contains("= Yes")
    }
}

@main struct Harness {
    static func main() throws {
        if CommandLine.arguments.contains("--check-menu") {
            var request = BatteryTimer()
            request.select(15)
            let first = request.id
            precondition(!request.repeats)
            precondition(request.selectedMinutes(session: -1, now: 100) == 15)
            precondition(request.selectedMinutes(session: 101, now: 100) == 15)
            precondition(request.selectedMinutes(session: 100, now: 100) == 0)
            precondition(request.selectedMinutes(session: nil, now: 100) == 0)
            request.mode = .every
            precondition(request.selectedMinutes(session: 0, now: 100) == 0)
            request.select(0)
            precondition(!request.repeats && request.minutes == 15)
            let saved = request.serialized(enabled: true)
            request = BatteryTimer(saved.split(whereSeparator: \.isWhitespace))
            precondition(request.mode == .idle && request.minutes == 15)
            request.select(request.minutes)
            precondition(request.id != first && request.mode == .once)
            precondition(BatteryTimer.nextRefresh(seconds: 900) == 60)
            precondition(BatteryTimer.nextRefresh(seconds: 841.25) == 1.25)
            precondition(BatteryTimer.nextRefresh(seconds: 0.5) == 0.5)
            return
        }
        let env = ProcessInfo.processInfo.environment
        let root = URL(fileURLWithPath: env["TEST_ROOT"]!)
        let monitor = Monitor(TestInputs(root: root), directory: root.appendingPathComponent("support"),
                              preference: root.appendingPathComponent("enabled"))
        for _ in 0..<Int(env["STOP_AFTER_TICKS"]!)! {
            let delay = monitor.update()
            try String(delay).write(to: root.appendingPathComponent("delay"), atomically: true, encoding: .utf8)
            _ = try execute(root.appendingPathComponent("bin/tick").path, [])
        }
    }
}
