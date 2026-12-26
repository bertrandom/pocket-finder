import SwiftUI

/// An outlined folder with an up arrow inside, drawn to sit beside the system's small icons.
struct FolderUpIcon: View {
    var body: some View {
        Outline()
            .stroke(style: StrokeStyle(lineWidth: 1.25, lineCap: .round, lineJoin: .round))
            .frame(width: 17, height: 14)
            .accessibilityHidden(true)
    }

    private struct Outline: Shape {
        func path(in r: CGRect) -> Path {
            func p(_ x: CGFloat, _ y: CGFloat) -> CGPoint { CGPoint(x: r.minX + x * r.width / 17, y: r.minY + y * r.height / 14) }
            let left: CGFloat = 1, right: CGFloat = 16, top: CGFloat = 1, shoulder: CGFloat = 3, bottom: CGFloat = 13
            let radius = 1.8 * r.width / 17
            var path = Path()
            // Folder, clockwise from the left side, with the tab at the top left.
            path.move(to: p(left, 7))
            path.addArc(tangent1End: p(left, top), tangent2End: p(4, top), radius: radius)
            path.addLine(to: p(5.6, top))
            path.addLine(to: p(7.4, shoulder))
            path.addArc(tangent1End: p(right, shoulder), tangent2End: p(right, 7), radius: radius)
            path.addArc(tangent1End: p(right, bottom), tangent2End: p(8, bottom), radius: radius)
            path.addArc(tangent1End: p(left, bottom), tangent2End: p(left, 7), radius: radius)
            path.closeSubpath()
            // Arrow
            path.move(to: p(8.5, 10.7))
            path.addLine(to: p(8.5, 5.4))
            path.move(to: p(6.1, 7.7))
            path.addLine(to: p(8.5, 5.3))
            path.addLine(to: p(10.9, 7.7))
            return path
        }
    }
}
