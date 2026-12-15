import Foundation
import IOKit.ps

enum PowerSource: String {
    case ac = "AC Power"
    case battery = "Battery Power"
    case unknown = "Unknown"

    var description: String {
        switch self {
        case .ac: return "Connected to power"
        case .battery: return "On battery"
        case .unknown: return "Power source unavailable"
        }
    }
}

struct PowerReading {
    let source: PowerSource
    let charge: Int?

    static func current() -> PowerReading {
        guard let info = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
              let type = IOPSGetProvidingPowerSourceType(info)?.takeUnretainedValue() else {
            return PowerReading(source: .unknown, charge: nil)
        }
        let source = PowerSource(rawValue: type as String) ?? .unknown
        if source == .battery, let list = IOPSCopyPowerSourcesList(info)?.takeRetainedValue() as? [CFTypeRef] {
            for item in list {
                guard let data = IOPSGetPowerSourceDescription(info, item)?.takeUnretainedValue() as? [String: Any],
                      data[kIOPSTypeKey] as? String == kIOPSInternalBatteryType,
                      let current = data[kIOPSCurrentCapacityKey] as? Int,
                      let max = data[kIOPSMaxCapacityKey] as? Int, max > 0, current >= 0, current <= max else { continue }
                return PowerReading(source: source, charge: current * 100 / max)
            }
        }
        return PowerReading(source: source, charge: nil)
    }
}

// Both processes retain one observer for their lifetime. All callbacks run on main.
final class PowerEvents {
    private let change: () -> Void
    private var directory: DispatchSourceFileSystemObject?
    private var source: CFRunLoopSource?
    private var thermal: NSObjectProtocol?

    init(directory url: URL, change: @escaping () -> Void) {
        self.change = change
        let fd = open(url.path, O_EVTONLY | O_DIRECTORY | O_NOFOLLOW)
        if fd >= 0 {
            let watch = DispatchSource.makeFileSystemObjectSource(fileDescriptor: fd,
                eventMask: [.write, .rename, .delete], queue: .main)
            watch.setEventHandler(handler: change)
            watch.setCancelHandler { close(fd) }
            watch.resume()
            directory = watch
        }
        source = IOPSNotificationCreateRunLoopSource({ context in
            guard let context else { return }
            Unmanaged<PowerEvents>.fromOpaque(context).takeUnretainedValue().change()
        }, Unmanaged.passUnretained(self).toOpaque())?.takeRetainedValue()
        if let source { CFRunLoopAddSource(CFRunLoopGetMain(), source, .defaultMode) }
        thermal = NotificationCenter.default.addObserver(forName: ProcessInfo.thermalStateDidChangeNotification,
            object: nil, queue: .main) { _ in change() }
        _ = ProcessInfo.processInfo.thermalState
    }

    deinit {
        directory?.cancel()
        if let source { CFRunLoopSourceInvalidate(source) }
        if let thermal { NotificationCenter.default.removeObserver(thermal) }
    }
}
