import AppKit
import CoreGraphics
import Foundation
import MacToolsPluginKit

/// Where a mask page loads its content from.
enum WebMaskSourceKind: String, Codable, Sendable {
    case localFile
    case remoteURL
}

/// How the mask window is sized.
enum WebMaskSizeMode: String, Codable, Sendable {
    /// Measure the content with JavaScript and fit the window to it.
    case auto
    /// Use the user supplied width/height.
    case manual
}

/// Where the window is anchored inside the chosen display.
enum WebMaskPositionPreset: String, Codable, CaseIterable, Sendable {
    case topLeft
    case topCenter
    case topRight
    case center
    case bottomLeft
    case bottomCenter
    case bottomRight
    case custom

    /// Options are ordered for the settings picker; `custom` is intentionally
    /// hidden because it is only reachable by dragging the window.
    static var pickerCases: [WebMaskPositionPreset] {
        allCases.filter { $0 != .custom }
    }
}

/// A single configured mask page. Value type so the list can be diffed safely.
struct WebMaskPage: Identifiable, Equatable, Codable, Sendable {
    var id: UUID = UUID()
    var name: String = ""
    var isEnabled: Bool = true
    var sourceKind: WebMaskSourceKind = .localFile
    var localPath: String = ""
    var remoteURL: String = ""
    var sizeMode: WebMaskSizeMode = .auto
    var width: Double = 480
    var height: Double = 320
    /// Stable display identifier for the page (`CGDirectDisplayID` as text).
    /// Older configurations leave it empty; placement is then inferred from
    /// which display contains the offset and written back afterwards.
    var screenID: String? = nil
    var positionPreset: WebMaskPositionPreset = .topRight
    /// Window origin in screen coordinates (bottom-left). Picking a preset
    /// writes these once; afterwards the offsets are the source of truth, so
    /// dragging, nudging and resizing never snap back to the anchor.
    var offsetX: Double = 0
    var offsetY: Double = 0
    var opacity: Double = 1
    /// Whether the window accepts mouse input at all. A non-interactive mask is
    /// pure wallpaper; an interactive one can be dragged and its page edited.
    var isInteractive: Bool = false
    var refreshInterval: Double = 0
    var invertColors: Bool = false

    /// Smallest usable mask size. Kept in sync with the page view builder so
    /// every stored size is renderable after reload or relaunch.
    static let minimumSize: Double = 60
    /// Largest mask size. Matches the geometry clamp so a stored value is always
    /// renderable.
    static let maximumSize: Double = 4096

    var displayTitle: String {
        name.isEmpty ? localPath : name
    }

    /// The URL that should actually be loaded, or nil when the configuration is
    /// incomplete. Kept as a pure function so the UI and the loader agree.
    var resolvedURL: URL? {
        switch sourceKind {
        case .localFile:
            guard !localPath.isEmpty else { return nil }
            let url = URL(fileURLWithPath: localPath)
            let ext = url.pathExtension.lowercased()
            // The mask is for local HTML documents only; this keeps a config
            // that was edited by hand from handing a directory to another file type.
            guard ext == "html" || ext == "htm" else { return nil }
            return url
        case .remoteURL:
            return WebMaskURLPolicy.allowedRemoteURL(from: remoteURL)
        }
    }
}

/// Global plugin configuration, persisted as a single JSON blob.
struct WebMaskConfiguration: Equatable, Codable, Sendable {
    static let maximumPageCount = 15

    var isEnabled: Bool = true
    var pages: [WebMaskPage] = []
    /// Seconds before a globally hidden state restores itself. `-1` means never.
    var recoveryInterval: Double = 60
    var showCountdown: Bool = true
    var suspendOnBattery: Bool = true
    var powerSavingMode: Bool = false

    init(
        isEnabled: Bool = false,
        pages: [WebMaskPage] = [],
        recoveryInterval: Double = 60,
        showCountdown: Bool = true,
        suspendOnBattery: Bool = true,
        powerSavingMode: Bool = false
    ) {
        self.isEnabled = isEnabled
        self.pages = pages
        self.recoveryInterval = recoveryInterval
        self.showCountdown = showCountdown
        self.suspendOnBattery = suspendOnBattery
        self.powerSavingMode = powerSavingMode
        normalize()
    }

    static let recoveryIntervals: [(id: String, seconds: Double)] = [
        ("immediate", 0),
        ("10s", 10),
        ("30s", 30),
        ("1m", 60),
        ("5m", 300),
        ("10m", 600),
        ("15m", 900),
        ("30m", 1800),
        ("never", -1),
    ]

    /// Decodes configuration, falling back to defaults on any corruption so a
    /// bad blob can never take the host down.
    static func decode(from data: Data?) -> WebMaskConfiguration {
        guard let data, !data.isEmpty else { return WebMaskConfiguration() }
        guard let decoded = try? JSONDecoder().decode(WebMaskConfiguration.self, from: data) else {
            return WebMaskConfiguration()
        }
        var configuration = decoded
        configuration.normalize()
        return configuration
    }

    /// Clamps values into their valid ranges and drops pages past the limit.
    mutating func normalize() {
        pages = Array(pages.prefix(Self.maximumPageCount))
        if !pages.isEmpty {
            // Keep the page list dense so ordering stays predictable.
            pages = pages.map { page in
                var page = page
                page.width = min(max(page.width, WebMaskPage.minimumSize), WebMaskPage.maximumSize)
                page.height = min(max(page.height, WebMaskPage.minimumSize), WebMaskPage.maximumSize)
                page.opacity = min(max(page.opacity, 0.05), 1)
                page.refreshInterval = max(page.refreshInterval, 0)
                return page
            }
        }
        if recoveryInterval < -1 {
            recoveryInterval = -1
        }
    }

