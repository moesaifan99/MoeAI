import SwiftUI

let cutaiYellow = Color(red: 1.0, green: 0.80, blue: 0.0)
let glassFill = Color.black.opacity(0.42)

/// "1×", "2.4×" – the live value shown on the active lens button and in the dial.
func zoomText(_ z: CGFloat) -> String {
    let r = (z * 10).rounded() / 10
    if abs(r - r.rounded()) < 0.05 { return "\(Int(r.rounded()))×" }
    return String(format: "%.1f×", Double(r))
}

/// ".5", "1", "2", "3.5" – labels for inactive lens buttons and dial numbers.
func stopText(_ s: CGFloat) -> String {
    if abs(s - s.rounded()) < 0.05 { return "\(Int(s.rounded()))" }
    let text = String(format: "%.1f", Double(s))
    return text.hasPrefix("0.") ? String(text.dropFirst()) : text
}

private func focalLabel(_ value: CGFloat) -> String? {
    if abs(value - 0.5) < 0.01 { return "13 MM" }
    if abs(value - 1) < 0.01 { return "24 MM" }
    if abs(value - 2) < 0.01 { return "48 MM" }
    if abs(value - 5) < 0.01 { return "120 MM" }
    return nil
}

private let dialTicks: [(value: CGFloat, kind: Int)] = {
    var out: [(value: CGFloat, kind: Int)] = []
    var tenth = 5
    while tenth <= 200 {
        let kind: Int
        if [5, 10, 20, 50, 100, 200].contains(tenth) { kind = 2 }
        else if tenth % 10 == 0 { kind = 1 }
        else { kind = 0 }
        out.append((value: CGFloat(tenth) / 10, kind: kind))
        if tenth < 20 { tenth += 1 } else if tenth < 100 { tenth += 5 } else { tenth += 10 }
    }
    return out
}()

/// Apple-style zoom dial: a big rotating arc with a fixed yellow marker.
struct ZoomDial: View {
    @ObservedObject var camera: Camera
    let onInteract: () -> Void

    private let radius: CGFloat = 520
    private let topInset: CGFloat = 24

    var body: some View {
        let zoom = max(camera.zoom, 0.1)
        let lowest = camera.minZoom
        let highest = camera.maxZoom
        let perOctave = Double(Camera.dialPointsPerOctave / radius)
        let r = radius
        let top = topInset

        Canvas { ctx, size in
            let cx = size.width / 2
            let cy = top + r

            var disc = Path()
            disc.addEllipse(in: CGRect(x: cx - r, y: cy - r, width: r * 2, height: r * 2))
            ctx.fill(disc, with: .color(Color.black.opacity(0.55)))

            for tick in dialTicks {
                if tick.value < lowest - 0.001 || tick.value > highest + 0.001 { continue }
                let a = log2(Double(tick.value / zoom)) * perOctave
                if abs(a) > 0.42 { continue }
                let sa = CGFloat(sin(a))
                let ca = CGFloat(cos(a))
                let length: CGFloat = tick.kind == 2 ? 16 : (tick.kind == 1 ? 11 : 6)
                let outer = r - 4
                var line = Path()
                line.move(to: CGPoint(x: cx + outer * sa, y: cy - outer * ca))
                line.addLine(to: CGPoint(x: cx + (outer - length) * sa, y: cy - (outer - length) * ca))
                ctx.stroke(line, with: .color(Color.white.opacity(tick.kind == 0 ? 0.5 : 0.9)),
                           lineWidth: tick.kind == 2 ? 2 : 1)

                if tick.kind == 2 {
                    let labelRadius = r - 34
                    var c = ctx
                    c.translateBy(x: cx + labelRadius * sa, y: cy - labelRadius * ca)
                    c.rotate(by: .radians(a))
                    c.draw(Text(stopText(tick.value)).font(.system(size: 13, weight: .bold)).foregroundColor(Color.white),
                           at: .zero)
                    if let mm = focalLabel(tick.value) {
                        c.draw(Text(mm).font(.system(size: 8, weight: .semibold)).foregroundColor(Color.white.opacity(0.6)),
                               at: CGPoint(x: 0, y: 14))
                    }
                }
            }

            // Fixed yellow marker and tick at the top center.
            var marker = Path()
            marker.move(to: CGPoint(x: cx - 5, y: 5))
            marker.addLine(to: CGPoint(x: cx + 5, y: 5))
            marker.addLine(to: CGPoint(x: cx, y: 13))
            marker.closeSubpath()
            ctx.fill(marker, with: .color(cutaiYellow))

            var centerTick = Path()
            centerTick.move(to: CGPoint(x: cx, y: top))
            centerTick.addLine(to: CGPoint(x: cx, y: top + 20))
            ctx.stroke(centerTick, with: .color(cutaiYellow), lineWidth: 2)

            ctx.draw(Text(zoomText(zoom)).font(.system(size: 15, weight: .bold)).foregroundColor(cutaiYellow),
                     at: CGPoint(x: cx, y: top + 76))
        }
        .frame(maxWidth: .infinity)
        .frame(height: 114)
        .contentShape(Rectangle())
        .gesture(
            DragGesture(minimumDistance: 0)
                .onChanged { value in
                    camera.dialDrag(value.translation.width)
                    onInteract()
                }
                .onEnded { _ in
                    camera.dialDragEnded()
                    onInteract()
                }
        )
    }
}

/// Lens buttons (.5 / 1× / 2 / 5). Tap the active one, or swipe on the strip, to open the dial.
struct LensStrip: View {
    @ObservedObject var camera: Camera
    let openDial: () -> Void

    var body: some View {
        let active = camera.activeStopIndex
        HStack(spacing: 4) {
            ForEach(Array(camera.stops.enumerated()), id: \.offset) { index, stop in
                let isActive = index == active
                Button {
                    if isActive { openDial() } else { camera.setZoom(stop, ramp: true) }
                } label: {
                    Text(isActive ? zoomText(camera.zoom) : stopText(stop))
                        .font(.system(size: isActive ? 14 : 13, weight: .bold))
                        .foregroundColor(isActive ? cutaiYellow : Color.white)
                        .frame(width: isActive ? 44 : 36, height: isActive ? 44 : 36)
                        .background(isActive ? Color.black.opacity(0.75) : Color.clear, in: Circle())
                        .contentShape(Circle())   // inactive lens buttons have a clear background: still tappable
                }
                .buttonStyle(.plain)
            }
        }
        .padding(4)
        .background(glassFill, in: Capsule())
        .simultaneousGesture(
            DragGesture(minimumDistance: 14)
                .onChanged { value in
                    camera.dialDrag(value.translation.width)
                    openDial()
                }
                .onEnded { _ in camera.dialDragEnded() }
        )
    }
}
