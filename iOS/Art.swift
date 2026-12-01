// Each Mac drawn as its hardware, seen from the front: brushed aluminium in three tones with a lit top edge,
// a black glass screen in its bezel, and a soft shadow on the shelf under it. A Mac with a screen shows its own
// CPU over the helper's last three hours on it, on a fixed 0–100% scale. One that does not answer has its
// screen off and is drawn faint and grey.

import SwiftUI

struct MacArt: View {
    var model: String?
    var history: [[Double]] = []
    var off = false

    var body: some View {
        Canvas { context, size in
            let kind = symbol(model)
            switch kind {
            case "macbook": laptop(&context, size)
            case "macmini": box(&context, size, height: 18, ports: 2)
            case "macstudio": box(&context, size, height: 30, ports: 2, slot: true)
            case "macpro.gen3": tower(&context, size)
            default: imac(&context, size)
            }
        }
        .frame(width: 92, height: 64)
        .saturation(off ? 0 : 1)
        .opacity(off ? 0.45 : 1)
        .accessibilityHidden(true)
    }

    // MARK: Kinds

    private func laptop(_ context: inout GraphicsContext, _ size: CGSize) {
        let floor = size.height - 5
        shadow(&context, CGRect(x: 6, y: floor - 2, width: size.width - 12, height: 7))
        // The lid: a thin aluminium rim round a black bezel, the screen inside it with the notch at its top.
        let lid = CGRect(x: 13, y: 3, width: size.width - 26, height: floor - 7)
        context.fill(Path(roundedRect: lid, cornerRadius: 4, style: .continuous), with: metal(lid))
        let bezel = lid.insetBy(dx: 0.9, dy: 0.9)
        context.fill(Path(roundedRect: bezel, cornerRadius: 3.2, style: .continuous), with: .color(Color(white: 0.03)))
        let glass = CGRect(x: bezel.minX + 2, y: bezel.minY + 2, width: bezel.width - 4, height: bezel.height - 3.4)
        screen(&context, glass)
        let notch = CGRect(x: glass.midX - 4.5, y: glass.minY, width: 9, height: 2.4)
        context.fill(Path(roundedRect: notch, cornerSize: CGSize(width: 1.2, height: 1.2)), with: .color(Color(white: 0.03)))
        // The base seen edge on: a long wedge, lit along the top, with the scoop for a thumb in the middle.
        let base = CGRect(x: 3, y: floor - 4.5, width: size.width - 6, height: 4.5)
        var wedge = Path()
        wedge.move(to: CGPoint(x: base.minX + 1.5, y: base.minY))
        wedge.addLine(to: CGPoint(x: base.maxX - 1.5, y: base.minY))
        wedge.addQuadCurve(to: CGPoint(x: base.maxX - 3, y: base.maxY), control: CGPoint(x: base.maxX, y: base.maxY - 1))
        wedge.addLine(to: CGPoint(x: base.minX + 3, y: base.maxY))
        wedge.addQuadCurve(to: CGPoint(x: base.minX + 1.5, y: base.minY), control: CGPoint(x: base.minX, y: base.maxY - 1))
        context.fill(wedge, with: metal(base))
        let scoop = Path(roundedRect: CGRect(x: base.midX - 7, y: base.minY, width: 14, height: 1.6), cornerSize: CGSize(width: 0.8, height: 0.8))
        context.fill(scoop, with: .color(Color(white: 0.38)))
        edge(&context, from: CGPoint(x: base.minX + 2, y: base.minY + 0.3), to: CGPoint(x: base.maxX - 2, y: base.minY + 0.3))
    }

