public import SwiftUI

/// Custom 16x16pt monochrome geometric latitude/longitude globe mark for the Proxy module.
/// Rendered with pure `nonisolated` `Shape` paths for GPU vector caching and DisplayLink safety.
public struct ProxyModuleMark: View, Equatable, Sendable {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.himalayaTheme) private var theme

    public let size: CGFloat
    public let isSelected: Bool

    public nonisolated init(size: CGFloat = 16, isSelected: Bool = false) {
        self.size = size
        self.isSelected = isSelected
    }

    public nonisolated static func == (lhs: ProxyModuleMark, rhs: ProxyModuleMark) -> Bool {
        lhs.size == rhs.size && lhs.isSelected == rhs.isSelected
    }

    public var body: some View {
        let isDark = colorScheme == .dark
        let strokeColor: Color = isSelected
            ? HimalayaColor.textPrimary(isDark)
            : HimalayaColor.textSecondary(isDark)
        let accentHighlight = theme.accent.opacity(isSelected ? 0.95 : 0.0)
        let lineWidth = max(1.15, size * 0.075)

        ZStack {
            ProxyOuterSphereShape()
                .stroke(strokeColor, lineWidth: lineWidth)
            ProxyMeridianShape()
                .stroke(strokeColor, lineWidth: lineWidth * 0.9)
            ProxyLatitudeLinesShape()
                .stroke(strokeColor.opacity(0.85), lineWidth: lineWidth * 0.85)
            ProxyCenterNodeShape()
                .fill(accentHighlight)
        }
        .frame(width: size, height: size)
        .accessibilityHidden(true)
    }
}

private enum ProxyGlobeGeometry {
    static let inset: CGFloat = 1.25

    nonisolated static func sphereRect(in rect: CGRect) -> CGRect? {
        let insetRect = rect.insetBy(dx: inset, dy: inset)
        guard insetRect.width > 0, insetRect.height > 0 else { return nil }
        return insetRect
    }
}

private struct ProxyOuterSphereShape: Shape {
    nonisolated func path(in rect: CGRect) -> Path {
        guard let sphere = ProxyGlobeGeometry.sphereRect(in: rect) else { return Path() }
        return Path(ellipseIn: sphere)
    }
}

private struct ProxyMeridianShape: Shape {
    nonisolated func path(in rect: CGRect) -> Path {
        guard let sphere = ProxyGlobeGeometry.sphereRect(in: rect) else { return Path() }
        let meridianRect = CGRect(
            x: sphere.midX - sphere.width * 0.25,
            y: sphere.minY,
            width: sphere.width * 0.50,
            height: sphere.height
        )
        return Path(ellipseIn: meridianRect)
    }
}

private struct ProxyLatitudeLinesShape: Shape {
    nonisolated func path(in rect: CGRect) -> Path {
        guard let sphere = ProxyGlobeGeometry.sphereRect(in: rect) else { return Path() }
        var path = Path()
        path.move(to: CGPoint(x: sphere.minX + 0.4, y: sphere.midY))
        path.addLine(to: CGPoint(x: sphere.maxX - 0.4, y: sphere.midY))
        path.move(to: CGPoint(x: sphere.minX + sphere.width * 0.14, y: sphere.minY + sphere.height * 0.26))
        path.addLine(to: CGPoint(x: sphere.maxX - sphere.width * 0.14, y: sphere.minY + sphere.height * 0.26))
        path.move(to: CGPoint(x: sphere.minX + sphere.width * 0.14, y: sphere.maxY - sphere.height * 0.26))
        path.addLine(to: CGPoint(x: sphere.maxX - sphere.width * 0.14, y: sphere.maxY - sphere.height * 0.26))
        return path
    }
}

private struct ProxyCenterNodeShape: Shape {
    nonisolated func path(in rect: CGRect) -> Path {
        guard let sphere = ProxyGlobeGeometry.sphereRect(in: rect) else { return Path() }
        let nodeDot = CGRect(x: sphere.midX - 1.4, y: sphere.midY - 1.4, width: 2.8, height: 2.8)
        return Path(ellipseIn: nodeDot)
    }
}
