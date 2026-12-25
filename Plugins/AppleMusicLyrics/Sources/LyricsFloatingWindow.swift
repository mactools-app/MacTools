import AppKit
import Foundation

/// Configurable appearance for the floating lyrics window.
struct LyricsAppearance: Equatable {
    var fontSize: Double
    var backgroundOpacity: Double
    var textOpacity: Double
    var cornerRadius: Double
    var showsNextLine: Bool
    var textColor: LyricsTextColorOption
    var allowsDragging: Bool
    var karaokeEnabled: Bool

    static let `default` = LyricsAppearance(
        fontSize: 24,
        backgroundOpacity: 0.65,
        textOpacity: 1.0,
        cornerRadius: 16,
        showsNextLine: true,
        textColor: .system,
        allowsDragging: false,
        karaokeEnabled: true
    )
}

enum LyricsTextColorOption: String, CaseIterable, Sendable {
    case system
    case white
    case black

    /// Base color for supporting labels. The frosted-glass background uses the
    /// `.hudWindow` material, which is always dark, so light text is preferred
    /// for the `system` and `white` options.
    var color: NSColor {
        switch self {
        case .system, .white:
            return .white
        case .black:
            return .black
        }
    }

    /// Color for words already sung. Uses the full text color.
    var sungColor: NSColor {
        switch self {
        case .system, .white:
            return .white
        case .black:
            return .black
        }
    }

    /// Color for words not yet sung. Uses a strongly dimmed variant so the
    /// karaoke progress is unmistakable while keeping text faintly legible.
    var upcomingColor: NSColor {
        switch self {
        case .system, .white:
            return .white.withAlphaComponent(0.18)
        case .black:
            return .black.withAlphaComponent(0.18)
        }
    }

    /// Color for already-sung words, scaled by the configured text opacity.
    /// The opacity multiplies the base color so lowering `textOpacity` dims
    /// both sung and upcoming text proportionally while keeping the karaoke
    /// contrast intact.
    func sungColor(opacity: Double) -> NSColor {
        sungColor.withAlphaComponent(opacity)
    }

    /// Color for not-yet-sung words, scaled by the configured text opacity.
    /// The `0.18` base alpha is multiplied by `opacity` (rather than replaced)
    /// so upcoming text stays visibly dimmer than sung text at every setting.
    func upcomingColor(opacity: Double) -> NSColor {
        let dimmed = upcomingColor
        return dimmed.withAlphaComponent(dimmed.alphaComponent * opacity)
    }
}

/// A borderless floating panel that shows Apple Music lyrics in the top-right
/// corner of the screen with a frosted-glass background.
@MainActor
final class LyricsFloatingWindow: NSPanel {
    private let currentLineLabel = NSTextField(labelWithString: "")
    private let nextLineLabel = NSTextField(labelWithString: "")
    private let trackLabel = NSTextField(labelWithString: "")
    private let artistLabel = NSTextField(labelWithString: "")
    private let effectView = NSVisualEffectView()
    private let containerView = NSView()

    private var lyricsAppearance: LyricsAppearance
    private var lyrics: LyricsDocument = .empty
    private var track: TrackInfo?
    private var lastPosition: TimeInterval = 0
    private var lastLineIndex: Int?
    private var isDragging = false
    private var lastDragScreenPoint: NSPoint?
    private var dragView: DragHandlingView?

    /// Called when the user finishes dragging the window to a new location.
    var onPositionChange: ((NSPoint) -> Void)?

    init(appearance: LyricsAppearance) {
        self.lyricsAppearance = appearance

        super.init(
            contentRect: NSRect(x: 0, y: 0, width: 420, height: 140),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )

        configurePanel()
        configureContent()
        positionAtTopRight()
        applyAppearance()
    }

    // MARK: - Panel configuration

    private func configurePanel() {
        isFloatingPanel = true
        level = .floating
        backgroundColor = .clear
        isOpaque = false
        hasShadow = true
        ignoresMouseEvents = !lyricsAppearance.allowsDragging
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        animationBehavior = .utilityWindow
        isReleasedWhenClosed = false
    }

