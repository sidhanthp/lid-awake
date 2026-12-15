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
