// mnote — GPL-3.0-or-later.
import SwiftUI
import AppKit
import MnoteCore
import MnoteEngine

/// Window ▸ Tablet Tester: live readout of the pointing device, a pressure-curve preview and a scratch area.
struct TabletTesterView: View {
    @State private var reading = TabletReading()
    @State private var curve = PressureCurve.linear

    private var brushCurve: PressureCurve {
        let b = ActiveEditor.state?.engine.config.brush
        switch b?.style {
        case .marker: return b?.markerOptions.pressureCurve ?? .linear
        case .solid, nil: return b?.solidOptions.pressureCurve ?? .linear
        case .textured: return b?.texturedOptions.pressureCurve ?? .linear
        }
    }

    var body: some View {
        HStack(alignment: .top, spacing: 16) {
            VStack(alignment: .leading, spacing: 12) {
                Grid(alignment: .leading, horizontalSpacing: 16, verticalSpacing: 6) {
                    row("Device", reading.device)
                    row("Pressure", f(reading.pressure, 3))
                    row("Tilt", "x \(f(reading.tilt.x, 2)), y \(f(reading.tilt.y, 2))")
                    row("Rotation", "\(f(reading.rotation, 1)) deg")
                    row("Tangential pressure", f(reading.tangential, 3))
                    row("Buttons", reading.buttons == 0 ? "none" : String(reading.buttons, radix: 2))
                    row("Position", "\(Int(reading.position.x)), \(Int(reading.position.y))")
                }
                .font(.body.monospacedDigit())
                Divider()
                Text("Pressure curve: \(curve.rawValue)").font(.headline)
                PressureCurvePlot(curve: curve, pressure: reading.pressure).frame(width: 200, height: 140)
                Spacer()
            }
            .frame(width: 260)
            VStack(alignment: .leading) {
                Text("Scratch area").font(.headline)
                TabletCanvas(reading: $reading)
                    .clipShape(.rect(cornerRadius: 8))
                    .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(.separator))
            }
        }
        .padding()
        .frame(minWidth: 640, minHeight: 380)
        .onAppear { curve = brushCurve }
    }

    private func f(_ v: Double, _ digits: Int) -> String { String(format: "%.\(digits)f", v) }

    private func row(_ name: String, _ value: String) -> some View {
        GridRow { Text(name).foregroundStyle(.secondary); Text(value) }
    }
}

struct TabletReading: Equatable {
    struct Dot: Equatable { var point: CGPoint; var pressure: Double }
    var device = "none"
    var pressure = 0.0
    var tilt = CGPoint.zero
    var rotation = 0.0
    var tangential = 0.0
    var buttons = 0
    var position = CGPoint.zero
}

private struct PressureCurvePlot: View {
    let curve: PressureCurve
    let pressure: Double

    var body: some View {
        Canvas { ctx, size in
            ctx.stroke(Path(CGRect(origin: .zero, size: size)), with: .color(.secondary.opacity(0.4)))
            var p = Path()
            for i in 0...50 {
                let x = Double(i) / 50
                let pt = CGPoint(x: x * size.width, y: size.height * (1 - curve.apply(width: 1, pressure: x)))
                if i == 0 { p.move(to: pt) } else { p.addLine(to: pt) }
            }
            ctx.stroke(p, with: .color(.accentColor), lineWidth: 2)
            let x = pressure * size.width, y = size.height * (1 - curve.apply(width: 1, pressure: pressure))
            ctx.fill(Path(ellipseIn: CGRect(x: x - 4, y: y - 4, width: 8, height: 8)), with: .color(.red))
        }
        .accessibilityLabel("Pressure curve preview")
    }
}

private struct TabletCanvas: NSViewRepresentable {
    @Binding var reading: TabletReading

    func makeNSView(context: Context) -> TabletNSView {
        let v = TabletNSView()
        v.onChange = { reading = $0 }
        return v
    }
    func updateNSView(_ v: TabletNSView, context: Context) {}
}

final class TabletNSView: NSView {
    var onChange: ((TabletReading) -> Void)?
    private var reading = TabletReading()
    private var strokes: [[TabletReading.Dot]] = []
    private var device = "none"

    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseMoved, .activeAlways, .inVisibleRect], owner: self))
    }

    private func update(_ e: NSEvent) {
        let p = convert(e.locationInWindow, from: nil)
        let isTablet = e.subtype == .tabletPoint
        reading = TabletReading(device: isTablet ? device : "mouse", pressure: Double(e.pressure), tilt: isTablet ? e.tilt : .zero,
                                rotation: isTablet ? Double(e.rotation) : 0, tangential: isTablet ? Double(e.tangentialPressure) : 0,
                                buttons: NSEvent.pressedMouseButtons, position: p)
        onChange?(reading)
    }

    override func tabletProximity(with e: NSEvent) {
        switch (e.isEnteringProximity, e.pointingDeviceType) {
        case (false, _): device = "none"
        case (_, .pen): device = "pen"
        case (_, .eraser): device = "eraser"
        case (_, .cursor): device = "cursor"
        default: device = "unknown"
        }
        reading.device = device
        onChange?(reading)
    }

    override func mouseDown(with e: NSEvent) { strokes.append([]); mouseDragged(with: e) }
    override func mouseDragged(with e: NSEvent) {
        update(e)
        strokes[strokes.count - 1].append(.init(point: reading.position, pressure: e.subtype == .tabletPoint ? reading.pressure : 0.5))
        needsDisplay = true
    }
    override func mouseMoved(with e: NSEvent) { update(e) }
    override func mouseUp(with e: NSEvent) { update(e) }
    override func rightMouseDown(with e: NSEvent) { strokes.removeAll(); needsDisplay = true }

    override func draw(_ dirtyRect: NSRect) {
        NSColor.textBackgroundColor.setFill()
        bounds.fill()
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        ctx.setStrokeColor(NSColor.labelColor.cgColor)
        ctx.setLineCap(.round)
        for s in strokes {
            for (a, b) in zip(s, s.dropFirst()) {
                ctx.setLineWidth(1 + 14 * b.pressure)
                ctx.move(to: a.point)
                ctx.addLine(to: b.point)
                ctx.strokePath()
            }
        }
        let hint = "Draw here; right-click clears" as NSString
        hint.draw(at: CGPoint(x: 8, y: 6), withAttributes: [.font: NSFont.systemFont(ofSize: 11), .foregroundColor: NSColor.tertiaryLabelColor])
    }
}