    private func configureContent() {
        // Frosted glass background
        effectView.material = .hudWindow
        effectView.blendingMode = .behindWindow
        effectView.state = .active
        effectView.translatesAutoresizingMaskIntoConstraints = false

        // Content container with rounded clipping. It is a sibling of the
        // frosted-glass `effectView` (not a subview) so `backgroundOpacity`
        // dims only the glass and never the labels; text opacity is applied
        // independently through the label colors.
        containerView.translatesAutoresizingMaskIntoConstraints = false
        containerView.wantsLayer = true

        // Track/artist header
        trackLabel.font = .systemFont(ofSize: 12, weight: .semibold)
        trackLabel.textColor = NSColor.secondaryLabelColor
        trackLabel.lineBreakMode = .byTruncatingTail
        trackLabel.maximumNumberOfLines = 1
        trackLabel.translatesAutoresizingMaskIntoConstraints = false

        artistLabel.font = .systemFont(ofSize: 11, weight: .regular)
        artistLabel.textColor = NSColor.tertiaryLabelColor
        artistLabel.lineBreakMode = .byTruncatingTail
        artistLabel.maximumNumberOfLines = 1
        artistLabel.translatesAutoresizingMaskIntoConstraints = false

        // Current lyric line (prominent)
        currentLineLabel.font = .systemFont(ofSize: 24, weight: .semibold)
        currentLineLabel.textColor = .labelColor
        currentLineLabel.alignment = .center
        currentLineLabel.lineBreakMode = .byWordWrapping
        currentLineLabel.maximumNumberOfLines = 2
        currentLineLabel.translatesAutoresizingMaskIntoConstraints = false

        // Next lyric line (secondary)
        nextLineLabel.font = .systemFont(ofSize: 14, weight: .regular)
        nextLineLabel.textColor = NSColor.labelColor.withAlphaComponent(0.55)
        nextLineLabel.alignment = .center
        nextLineLabel.lineBreakMode = .byTruncatingTail
        nextLineLabel.maximumNumberOfLines = 1
        nextLineLabel.translatesAutoresizingMaskIntoConstraints = false

        let contentStack = NSStackView(views: [trackLabel, artistLabel])
        contentStack.orientation = .vertical
        contentStack.alignment = .centerX
        contentStack.spacing = 1
        contentStack.translatesAutoresizingMaskIntoConstraints = false

        containerView.addSubview(contentStack)
        containerView.addSubview(currentLineLabel)
        containerView.addSubview(nextLineLabel)

        let contentView = NSView()
        // The glass is the background layer; the label container sits above it
        // as a sibling so background opacity never dims the text.
        contentView.addSubview(effectView)
        contentView.addSubview(containerView)

        // Transparent drag overlay: intercepts mouse events only when dragging
        // is enabled so the user can reposition the window freely.
        let dragView = DragHandlingView()
        dragView.isEnabled = lyricsAppearance.allowsDragging
        dragView.onMouseDown = { [weak self] in
            self?.lastDragScreenPoint = NSEvent.mouseLocation
            self?.isDragging = true
        }
        dragView.onMouseDragged = { [weak self] delta in
            guard let self else { return }
            self.setFrameOrigin(NSPoint(
                x: self.frame.origin.x + delta.x,
                y: self.frame.origin.y + delta.y
            ))
        }
        dragView.onMouseUp = { [weak self] in
            guard let self else { return }
            self.isDragging = false
            self.lastDragScreenPoint = nil
            self.onPositionChange?(self.frame.origin)
        }
        dragView.translatesAutoresizingMaskIntoConstraints = false
        contentView.addSubview(dragView)
        self.dragView = dragView

        self.contentView = contentView

        NSLayoutConstraint.activate([
            effectView.leadingAnchor.constraint(equalTo: contentView.leadingAnchor),
            effectView.trailingAnchor.constraint(equalTo: contentView.trailingAnchor),
            effectView.topAnchor.constraint(equalTo: contentView.topAnchor),
            effectView.bottomAnchor.constraint(equalTo: contentView.bottomAnchor),

            dragView.leadingAnchor.constraint(equalTo: contentView.leadingAnchor),
            dragView.trailingAnchor.constraint(equalTo: contentView.trailingAnchor),
            dragView.topAnchor.constraint(equalTo: contentView.topAnchor),
            dragView.bottomAnchor.constraint(equalTo: contentView.bottomAnchor),

            containerView.leadingAnchor.constraint(equalTo: contentView.leadingAnchor),
            containerView.trailingAnchor.constraint(equalTo: contentView.trailingAnchor),
            containerView.topAnchor.constraint(equalTo: contentView.topAnchor),
            containerView.bottomAnchor.constraint(equalTo: contentView.bottomAnchor),

            contentStack.topAnchor.constraint(equalTo: containerView.topAnchor, constant: 12),
            contentStack.leadingAnchor.constraint(equalTo: containerView.leadingAnchor, constant: 16),
            contentStack.trailingAnchor.constraint(equalTo: containerView.trailingAnchor, constant: -16),

            currentLineLabel.topAnchor.constraint(equalTo: contentStack.bottomAnchor, constant: 10),
            currentLineLabel.leadingAnchor.constraint(equalTo: containerView.leadingAnchor, constant: 16),
            currentLineLabel.trailingAnchor.constraint(equalTo: containerView.trailingAnchor, constant: -16),

            nextLineLabel.topAnchor.constraint(equalTo: currentLineLabel.bottomAnchor, constant: 6),
            nextLineLabel.leadingAnchor.constraint(equalTo: containerView.leadingAnchor, constant: 16),
            nextLineLabel.trailingAnchor.constraint(equalTo: containerView.trailingAnchor, constant: -16),
            nextLineLabel.bottomAnchor.constraint(equalTo: containerView.bottomAnchor, constant: -12),
        ])

        currentLineLabel.setContentHuggingPriority(.defaultLow, for: .vertical)
        currentLineLabel.setContentCompressionResistancePriority(.defaultLow, for: .vertical)
        nextLineLabel.setContentCompressionResistancePriority(.defaultHigh, for: .vertical)
    }

