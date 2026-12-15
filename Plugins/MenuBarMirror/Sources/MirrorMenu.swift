import AppKit
import ApplicationServices

struct MirrorMenu: Sendable {
    struct Entry: Sendable {
        let title: String
        let mark: String?
        let enabled: Bool
        let command: UUID?
        let children: [Entry]
    }

    let id: UUID
    let entries: [Entry]
    var applicationTitle: String?
}

struct MirrorAppCommand {
    let title: String
    let identifier: String?
    let key: String?
    let modifiers: Int?

    func isSupported(inAppMenu: Bool) -> Bool {
        guard !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, title.count <= 96,
              !title.contains(where: \.isNewline) else { return false }
        // SwiftUI publishes custom Commands with the same action identifier
        // in the app menu and in additional top-level groups.
        if identifier == "menuAction:" { return true }
        guard inAppMenu else { return false }
        return identifier == "orderFrontStandardAboutPanel:" || (key == "," && modifiers == 0)
    }
}

extension MirrorSource {
    struct MenuSession {
        struct Step {
            let index: Int
            let title: String
            let element: AXUIElement
            var identifier: String?
            var mark: String?
        }

        let id = UUID()
        let item: MirrorItem
        let display: MirrorDisplay
        let root: AXUIElement
        var commands: [UUID: [Step]] = [:]
        var isApplicationMenu = false
    }

    // macOS may report the entire app menu bar for an extra on a secondary display.
    // Only use that app's separate extras tree when the mapping is unambiguous.
    func menuRoot(_ item: MirrorItem) -> AXUIElement? {
        guard !item.isOwned else { return nil }
        let app = AXUIElementCreateApplication(item.pid)
        AXUIElementSetMessagingTimeout(app, 0.12)
        guard let extras = app.extras?.children else { return nil }
        let candidates = extras.filter { element in
            guard element.process == item.pid,
                  element.attribute(kAXRoleAttribute) as? String == kAXMenuBarItemRole else { return false }
            if extras.count == 1 { return true }
            guard let frame = element.bounds else { return false }
            return frame.contains(CGPoint(x: item.frame.midX, y: item.frame.midY))
                && item.frame.insetBy(dx: -2, dy: -2).contains(frame)
        }
        guard candidates.count == 1 else { return nil }
        return candidates[0].menuChild
    }

    func menu(for item: MirrorItem, on display: MirrorDisplay, preferLocal: Bool) -> MirrorMenu? {
        guard !item.isOwned else { return nil }
        let owner = NSRunningApplication(processIdentifier: item.pid)
        let useAppMenu = preferLocal && owner?.bundleIdentifier?.hasPrefix("com.apple.") != true
        guard validatedTarget(item, on: display) != nil else { return nil }
        if let root = menuRoot(item) {
            guard root.process == item.pid else { return nil }
            var session = MenuSession(item: item, display: display, root: root)
            guard let entries = commandEntries(in: &session) else { return nil }
            menuSession = session
            return MirrorMenu(id: session.id, entries: entries)
        }
        guard useAppMenu, !Task.isCancelled, let name = owner?.localizedName, !name.isEmpty,
              let bar = applicationMenuBar(item.pid) else { return nil }
        var session = MenuSession(item: item, display: display, root: bar, isApplicationMenu: true)
        let entries = appEntries(named: name, session: &session)
        guard !entries.isEmpty, !Task.isCancelled else { return nil }
        menuSession = session
        return MirrorMenu(id: session.id, entries: entries, applicationTitle: name)
    }

    // A local menu is appropriate only when every visible command can be
    // represented. Leave custom views and incomplete menus with their owner.
    private func commandEntries(in session: inout MenuSession) -> [MirrorMenu.Entry]? {
        var remaining = 120
        let deadline = ContinuousClock.now + .milliseconds(450)
        guard let entries = readEntries(session.root, path: [], session: &session, remaining: &remaining,
                                        deadline: deadline),
              !session.commands.isEmpty, ContinuousClock.now < deadline else { return nil }
        return entries
    }

