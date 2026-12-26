import SwiftUI

/// Drop targets use one workspace coordinate space. No drag data uses the system pasteboard.
struct AuthDropZones: Equatable {
    static let space = "authenticator.local-move"

    struct Slot: Equatable {
        let target: UUID
        let before: Bool
        let x: CGFloat
        let y: CGFloat
        let width: CGFloat
    }

    var groups: [UUID: CGRect] = [:]
    var viewport: CGRect?
    var rows: [UUID: CGRect] = [:]
    var rowViewport: CGRect?

    func destination(at point: CGPoint) -> UUID? {
        guard viewport?.contains(point) == true else { return nil }
        return groups.first { $0.value.contains(point) }?.key
    }

    func slot(at point: CGPoint, eligible: Set<UUID>) -> Slot? {
        guard let rowViewport, rowViewport.contains(point),
              let row = rows.first(where: { eligible.contains($0.key) && $0.value.contains(point) }) else { return nil }
        let before = point.y < row.value.midY
        let edge = before ? row.value.minY : row.value.maxY
        return Slot(target: row.key, before: before, x: row.value.midX,
                    y: min(max(edge, rowViewport.minY + 2), rowViewport.maxY - 2), width: row.value.width)
    }
}

struct AuthDropZoneKey: PreferenceKey {
    static let defaultValue = AuthDropZones()
    static func reduce(value: inout AuthDropZones, nextValue: () -> AuthDropZones) {
        let next = nextValue()
        value.groups.merge(next.groups) { _, newer in newer }
        value.rows.merge(next.rows) { _, newer in newer }
        if let viewport = next.viewport { value.viewport = viewport }
        if let viewport = next.rowViewport { value.rowViewport = viewport }
    }
}

extension View {
    func authDropZone(_ id: UUID) -> some View {
        authDropGeometry { AuthDropZones(groups: [id: $0]) }
    }

    func authDropViewport() -> some View {
        authDropGeometry { AuthDropZones(viewport: $0) }
    }

    func authSortZone(_ id: UUID) -> some View {
        authDropGeometry { AuthDropZones(rows: [id: $0]) }
    }

    func authSortViewport() -> some View {
        authDropGeometry { AuthDropZones(rowViewport: $0) }
    }

    private func authDropGeometry(_ values: @escaping (CGRect) -> AuthDropZones) -> some View {
        background {
            GeometryReader { geometry in
                Color.clear.preference(key: AuthDropZoneKey.self, value: values(geometry.frame(in: .named(AuthDropZones.space))))
            }
        }
    }
}
