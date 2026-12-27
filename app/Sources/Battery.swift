// SPDX-License-Identifier: GPL-2.0-only
import Foundation
import IOKit.ps

/// This Mac's battery and charger, which the Zune shows as its own.
/// A Mac without a battery gives 100 percent.  The Zune switches itself off at about
/// 5 percent, so it is never shown less than `lowest`.
final class Battery {
    struct State: Equatable {
        var percent = 100
        /// The Mac runs on its charger.
        var charger = true
    }

    /// Called on the main thread when the battery or the charger changes.
    var onChange: ((State) -> Void)?
    private static let lowest = 8
    private(set) var state = Battery.read()
    private var source: CFRunLoopSource?

    init() {
        let this = Unmanaged.passUnretained(self).toOpaque()
        source = IOPSNotificationCreateRunLoopSource({ this in
            guard let this else { return }
            Unmanaged<Battery>.fromOpaque(this).takeUnretainedValue().update()
        }, this)?.takeRetainedValue()
        if let source { CFRunLoopAddSource(CFRunLoopGetMain(), source, .defaultMode) }
    }

    deinit {
        if let source { CFRunLoopSourceInvalidate(source) }
    }

    private func update() {
        let now = Battery.read()
        guard now != state else { return }
        state = now
        onChange?(now)
    }

    private static func read() -> State {
        let info = IOPSCopyPowerSourcesInfo().takeRetainedValue()
        for source in IOPSCopyPowerSourcesList(info).takeRetainedValue() as [CFTypeRef] {
            guard let about = IOPSGetPowerSourceDescription(info, source)?.takeUnretainedValue() as? [String: Any],
                  about[kIOPSTypeKey] as? String == kIOPSInternalBatteryType,
                  about[kIOPSIsPresentKey] as? Bool ?? true,
                  let charge = about[kIOPSCurrentCapacityKey] as? Int,
                  let full = about[kIOPSMaxCapacityKey] as? Int, full > 0 else { continue }
            return State(percent: min(max(charge * 100 / full, lowest), 100),
                         charger: about[kIOPSPowerSourceStateKey] as? String == kIOPSACPowerValue)
        }
        return State()
    }
}