    // Only a persistent menu can still execute commands after AXCancel.
    func localSecondaryMenu(_ root: AXUIElement, frame: CGRect, window: MirrorPopupWindow,
                            item: MirrorItem, display: MirrorDisplay) async -> Presentation? {
        guard let attached = menuRoot(item), CFEqual(root, attached), root.process == item.pid else { return nil }
        var session = MenuSession(item: item, display: display, root: root)
        guard let entries = commandEntries(in: &session) else { return nil }
        guard !Task.isCancelled, AXIsProcessTrusted(), CGPreflightScreenCaptureAccess(),
              CGDisplayBounds(display.id) == display.bounds, root.bounds == frame,
              visibleWindows(pid: item.pid)?.contains(window) == true,
              AXUIElementPerformAction(root, kAXCancelAction as CFString) == .success else { return nil }
        for _ in 0..<12 {
            guard !Task.isCancelled else { return nil }
            if !isPopupVisible(window.id) {
                menuSession = session
                return .menu(MirrorMenu(id: session.id, entries: entries))
            }
            try? await Task.sleep(for: .milliseconds(25))
        }
        return nil
    }

    private func applicationMenuBar(_ pid: pid_t) -> AXUIElement? {
        guard let raw = application(pid).attribute(kAXMenuBarAttribute),
              CFGetTypeID(raw) == AXUIElementGetTypeID() else { return nil }
        let bar = raw as! AXUIElement
        guard bar.process == pid, bar.attribute(kAXRoleAttribute) as? String == kAXMenuBarRole else { return nil }
        return bar
    }

    private func appEntries(named name: String, session: inout MenuSession) -> [MirrorMenu.Entry] {
        let deadline = ContinuousClock.now + .milliseconds(350)
        let groups = session.root.children
        // Require the app menu alongside the Apple menu. Skip system menus,
        // submenus, document actions and generic window-management shortcuts.
        guard groups.count > 1, groups[1].attribute(kAXTitleAttribute) as? String == name else { return [] }
        let attributes = [kAXRoleAttribute, kAXTitleAttribute, kAXIdentifierAttribute, kAXEnabledAttribute,
                          kAXMenuItemMarkCharAttribute, kAXChildrenAttribute, "AXHidden",
                          kAXMenuItemCmdCharAttribute, kAXMenuItemCmdModifiersAttribute] as CFArray
        typealias Candidate = (command: MirrorAppCommand, path: [MenuSession.Step])
        var candidates: [Candidate] = []
        var remaining = 120
        for (section, group) in groups.prefix(12).enumerated().dropFirst() {
            guard remaining > 0, !Task.isCancelled, ContinuousClock.now < deadline else { break }
            guard group.process == session.item.pid, group.attribute(kAXRoleAttribute) as? String == kAXMenuBarItemRole,
                  let title = group.attribute(kAXTitleAttribute) as? String, !title.isEmpty,
                  group.attribute(kAXEnabledAttribute) as? Bool == true, group.attribute("AXHidden") as? Bool != true,
                  let menu = group.menuChild, menu.process == session.item.pid else { continue }
            let parent = MenuSession.Step(index: section, title: title, element: group)
            for (index, row) in menu.children.enumerated() {
                guard remaining > 0, !Task.isCancelled, ContinuousClock.now < deadline else { break }
                remaining -= 1
                var values: CFArray?
                AXUIElementSetMessagingTimeout(row, 0.06)
                guard row.process == session.item.pid,
                      AXUIElementCopyMultipleAttributeValues(row, attributes, [], &values) == .success,
                      let fields = values as? [Any], fields.count == 9,
                      fields[0] as? String == kAXMenuItemRole, let label = fields[1] as? String,
                      fields[3] as? Bool == true, fields[6] as? Bool != true,
                      (fields[5] as? [AXUIElement] ?? []).isEmpty else { continue }
                let command = MirrorAppCommand(title: label, identifier: fields[2] as? String,
                                               key: fields[7] as? String, modifiers: fields[8] as? Int)
                guard command.isSupported(inAppMenu: section == 1), row.canPress else { continue }
                let leaf = MenuSession.Step(index: index, title: label, element: row,
                                            identifier: command.identifier, mark: fields[4] as? String)
                candidates.append((command, [parent, leaf]))
            }
        }
        // Flattening is safe only when the label identifies one command.
        let counts = Dictionary(grouping: candidates, by: { $0.command.title })
        var entries: [MirrorMenu.Entry] = []
        for candidate in candidates where counts[candidate.command.title]?.count == 1 {
            let key = UUID()
            session.commands[key] = candidate.path
            entries.append(.init(title: candidate.command.title, mark: candidate.path.last?.mark,
                                 enabled: true, command: key, children: []))
        }
        return entries
    }

