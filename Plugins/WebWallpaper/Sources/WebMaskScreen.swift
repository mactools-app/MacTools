import AppKit
import Foundation
import IOKit.ps

/// A display the masks can live on, described without AppKit so placement
/// rules can be unit tested.
struct WebMaskDisplay: Equatable {
    /// Stable hardware identifier (`CGDirectDisplayID` as text).
    let id: String
    let frame: CGRect
}

/// Supplies the displays the mask can be placed on.
@MainActor
protocol WebMaskScreenProviding: AnyObject {
    func currentScreenFrame(for configuration: WebMaskConfiguration) -> CGRect
    func displays() -> [WebMaskDisplay]
}

@MainActor
final class WebMaskScreenProvider: WebMaskScreenProviding {
    /// The full display frame, not `visibleFrame`.
    ///
    /// `visibleFrame` starts above the Dock and ends below the menu bar, so with
    /// a visible Dock the mask's origin sat at `(0, dockHeight)` instead of the
    /// screen's real bottom-left corner, and the topmost position stopped short
    /// of the top edge. A mask is desktop wallpaper: it may run edge to edge.
    func currentScreenFrame(for configuration: WebMaskConfiguration) -> CGRect {
        displays().first?.frame
            ?? NSScreen.main?.frame
            ?? .zero
    }

    func displays() -> [WebMaskDisplay] {
        NSScreen.screens.map { screen in
            WebMaskDisplay(
                id: screen.maskDisplayID.map(String.init) ?? UUID().uuidString,
                frame: screen.frame
            )
        }
    }
}

extension NSScreen {
    /// Stable hardware identifier for this display.
    var maskDisplayID: CGDirectDisplayID? {
        guard let number = deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber
        else { return nil }
        return number.uint32Value
    }
}

/// Pure placement rules for one page.
///
/// Kept free of AppKit so the geometry contract can be asserted directly.
enum WebMaskPlacement {
    enum HostKind: Equatable {
        /// Non-interactive pages live in the click-through container.
        case passiveContainer
        /// Interactive pages get a window sized exactly like the page.
        case interactiveWindow
    }

    /// Which surface hosts a page.
    static func hostKind(for page: WebMaskPage) -> HostKind {
        page.isInteractive ? .interactiveWindow : .passiveContainer
    }

    /// The display a page belongs to: its remembered one when still attached,
    /// otherwise whichever display contains its origin, otherwise the first.
    static func display(for page: WebMaskPage, in displays: [WebMaskDisplay]) -> WebMaskDisplay? {
        guard !displays.isEmpty else { return nil }
        if let screenID = page.screenID,
           let match = displays.first(where: { $0.id == screenID }) {
            return match
        }
        let origin = CGPoint(x: CGFloat(page.offsetX), y: CGFloat(page.offsetY))
        return displays.first(where: { $0.frame.contains(origin) }) ?? displays[0]
    }

    /// Where the page sits inside a display, clamped inside it.
    static func origin(
        for page: WebMaskPage,
        display: WebMaskDisplay,
        size: CGSize
    ) -> (origin: CGPoint, isClamped: Bool) {
        let requested = CGPoint(x: CGFloat(page.offsetX), y: CGFloat(page.offsetY))
        let clamped = WebMaskGeometry.clampInside(
            origin: requested,
            size: size,
            in: display.frame
        )
        return (clamped, clamped != requested)
    }
}

/// Reports whether the machine is currently running on battery power.
@MainActor
protocol WebMaskBatteryMonitoring: AnyObject {
    var isOnBattery: Bool { get }
}

@MainActor
final class WebMaskBatteryMonitor: WebMaskBatteryMonitoring {
    var isOnBattery: Bool {
        guard let info = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
              let list = IOPSCopyPowerSourcesList(info)?.takeRetainedValue() as? [Any],
              let first = list.first,
              let description = IOPSGetPowerSourceDescription(info, first as CFTypeRef)?
                  .takeUnretainedValue() as? [String: Any],
              let powerSource = description[kIOPSPowerSourceStateKey as String] as? String
        else { return false }
        return powerSource == kIOPSBatteryPowerValue
    }
}