    /// A Mac mini or Mac Studio: a slab with rounded corners, ports on the front and its light on the right.
    private func box(_ context: inout GraphicsContext, _ size: CGSize, height: CGFloat, ports: Int, slot: Bool = false) {
        let floor = size.height - 6
        let body = CGRect(x: 10, y: floor - height, width: size.width - 20, height: height)
        shadow(&context, CGRect(x: body.minX - 2, y: floor - 3, width: body.width + 4, height: 7))
        let shape = Path(roundedRect: body, cornerRadius: min(6, height * 0.28), style: .continuous)
        context.fill(shape, with: metal(body))
        // The foot: a darker band where the body curves under.
        let foot = CGRect(x: body.minX + 3, y: body.maxY - 2.2, width: body.width - 6, height: 2.2)
        context.fill(Path(roundedRect: foot, cornerRadius: 1.1), with: .color(Color(white: 0.3, opacity: 0.55)))
        edge(&context, from: CGPoint(x: body.minX + 5, y: body.minY + 0.4), to: CGPoint(x: body.maxX - 5, y: body.minY + 0.4))
        let row = body.midY + height * 0.08
        for index in 0..<ports {
            let port = CGRect(x: body.minX + 7 + CGFloat(index) * 5, y: row - 1.8, width: 2, height: 3.6)
            context.fill(Path(roundedRect: port, cornerRadius: 1), with: .color(Color(white: 0.16)))
        }
        if slot {
            let card = CGRect(x: body.maxX - 22, y: row - 0.7, width: 9, height: 1.4)
            context.fill(Path(roundedRect: card, cornerRadius: 0.7), with: .color(Color(white: 0.16)))
        }
        lamp(&context, CGPoint(x: body.maxX - 7, y: row))
    }

    /// A Mac Pro: a tall case behind its lattice of round holes.
    private func tower(_ context: inout GraphicsContext, _ size: CGSize) {
        let floor = size.height - 5
        let body = CGRect(x: size.width / 2 - 19, y: 3, width: 38, height: floor - 3)
        shadow(&context, CGRect(x: body.minX - 3, y: floor - 3, width: body.width + 6, height: 7))
        context.fill(Path(roundedRect: body, cornerRadius: 3.5, style: .continuous), with: metal(body))
        let grid = body.insetBy(dx: 4, dy: 6)
        var holes = Path()
        var y = grid.minY
        var odd = false
        while y <= grid.maxY {
            var x = grid.minX + (odd ? 1.6 : 0)
            while x <= grid.maxX { holes.addEllipse(in: CGRect(x: x - 0.9, y: y - 0.9, width: 1.8, height: 1.8)); x += 3.2 }
            y += 2.8; odd.toggle()
        }
        context.fill(holes, with: .color(Color(white: 0.18, opacity: 0.7)))
        edge(&context, from: CGPoint(x: body.minX + 3, y: body.minY + 0.4), to: CGPoint(x: body.maxX - 3, y: body.minY + 0.4))
    }

    /// An iMac, and any Mac whose kind is not known: a panel with its screen and chin, on a stand.
    private func imac(_ context: inout GraphicsContext, _ size: CGSize) {
        let floor = size.height - 5
        shadow(&context, CGRect(x: size.width / 2 - 18, y: floor - 2.5, width: 36, height: 6))
        var stand = Path()
        stand.move(to: CGPoint(x: size.width / 2 - 6, y: floor - 16))
        stand.addLine(to: CGPoint(x: size.width / 2 + 6, y: floor - 16))
        stand.addLine(to: CGPoint(x: size.width / 2 + 7.5, y: floor - 1.5))
        stand.addLine(to: CGPoint(x: size.width / 2 - 7.5, y: floor - 1.5))
        stand.closeSubpath()
        context.fill(stand, with: metal(CGRect(x: 0, y: floor - 16, width: size.width, height: 15)))
        let foot = CGRect(x: size.width / 2 - 13, y: floor - 2, width: 26, height: 2)
        context.fill(Path(roundedRect: foot, cornerRadius: 1), with: metal(foot))
        let panel = CGRect(x: 7, y: 2, width: size.width - 14, height: floor - 16)
        context.fill(Path(roundedRect: panel, cornerRadius: 3.5, style: .continuous), with: metal(panel))
        let chin: CGFloat = 7
        let bezel = CGRect(x: panel.minX + 1.2, y: panel.minY + 1.2, width: panel.width - 2.4, height: panel.height - chin - 1.2)
        context.fill(Path(roundedRect: bezel, cornerRadius: 2.6), with: .color(Color(white: 0.9)))
        screen(&context, bezel.insetBy(dx: 1.6, dy: 1.6))
        edge(&context, from: CGPoint(x: panel.minX + 3, y: panel.minY + 0.4), to: CGPoint(x: panel.maxX - 3, y: panel.minY + 0.4))
    }