    // MARK: - Positioning

    private func positionAtTopRight() {
        guard let screen = NSScreen.main ?? NSScreen.screens.first else { return }
        let margin: CGFloat = 12
        let visibleFrame = screen.visibleFrame
        let windowWidth = frame.width
        setFrameTopLeftPoint(
            NSPoint(
                x: visibleFrame.maxX - windowWidth - margin,
                y: visibleFrame.maxY - margin
            )
        )
    }

    /// Restores a previously saved origin, falling back to the top-right
    /// default when no saved position is available.
    func restorePosition(_ point: NSPoint?) {
        guard let point else {
            positionAtTopRight()
            return
        }
        setFrameOrigin(point)
    }

    func setAllowsDragging(_ allows: Bool) {
        guard lyricsAppearance.allowsDragging != allows else { return }
        lyricsAppearance.allowsDragging = allows
        ignoresMouseEvents = !allows
        dragView?.isEnabled = allows
        if !allows {
            isDragging = false
        }
    }

    // MARK: - Mouse dragging

    // Dragging is handled by `DragHandlingView` in the content view, which
    // intercepts mouse events only when `allowsDragging` is enabled.

    // MARK: - Public API

    func update(track: TrackInfo, lyrics: LyricsDocument, position: TimeInterval) {
        self.track = track
        self.lyrics = lyrics
        self.lastPosition = position

        trackLabel.stringValue = track.title
        artistLabel.stringValue = track.artist

        let activeIndex = lyrics.lineIndex(at: position, hint: lastLineIndex)
        lastLineIndex = activeIndex

        if let activeIndex {
            let line = lyrics.lines[activeIndex]
            let rendered = KaraokeRenderer.attributed(
                line: line,
                position: position,
                font: currentLineLabel.font ?? .systemFont(ofSize: lyricsAppearance.fontSize, weight: .semibold),
                sungColor: lyricsAppearance.textColor.sungColor(opacity: lyricsAppearance.textOpacity),
                upcomingColor: lyricsAppearance.textColor.upcomingColor(opacity: lyricsAppearance.textOpacity),
                karaokeEnabled: lyricsAppearance.karaokeEnabled
            )
            if let translation = line.translation, !translation.isEmpty {
                let translated = NSAttributedString(
                    string: "\n" + translation,
                    attributes: [
                        .font: NSFont.systemFont(
                            ofSize: max(11, lyricsAppearance.fontSize * 0.55),
                            weight: .regular
                        ),
                        .foregroundColor: lyricsAppearance.textColor.upcomingColor(
                            opacity: lyricsAppearance.textOpacity * 0.8
                        ),
                        .paragraphStyle: KaraokeRenderer.makeCenteredParagraphStyle()
                    ]
                )
                let mutable = NSMutableAttributedString(attributedString: rendered)
                mutable.append(translated)
                currentLineLabel.attributedStringValue = mutable
            } else {
                currentLineLabel.attributedStringValue = rendered
            }
        } else {
            currentLineLabel.stringValue = "♪"
        }

        if lyricsAppearance.showsNextLine,
           let activeIndex,
           activeIndex + 1 < lyrics.lines.count {
            let next = lyrics.lines[activeIndex + 1]
            nextLineLabel.stringValue = next.text
            nextLineLabel.isHidden = false
        } else {
            nextLineLabel.isHidden = true
        }

        nextLineLabel.textColor = lyricsAppearance.textColor.color
            .withAlphaComponent(lyricsAppearance.textOpacity * 0.55)
        trackLabel.textColor = lyricsAppearance.textColor.color
            .withAlphaComponent(lyricsAppearance.textOpacity * 0.55)
        artistLabel.textColor = lyricsAppearance.textColor.color
            .withAlphaComponent(lyricsAppearance.textOpacity * 0.4)
    }

