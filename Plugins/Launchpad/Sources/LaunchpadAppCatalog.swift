import AppKit
import Combine

/// Owns the app list + bounded downsampled icon cache for the launcher UI.
///
/// - `reload()` runs the (pure, off-main) scan and publishes the result, guarded by a
///   generation token so a slow earlier scan can't overwrite a newer one (Codex #9),
///   then prewarms downsampled icons off `@MainActor`.
/// - `icon(for:)` is a synchronous, cached lookup capped at `maximumIconPixelSize`
///   with a bounded `totalCostLimit`; decoded icons are evicted after the overlay closes.
@MainActor
final class LaunchpadAppCatalog: ObservableObject {
    nonisolated static let maximumIconPixelSize = 256
    static let iconCacheCostLimit = 64 * 1_024 * 1_024
    static let idleIconEvictionDelay: Duration = .seconds(60)

    @Published private(set) var apps: [LaunchpadAppItem] = []
    @Published private(set) var isLoading = false

    var onAppsDidReload: (() -> Void)?
    private let iconCache = NSCache<NSString, NSImage>()
    private var reloadGeneration = 0
    private var iconPrewarmTask: Task<Void, Never>?
    private var iconEvictionTask: Task<Void, Never>?

    init() {
        iconCache.countLimit = 512
        iconCache.totalCostLimit = Self.iconCacheCostLimit
    }

    /// Rescans installed apps. Call right before showing the launcher.
    func reload(prewarmIcons: Bool = true) {
        reloadGeneration &+= 1
        let generation = reloadGeneration
        isLoading = true
        Task { [weak self] in
            let scanned = await Task.detached(priority: .userInitiated) {
                LaunchpadAppScanner.scan()
            }.value
            guard let self, generation == self.reloadGeneration else { return } // stale scan → drop
            self.apps = scanned
            self.isLoading = false
            self.onAppsDidReload?()
            if prewarmIcons {
                self.prewarmIcons(for: scanned, generation: generation)
            }
        }
    }

    func icon(for app: LaunchpadAppItem) -> NSImage {
        let key = app.id as NSString
        if let cached = iconCache.object(forKey: key) {
            return cached
        }
        let image = Self.downsample(NSWorkspace.shared.icon(forFile: app.url.path))
        iconCache.setObject(image, forKey: key, cost: Self.iconCost(for: image))
        return image
    }

    func cachedIcon(for id: String) -> NSImage? {
        iconCache.object(forKey: id as NSString)
    }

    func cancelPendingIconEviction() {
        iconEvictionTask?.cancel()
        iconEvictionTask = nil
    }

    func scheduleIconEviction() {
        cancelPendingIconEviction()
        iconEvictionTask = Task { [weak self] in
            guard (try? await Task.sleep(for: Self.idleIconEvictionDelay)) != nil else { return }
            self?.evictIcons()
        }
    }

    func evictIcons() {
        cancelPendingIconEviction()
        iconPrewarmTask?.cancel()
        iconPrewarmTask = nil
        iconCache.removeAllObjects()
    }

    private func prewarmIcons(for apps: [LaunchpadAppItem], generation: Int) {
        iconPrewarmTask?.cancel()
        iconPrewarmTask = Task(priority: .utility) { [weak self] in
            let icons = await Self.loadDownsampledIcons(for: apps)
            guard let self, !Task.isCancelled, generation == self.reloadGeneration else { return }
            for (id, icon, cost) in icons {
                self.iconCache.setObject(icon, forKey: id as NSString, cost: cost)
            }
        }
    }

    nonisolated private static func loadDownsampledIcons(
        for apps: [LaunchpadAppItem]
    ) async -> [(String, NSImage, Int)] {
        var loaded: [(String, NSImage, Int)] = []
        loaded.reserveCapacity(apps.count)
        for app in apps {
            guard !Task.isCancelled else { return loaded }
            let icon = downsample(NSWorkspace.shared.icon(forFile: app.url.path))
            loaded.append((app.id, icon, iconCost(for: icon)))
        }
        return loaded
    }

    nonisolated static func downsample(_ image: NSImage, maxPixelSize: Int = maximumIconPixelSize) -> NSImage {
        var proposedRect = NSRect(x: 0, y: 0, width: maxPixelSize, height: maxPixelSize)
        guard let cgImage = image.cgImage(forProposedRect: &proposedRect, context: nil, hints: nil),
              cgImage.width > 0, cgImage.height > 0 else {
            return image
        }
        let scale = min(1, Double(maxPixelSize) / Double(max(cgImage.width, cgImage.height)))
        if scale >= 1 {
            guard image.representations.count > 1 else { return image }
            let rep = NSBitmapImageRep(cgImage: cgImage)
            let size = NSSize(width: cgImage.width, height: cgImage.height)
            rep.size = size
            let single = NSImage(size: size)
            single.addRepresentation(rep)
            return single
        }
        let width = max(1, Int((Double(cgImage.width) * scale).rounded()))
        let height = max(1, Int((Double(cgImage.height) * scale).rounded()))
        guard let colorSpace = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(
                  data: nil,
                  width: width,
                  height: height,
                  bitsPerComponent: 8,
                  bytesPerRow: 0,
                  space: colorSpace,
                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
              ) else {
            return image
        }
        context.interpolationQuality = .high
        context.draw(cgImage, in: CGRect(x: 0, y: 0, width: width, height: height))
        guard let scaled = context.makeImage() else { return image }
        // Attach the scaled bitmap directly so pixel dimensions stay capped at
        // maxPixelSize regardless of Retina backing scale factor (NSImage(cgImage:size:)
        // reports pixelsWide/pixelsHigh scaled by display factor).
        let rep = NSBitmapImageRep(cgImage: scaled)
        let size = NSSize(width: width, height: height)
        rep.size = size
        let downsampled = NSImage(size: size)
        downsampled.addRepresentation(rep)
        return downsampled
    }

    private nonisolated static func iconCost(for image: NSImage) -> Int {
        let totalPixels = image.representations.reduce(0) { partial, rep in
            guard rep.pixelsWide > 0, rep.pixelsHigh > 0 else { return partial }
            return partial + rep.pixelsWide * rep.pixelsHigh
        }
        if totalPixels > 0 {
            return totalPixels * 4
        }
        return max(1, Int(image.size.width * image.size.height) * 4)
    }
}