    var enabledPages: [WebMaskPage] {
        pages.filter(\.isEnabled)
    }

}

/// A page rendered as a row in the panel.
struct WebMaskPanelPageEntry: Identifiable, Equatable {
    let id: UUID
    let title: String
    let sourceKind: WebMaskSourceKind
    let isOn: Bool
    let isVisible: Bool
}

enum WebMaskSnapshot: Equatable {
    struct State: Equatable {
        var isEnabled: Bool
        var pageCount: Int
        var visibleCount: Int
        var isHidden: Bool
        var recoveryRemaining: TimeInterval?
    }

    case idle(state: State)
    case limitReached(state: State)
}

/// Pure geometry helper so window placement can be unit tested without AppKit
/// windows. All math runs in Cocoa screen coordinates (origin bottom-left).
///
/// Position model
/// --------------
/// `offsetX`/`offsetY` are the window's **bottom-left origin in screen space**
/// and are the single source of truth. `positionPreset` is only a shortcut that
/// writes those offsets when the user picks an anchor; after that the offsets
/// win. This keeps dragging, nudging and resizing from fighting the preset:
///
/// * picking "top right" writes the top-right origin into the offsets,
/// * dragging writes the dragged origin into the offsets,
/// * changing the size leaves the origin alone (the top-left corner stays put),
/// * changing opacity touches nothing positional.
///
/// Offsets are clamped so the window stays inside the screen, which is why the
/// sliders can expose a plain `0...screenWidth` / `0...screenHeight` range
/// instead of a symmetric range whose negative half never worked.
enum WebMaskGeometry {
    struct Placement: Equatable {
        var frame: CGRect
        var isClamped: Bool
    }

    /// Resolves a page's target frame inside `screenFrame`.
    static func frame(
        for page: WebMaskPage,
        in screenFrame: CGRect,
        contentSize: CGSize?
    ) -> Placement {
        let resolved = resolvedSize(for: page, in: screenFrame, contentSize: contentSize)
        let requested = CGPoint(x: CGFloat(page.offsetX), y: CGFloat(page.offsetY))
        let clamped = clampInside(origin: requested, size: resolved, in: screenFrame)
        return Placement(
            frame: CGRect(origin: clamped, size: resolved),
            isClamped: clamped != requested
        )
    }

    /// The window size for a page, narrowed to fit the screen.
    static func resolvedSize(
        for page: WebMaskPage,
        in screenFrame: CGRect,
        contentSize: CGSize?
    ) -> CGSize {
        let width: CGFloat
        let height: CGFloat
        switch page.sizeMode {
        case .manual:
            width = CGFloat(page.width)
            height = CGFloat(page.height)
        case .auto:
            if let contentSize, contentSize.width > 0, contentSize.height > 0 {
                width = contentSize.width
                height = contentSize.height
            } else {
                width = CGFloat(page.width)
                height = CGFloat(page.height)
            }
        }

        return CGSize(
            width: min(
                max(width, WebMaskPage.minimumSize),
                max(screenFrame.width, WebMaskPage.minimumSize)
            ),
            height: min(
                max(height, WebMaskPage.minimumSize),
                max(screenFrame.height, WebMaskPage.minimumSize)
            )
        )
    }

    /// The origin a preset anchors to, in screen coordinates (bottom-left).
    static func anchorOffset(
        for preset: WebMaskPositionPreset,
        in screenFrame: CGRect,
        size: CGSize
    ) -> CGPoint {
        let horizontal: CGFloat
        switch preset {
        case .topLeft, .bottomLeft, .custom:
            horizontal = screenFrame.minX
        case .topCenter, .center, .bottomCenter:
            horizontal = screenFrame.midX - size.width / 2
        case .topRight, .bottomRight:
            horizontal = screenFrame.maxX - size.width
        }

        let vertical: CGFloat
        switch preset {
        case .bottomLeft, .bottomCenter, .bottomRight, .custom:
            vertical = screenFrame.minY
        case .topLeft, .topCenter, .topRight:
            vertical = screenFrame.maxY - size.height
        case .center:
            vertical = screenFrame.midY - size.height / 2
        }

        return CGPoint(x: horizontal, y: vertical)
    }

    /// Keeps the whole window inside the screen.
    ///
    /// A window larger than the screen is pinned to the screen's origin rather
    /// than pushed to a negative one, which is what made oversized masks look
    /// like they had vanished.
    static func clampInside(origin: CGPoint, size: CGSize, in screenFrame: CGRect) -> CGPoint {
        let maxX = max(screenFrame.maxX - size.width, screenFrame.minX)
        let maxY = max(screenFrame.maxY - size.height, screenFrame.minY)
        return CGPoint(
            x: min(max(origin.x, screenFrame.minX), maxX),
            y: min(max(origin.y, screenFrame.minY), maxY)
        )
    }
}

enum WebMaskErrorCode: String, Sendable {
    case invalidConfiguration = "invalidConfiguration"
    case windowCreationFailed = "windowCreationFailed"
    case contentUnavailable = "contentUnavailable"
    case processTerminated = "processTerminated"
}