    func showLyrics() {
        orderFrontRegardless()
    }

    func hideLyrics() {
        orderOut(nil)
    }

    func setAppearance(_ appearance: LyricsAppearance) {
        let draggingChanged = lyricsAppearance.allowsDragging != appearance.allowsDragging
        self.lyricsAppearance = appearance
        applyAppearance()
        if draggingChanged {
            ignoresMouseEvents = !appearance.allowsDragging
            dragView?.isEnabled = appearance.allowsDragging
            if !appearance.allowsDragging {
                isDragging = false
            }
        }
        if let track, !lyrics.lines.isEmpty {
            update(track: track, lyrics: lyrics, position: lastPosition)
        }
    }

    // MARK: - Appearance

    private func applyAppearance() {
        currentLineLabel.font = .systemFont(ofSize: lyricsAppearance.fontSize, weight: .semibold)
        nextLineLabel.font = .systemFont(ofSize: max(11, lyricsAppearance.fontSize * 0.6), weight: .regular)

        let radius = lyricsAppearance.cornerRadius
        effectView.maskImage = Self.roundedMaskImage(
            size: NSSize(width: 420, height: 140),
            cornerRadius: radius
        )
        effectView.alphaValue = lyricsAppearance.backgroundOpacity
        containerView.layer?.cornerRadius = radius
        containerView.layer?.masksToBounds = true
    }

    private static func roundedMaskImage(size: NSSize, cornerRadius: CGFloat) -> NSImage {
        let image = NSImage(size: size, flipped: false) { _ in
            NSColor.black.setFill()
            NSBezierPath(
                roundedRect: NSRect(origin: .zero, size: size),
                xRadius: cornerRadius,
                yRadius: cornerRadius
            ).fill()
            return true
        }
        image.capInsets = NSEdgeInsets(
            top: cornerRadius, left: cornerRadius,
            bottom: cornerRadius, right: cornerRadius
        )
        image.resizingMode = .stretch
        return image
    }
}

/// Builds an attributed string for karaoke-style word highlighting. Words that
/// have already been sung use `sungColor`; upcoming words use `upcomingColor`.
/// While a word is being sung, its characters transition progressively so the
/// current position is clearly visible.
enum KaraokeRenderer {
    static func makeCenteredParagraphStyle() -> NSParagraphStyle {
        let paragraph = NSMutableParagraphStyle()
        paragraph.alignment = .center
        paragraph.lineBreakMode = .byWordWrapping
        paragraph.lineSpacing = 2
        return paragraph
    }