    private func readEntries(_ menu: AXUIElement, path: [MenuSession.Step], session: inout MenuSession,
                             remaining: inout Int, deadline: ContinuousClock.Instant) -> [MirrorMenu.Entry]? {
        var entries: [MirrorMenu.Entry] = []
        let attributes = [kAXRoleAttribute, kAXTitleAttribute, kAXEnabledAttribute,
                          kAXMenuItemMarkCharAttribute, kAXChildrenAttribute, "AXHidden"] as CFArray
        for (index, element) in menu.children.enumerated() {
            guard remaining > 0, !Task.isCancelled, ContinuousClock.now < deadline,
                  element.process == session.item.pid else { return nil }
            remaining -= 1
            AXUIElementSetMessagingTimeout(element, 0.08)
            var values: CFArray?
            guard AXUIElementCopyMultipleAttributeValues(element, attributes, [], &values) == .success,
                  let fields = values as? [Any], fields.count == 6,
                  fields[0] as? String == kAXMenuItemRole else { return nil }
            if fields[5] as? Bool == true { continue }
            let title = fields[1] as? String ?? ""
            let enabled = fields[2] as? Bool == true
            let nested = fields[4] as? [AXUIElement] ?? []
            // A disabled row can host an interactive view, such as a connection
            // switch. Never dismiss the original to replace it with a label.
            let submenu = nested.first { $0.attribute(kAXRoleAttribute) as? String == kAXMenuRole }
            if !nested.isEmpty, nested.count != 1 || submenu == nil { return nil }
            if title.isEmpty {
                if enabled || !nested.isEmpty { return nil }
                if !enabled, entries.last?.title.isEmpty == false {
                    entries.append(.init(title: "", mark: nil, enabled: false, command: nil, children: []))
                }
                continue
            }
            let steps = path + [MenuSession.Step(index: index, title: title, element: element)]
            var children: [MirrorMenu.Entry] = []
            var command: UUID?
            if enabled, let submenu {
                if steps.count < 5, submenu.process == session.item.pid {
                    guard let submenuEntries = readEntries(submenu, path: steps, session: &session,
                                                           remaining: &remaining, deadline: deadline) else { return nil }
                    children = submenuEntries
                }
            } else if enabled, nested.isEmpty, element.canPress {
                let key = UUID()
                session.commands[key] = steps
                command = key
            }
            if enabled, command == nil, children.isEmpty { return nil }
            entries.append(.init(title: title, mark: fields[3] as? String, enabled: enabled,
                                 command: command, children: children))
        }
        if entries.last?.title.isEmpty == true { entries.removeLast() }
        return entries
    }

    func discardMenu(_ id: UUID) {
        if menuSession?.id == id { menuSession = nil }
    }

    func performMenuCommand(_ command: UUID, in id: UUID) async -> Bool {
        guard let session = menuSession, session.id == id else { return false }
        // A local menu can outlive the temporary reveal. Recheck before
        // executing its command and never retry a press with an uncertain result.
        if validatedTarget(session.item, on: session.display) == nil,
           await revealForClick(session.item, on: session.display) == nil {
            discardMenu(id)
            return false
        }
        return perform(command, in: id)
    }