    // MARK: Parts

    /// Aluminium lit from above: bright at the top, falling to a darker grey at the bottom edge.
    private func metal(_ rect: CGRect) -> GraphicsContext.Shading {
        .linearGradient(Gradient(stops: [
            .init(color: Color(red: 0.925, green: 0.933, blue: 0.949), location: 0),
            .init(color: Color(red: 0.706, green: 0.725, blue: 0.761), location: 0.55),
            .init(color: Color(red: 0.478, green: 0.502, blue: 0.541), location: 1),
        ]), startPoint: CGPoint(x: rect.midX, y: rect.minY), endPoint: CGPoint(x: rect.midX, y: rect.maxY))
    }

    /// The light catching the top edge.
    private func edge(_ context: inout GraphicsContext, from: CGPoint, to: CGPoint) {
        var line = Path()
        line.move(to: from)
        line.addLine(to: to)
        context.stroke(line, with: .color(.white.opacity(0.85)), lineWidth: 0.5)
    }

    /// The soft dark patch on the shelf that sets the Mac down on it.
    private func shadow(_ context: inout GraphicsContext, _ rect: CGRect) {
        context.drawLayer { layer in
            layer.addFilter(.blur(radius: 2.5))
            layer.fill(Path(ellipseIn: rect), with: .color(.black.opacity(0.75)))
        }
    }

    private func lamp(_ context: inout GraphicsContext, _ center: CGPoint) {
        guard !off else { return }
        context.fill(Path(ellipseIn: CGRect(x: center.x - 0.9, y: center.y - 0.9, width: 1.8, height: 1.8)), with: .color(.white))
    }

    /// Black glass, with the CPU trace on it while the Mac answers, and a faint reflection across the top.
    private func screen(_ context: inout GraphicsContext, _ rect: CGRect) {
        let glass = Path(roundedRect: rect, cornerRadius: 1.6)
        context.fill(glass, with: .color(Color(red: 0.035, green: 0.047, blue: 0.075)))
        let points = history.filter { $0.count >= 2 }
        if !off, points.count > 1, let first = points.first?[0], let last = points.last?[0], last > first {
            let plot = rect.insetBy(dx: 1, dy: 2)
            func point(_ sample: [Double]) -> CGPoint {
                CGPoint(x: plot.minX + plot.width * (sample[0] - first) / (last - first),
                        y: plot.maxY - plot.height * min(max(sample[1], 0), 100) / 100)
            }
            var line = Path()
            line.move(to: point(points[0]))
            for sample in points.dropFirst() { line.addLine(to: point(sample)) }
            var area = line
            area.addLine(to: CGPoint(x: plot.maxX, y: rect.maxY))
            area.addLine(to: CGPoint(x: plot.minX, y: rect.maxY))
            area.closeSubpath()
            context.drawLayer { layer in
                layer.clip(to: glass)
                layer.fill(area, with: .linearGradient(Gradient(colors: [Color.accentColor.opacity(0.45), Color.accentColor.opacity(0.05)]),
                                                       startPoint: CGPoint(x: rect.midX, y: plot.minY), endPoint: CGPoint(x: rect.midX, y: rect.maxY)))
                layer.stroke(line, with: .color(.accentColor), style: StrokeStyle(lineWidth: 1, lineCap: .round, lineJoin: .round))
            }
        }
        context.drawLayer { layer in
            layer.clip(to: glass)
            layer.fill(Path(rect), with: .linearGradient(Gradient(colors: [.white.opacity(0.1), .white.opacity(0)]),
                                                         startPoint: CGPoint(x: rect.minX, y: rect.minY), endPoint: CGPoint(x: rect.midX, y: rect.midY)))
        }
    }
}