    static func attributed(
        line: LyricLine,
        position: TimeInterval,
        font: NSFont,
        sungColor: NSColor,
        upcomingColor: NSColor,
        karaokeEnabled: Bool = true
    ) -> NSAttributedString {
        let paragraph = makeCenteredParagraphStyle()
        let sungAttrs: [NSAttributedString.Key: Any] = [
            .font: font,
            .paragraphStyle: paragraph,
            .foregroundColor: sungColor
        ]

        // When karaoke highlighting is disabled, the whole line uses the sung
        // color and no sung/upcoming distinction is painted. The per-line and
        // per-word timings in Apple Music's TTML are approximate, so this lets
        // users opt out of the progressive coloring when it does not line up.
        guard karaokeEnabled else {
            return NSAttributedString(string: line.text, attributes: sungAttrs)
        }

        let upcomingAttrs: [NSAttributedString.Key: Any] = [
            .font: font,
            .paragraphStyle: paragraph,
            .foregroundColor: upcomingColor
        ]

        // No per-word timings: fall back to whole-line coloring. If the line
        // has an end time, paint a left-to-right gradient based on playback
        // progress so karaoke progress is still visible.
        guard !line.words.isEmpty else {
            let end = line.end
            if let end, end > line.time {
                let progress = min(1, max(0, (position - line.time) / (end - line.time)))
                if progress <= 0 {
                    return NSAttributedString(string: line.text, attributes: upcomingAttrs)
                } else if progress >= 1 {
                    return NSAttributedString(string: line.text, attributes: sungAttrs)
                } else {
                    return gradientAttributed(
                        line.text,
                        progress: progress,
                        sungColor: sungColor,
                        sungAttrs: sungAttrs,
                        upcomingAttrs: upcomingAttrs
                    )
                }
            } else {
                return NSAttributedString(
                    string: line.text,
                    attributes: position >= line.time ? sungAttrs : upcomingAttrs
                )
            }
        }

        if line.hasMonotonicNonOverlappingWords,
           !position.isNaN,
           wordsMatchText(line.words, text: line.text) {
            return monotonicWordsAttributed(
                line: line,
                position: position,
                sungColor: sungColor,
                sungAttrs: sungAttrs,
                upcomingAttrs: upcomingAttrs
            )
        }

        let result = NSMutableAttributedString()
        for word in line.words {
            appendWord(
                word,
                position: position,
                into: result,
                sungAttrs: sungAttrs,
                upcomingAttrs: upcomingAttrs
            )
        }
        return result
    }

    private static func wordsMatchText(_ words: [LyricWord], text: String) -> Bool {
        var totalUTF8 = 0
        for word in words {
            totalUTF8 += word.text.utf8.count
        }
        let textUTF8 = text.utf8
        guard totalUTF8 == textUTF8.count else { return false }
        var cursor = textUTF8.startIndex
        for word in words {
            let wordUTF8 = word.text.utf8
            let end = textUTF8.index(cursor, offsetBy: wordUTF8.count)
            if !textUTF8[cursor..<end].elementsEqual(wordUTF8) {
                return false
            }
            cursor = end
        }
        return true
    }

    private static func monotonicWordsAttributed(
        line: LyricLine,
        position: TimeInterval,
        sungColor: NSColor,
        sungAttrs: [NSAttributedString.Key: Any],
        upcomingAttrs: [NSAttributedString.Key: Any]
    ) -> NSAttributedString {
        let words = line.words
        let fullText = line.text
        let firstUnsung = line.firstUnsungWordIndex(at: position)

        if firstUnsung == words.count {
            return NSAttributedString(string: fullText, attributes: sungAttrs)
        }
        if firstUnsung == 0 && position < words[0].start {
            return NSAttributedString(string: fullText, attributes: upcomingAttrs)
        }

        let totalUTF16 = fullText.utf16.count
        var sungUTF16: Int
        if firstUnsung <= words.count / 2 {
            sungUTF16 = 0
            for index in 0..<firstUnsung {
                sungUTF16 += words[index].text.utf16.count
            }
        } else {
            var remainingUTF16 = 0
            for index in firstUnsung..<words.count {
                remainingUTF16 += words[index].text.utf16.count
            }
            sungUTF16 = totalUTF16 - remainingUTF16
        }

        let activeWord = words[firstUnsung]
        if position >= activeWord.start, !activeWord.text.isEmpty {
            sungUTF16 += midWordSungUTF16Length(word: activeWord, position: position)
        }

        if sungUTF16 <= 0 {
            return NSAttributedString(string: fullText, attributes: upcomingAttrs)
        }
        if sungUTF16 >= totalUTF16 {
            return NSAttributedString(string: fullText, attributes: sungAttrs)
        }

        let result = NSMutableAttributedString(string: fullText, attributes: upcomingAttrs)
        result.addAttribute(
            .foregroundColor,
            value: sungColor,
            range: NSRange(location: 0, length: sungUTF16)
        )
        return result
    }