    func perform(_ command: UUID, in id: UUID) -> Bool {
        guard let session = menuSession, session.id == id else { return false }
        menuSession = nil
        guard let steps = session.commands[command], let leaf = steps.last,
              validatedTarget(session.item, on: session.display) != nil,
              var parent = session.isApplicationMenu ? applicationMenuBar(session.item.pid) : menuRoot(session.item),
              CFEqual(parent, session.root) else { return false }
        // A live app can rebuild or reorder its menu while the local menu tracks.
        // Never select by title or row number alone, or retry an uncertain press.
        for (depth, step) in steps.enumerated() {
            let children = parent.children
            guard children.indices.contains(step.index) else { return false }
            let live = children[step.index]
            guard CFEqual(live, step.element), live.process == session.item.pid,
                  live.attribute(kAXTitleAttribute) as? String == step.title,
                  live.attribute(kAXEnabledAttribute) as? Bool == true,
                  live.attribute("AXHidden") as? Bool != true else { return false }
            if session.isApplicationMenu, depth == steps.count - 1 {
                guard live.attribute(kAXRoleAttribute) as? String == kAXMenuItemRole,
                      live.attribute(kAXIdentifierAttribute) as? String == step.identifier,
                      live.attribute(kAXMenuItemMarkCharAttribute) as? String == step.mark else { return false }
            }
            if depth < steps.count - 1 {
                guard let next = live.menuChild, next.process == session.item.pid else { return false }
                parent = next
            }
        }
        guard leaf.element.children.isEmpty, leaf.element.canPress, !Task.isCancelled,
              AXIsProcessTrusted(), CGPreflightScreenCaptureAccess() else { return false }
        AXUIElementSetMessagingTimeout(leaf.element, 0.6)
        return AXUIElementPerformAction(leaf.element, kAXPressAction as CFString) == .success
    }
}

extension AXUIElement {
    var canPress: Bool {
        var names: CFArray?
        return AXUIElementCopyActionNames(self, &names) == .success
            && (names as? [String])?.contains(kAXPressAction) == true
    }

    var menuChild: AXUIElement? {
        children.first { $0.attribute(kAXRoleAttribute) as? String == kAXMenuRole }
    }
}

@MainActor
final class MirrorMenuPresenter: NSObject {
    enum Choice {
        case command(UUID)
        case original
    }

    private let menu = NSMenu()
    private var choice: Choice?

    func present(_ model: MirrorMenu, from view: NSView, originalTitle: String?) -> Choice? {
        if let title = model.applicationTitle { menu.addItem(.sectionHeader(title: title)) }
        populate(menu, entries: model.entries)
        if let originalTitle {
            if !model.entries.isEmpty { menu.addItem(.separator()) }
            let original = menu.addItem(withTitle: originalTitle, action: #selector(selectOriginal), keyEquivalent: "")
            original.target = self
        }
        let edge = view.isFlipped ? view.bounds.maxY + 3 : view.bounds.minY - 3
        menu.popUp(positioning: nil, at: NSPoint(x: view.bounds.minX, y: edge), in: view)
        return choice
    }

    func cancel() { menu.cancelTracking() }

    private func populate(_ menu: NSMenu, entries: [MirrorMenu.Entry]) {
        menu.autoenablesItems = false
        for entry in entries {
            if entry.title.isEmpty {
                menu.addItem(.separator())
                continue
            }
            let row = NSMenuItem(title: entry.title, action: nil, keyEquivalent: "")
            if !entry.children.isEmpty {
                let child = NSMenu(title: entry.title)
                populate(child, entries: entry.children)
                row.submenu = child
            } else if let command = entry.command {
                row.target = self
                row.action = #selector(selectCommand(_:))
                row.representedObject = command
            }
            row.isEnabled = entry.enabled && (entry.command != nil || row.submenu != nil)
            if let mark = entry.mark, !mark.isEmpty { row.state = mark == "–" ? .mixed : .on }
            menu.addItem(row)
        }
    }

    @objc private func selectCommand(_ sender: NSMenuItem) {
        if let key = sender.representedObject as? UUID { choice = .command(key) }
    }

    @objc private func selectOriginal() { choice = .original }
}