    private static func midWordSungUTF16Length(
        word: LyricWord,
        position: TimeInterval
    ) -> Int {
        let text = word.text
        let duration = max(0.04, word.end - word.start)
        let progress = min(1, max(0, (position - word.start) / duration))
        let clusterCount = text.count
        guard clusterCount > 1 else {
            return text.utf16.count
        }
        let sungCount = min(clusterCount, max(1, Int(ceil(progress * Double(clusterCount)))))
        if sungCount >= clusterCount {
            return text.utf16.count
        }
        let splitIndex = text.index(text.startIndex, offsetBy: sungCount)
        return text[..<splitIndex].utf16.count
    }

    private static func appendWord(
        _ word: LyricWord,
        position: TimeInterval,
        into result: NSMutableAttributedString,
        sungAttrs: [NSAttributedString.Key: Any],
        upcomingAttrs: [NSAttributedString.Key: Any]
    ) {
        let text = word.text
        guard !text.isEmpty else { return }

        if position >= word.end {
            result.append(NSAttributedString(string: text, attributes: sungAttrs))
            return
        }

        if position < word.start {
            result.append(NSAttributedString(string: text, attributes: upcomingAttrs))
            return
        }

        // Mid-word: paint a progressive fraction of grapheme clusters.
        let duration = max(0.04, word.end - word.start)
        let progress = min(1, max(0, (position - word.start) / duration))
        let clusterCount = text.count
        guard clusterCount > 1 else {
            result.append(NSAttributedString(string: text, attributes: sungAttrs))
            return
        }

        let sungCount = min(clusterCount, max(1, Int(ceil(progress * Double(clusterCount)))))
        if sungCount >= clusterCount {
            result.append(NSAttributedString(string: text, attributes: sungAttrs))
            return
        }

        let splitIndex = text.index(text.startIndex, offsetBy: sungCount)
        result.append(NSAttributedString(string: String(text[..<splitIndex]), attributes: sungAttrs))
        result.append(NSAttributedString(string: String(text[splitIndex...]), attributes: upcomingAttrs))
    }

    /// Paints a whole line with a left-to-right gradient when no per-word
    /// timings are available but the line has a start and end time.
    private static func gradientAttributed(
        _ text: String,
        progress: Double,
        sungColor: NSColor,
        sungAttrs: [NSAttributedString.Key: Any],
        upcomingAttrs: [NSAttributedString.Key: Any]
    ) -> NSAttributedString {
        let clusterCount = text.count
        guard clusterCount > 1 else {
            return NSAttributedString(
                string: text,
                attributes: progress >= 0.5 ? sungAttrs : upcomingAttrs
            )
        }

        let sungCount = min(clusterCount, max(1, Int(ceil(progress * Double(clusterCount)))))
        if sungCount >= clusterCount {
            return NSAttributedString(string: text, attributes: sungAttrs)
        }

        let splitIndex = text.index(text.startIndex, offsetBy: sungCount)
        let sungUTF16 = text[..<splitIndex].utf16.count
        let result = NSMutableAttributedString(string: text, attributes: upcomingAttrs)
        result.addAttribute(
            .foregroundColor,
            value: sungColor,
            range: NSRange(location: 0, length: sungUTF16)
        )
        return result
    }
}

/// A transparent overlay that captures mouse events for window dragging.
/// It only intercepts events when `isEnabled` is true, so the lyrics window
/// remains click-through when dragging is disabled.
private final class DragHandlingView: NSView {
    var isEnabled = false
    var onMouseDown: (() -> Void)?
    var onMouseDragged: ((NSPoint) -> Void)?
    var onMouseUp: (() -> Void)?

    private var lastScreenPoint: NSPoint?

    override func hitTest(_ point: NSPoint) -> NSView? {
        isEnabled ? self : nil
    }

    override func mouseDown(with event: NSEvent) {
        guard isEnabled else { return }
        lastScreenPoint = NSEvent.mouseLocation
        onMouseDown?()
    }

    override func mouseDragged(with event: NSEvent) {
        guard isEnabled, let last = lastScreenPoint else { return }
        let current = NSEvent.mouseLocation
        let delta = NSPoint(x: current.x - last.x, y: current.y - last.y)
        lastScreenPoint = current
        onMouseDragged?(delta)
    }

    override func mouseUp(with event: NSEvent) {
        guard isEnabled else { return }
        lastScreenPoint = nil
        onMouseUp?()
    }
}
