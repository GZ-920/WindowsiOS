// SPDX-License-Identifier: GPL-2.0-or-later
//
// iPad adaptation layer.
//
// The app was written around the iPhone Duo's foldable hinge: the UI watches
// UIHingeInteraction and, in portrait on the unfolded inner screen, drops into a
// two-panel "clamshell laptop" layout with a fake keyboard deck. A plain iPad has
// no hinge, so that fallback used to fire on iPad portrait and the Windows desktop
// ended up squeezed into the top 50% of the screen.
//
// This file does two things:
//   1. DeviceProfile tells the UI it is running on a slab (no hinge).
//   2. FloatingTrackpadPanel gives iPad users an on-screen trackpad, since there is
//      no physical Glass Touchpad deck to fall back on.
//
import SwiftUI
import UIKit

enum DeviceProfile {
    /// iPad (any size): present Windows as a full-screen studio canvas, never as a fake clamshell.
    static var isPad: Bool { UIDevice.current.userInterfaceIdiom == .pad }

    /// The foldable hinge interaction only exists on the Duo-class phone.
    static var supportsHinge: Bool { !isPad }

    /// A pointer that Windows drives itself (Magic Keyboard trackpad, mice) — hide the system pointer.
    static var hidesSystemPointerOverDisplay: Bool { true }
}

// MARK: - On-screen trackpad (iPad)

/// UIKit pad so two-finger scroll / two-finger right-click keep working,
/// which SwiftUI gestures cannot express.
final class TrackpadPadUIView: UIView {
    var onMove: ((CGFloat, CGFloat, UInt8) -> Void)?
    var onClick: ((UInt8) -> Void)?
    var onScroll: ((Int8) -> Void)?
    var dragLocked: Bool = false

    private var lastPoint: CGPoint = .zero
    private var scrollAccum: CGFloat = 0

    override init(frame: CGRect) {
        super.init(frame: frame)
        isMultipleTouchEnabled = true
        backgroundColor = .clear

        let pan1 = UIPanGestureRecognizer(target: self, action: #selector(handlePan1(_:)))
        pan1.minimumNumberOfTouches = 1
        pan1.maximumNumberOfTouches = 1
        addGestureRecognizer(pan1)

        let tap1 = UITapGestureRecognizer(target: self, action: #selector(handleTap1(_:)))
        tap1.numberOfTouchesRequired = 1
        addGestureRecognizer(tap1)

        let pan2 = UIPanGestureRecognizer(target: self, action: #selector(handlePan2(_:)))
        pan2.minimumNumberOfTouches = 2
        pan2.maximumNumberOfTouches = 2
        addGestureRecognizer(pan2)

        let tap2 = UITapGestureRecognizer(target: self, action: #selector(handleTap2(_:)))
        tap2.numberOfTouchesRequired = 2
        addGestureRecognizer(tap2)
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
    }

    @objc private func handlePan1(_ gr: UIPanGestureRecognizer) {
        let p = gr.location(in: self)
        switch gr.state {
        case .began:
            lastPoint = p
        case .changed:
            let dx = p.x - lastPoint.x
            let dy = p.y - lastPoint.y
            lastPoint = p
            onMove?(dx, dy, dragLocked ? 1 : 0)
        default:
            break
        }
    }

    @objc private func handleTap1(_ gr: UITapGestureRecognizer) {
        guard gr.state == .ended else { return }
        UIImpactFeedbackGenerator(style: .light).impactOccurred(intensity: 0.4)
        onClick?(1)
    }

    @objc private func handleTap2(_ gr: UITapGestureRecognizer) {
        guard gr.state == .ended else { return }
        UIImpactFeedbackGenerator(style: .medium).impactOccurred(intensity: 0.5)
        onClick?(2)
    }

    @objc private func handlePan2(_ gr: UIPanGestureRecognizer) {
        let t = gr.translation(in: self)
        switch gr.state {
        case .began:
            scrollAccum = 0
        case .changed:
            scrollAccum += t.y
            gr.setTranslation(.zero, in: self)
            let steps = Int(scrollAccum / 14.0)
            if steps != 0 {
                scrollAccum -= CGFloat(steps) * 14.0
                onScroll?(Int8(clamping: -steps))
            }
        case .ended, .cancelled, .failed:
            scrollAccum = 0
        default:
            break
        }
    }
}

struct TrackpadPadRepresentable: UIViewRepresentable {
    var dragLocked: Bool
    var onMove: (CGFloat, CGFloat, UInt8) -> Void
    var onClick: (UInt8) -> Void
    var onScroll: (Int8) -> Void

    func makeUIView(context: Context) -> TrackpadPadUIView {
        let v = TrackpadPadUIView()
        v.onMove = onMove
        v.onClick = onClick
        v.onScroll = onScroll
        v.dragLocked = dragLocked
        return v
    }

    func updateUIView(_ v: TrackpadPadUIView, context: Context) {
        v.onMove = onMove
        v.onClick = onClick
        v.onScroll = onScroll
        v.dragLocked = dragLocked
    }
}

/// Draggable floating trackpad for iPad: left/right click, drag-lock, keys and close.
struct FloatingTrackpadPanel: View {
    @ObservedObject var vm: VMViewModel
    @State private var dragLock = false
    @State private var panelOffset: CGSize = .zero
    @GestureState private var headerDrag: CGSize = .zero

    var body: some View {
        VStack(spacing: 0) {
            header
            trackpad
            footer
        }
        .frame(width: 340)
        .background(
            RoundedRectangle(cornerRadius: 20, style: .continuous)
                .fill(.ultraThinMaterial)
                .overlay(
                    RoundedRectangle(cornerRadius: 20, style: .continuous)
                        .strokeBorder(Color.white.opacity(0.14), lineWidth: 0.6)
                )
        )
        .shadow(color: .black.opacity(0.45), radius: 22, y: 10)
        .offset(x: panelOffset.width + headerDrag.width,
                y: panelOffset.height + headerDrag.height)
    }

    private var header: some View {
        HStack(spacing: 8) {
            Image(systemName: "rectangle.and.hand.point.up.left")
                .font(.system(size: 12, weight: .semibold))
            Text("Trackpad")
                .font(.system(size: 12, weight: .semibold))
            Spacer()
            Button {
                vm.systemKeyboardVisible.toggle()
            } label: {
                Image(systemName: vm.systemKeyboardVisible ? "keyboard.fill" : "keyboard")
                    .font(.system(size: 12, weight: .semibold))
            }
            .buttonStyle(.plain)
            Button {
                withAnimation(.spring(response: 0.25, dampingFraction: 0.88)) {
                    vm.ipadTrackpadVisible = false
                }
            } label: {
                Image(systemName: "xmark.circle.fill")
                    .font(.system(size: 13))
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 9)
        .contentShape(Rectangle())
        .gesture(
            DragGesture()
                .updating($headerDrag) { value, state, _ in state = value.translation }
                .onEnded { value in
                    panelOffset.width += value.translation.width
                    panelOffset.height += value.translation.height
                }
        )
    }

    private var trackpad: some View {
        TrackpadPadRepresentable(
            dragLocked: dragLock,
            onMove: { dx, dy, extra in
                let size = CGSize(width: 320, height: 190)
                PointerController.shared.moveRelative(dxPoints: dx, dyPoints: dy,
                                                      padWidth: size.width, padHeight: size.height,
                                                      extraButtons: extra)
            },
            onClick: { mask in
                PointerController.shared.clickAtCurrent(buttonMask: mask)
            },
            onScroll: { steps in
                PointerController.shared.scroll(steps: steps)
            }
        )
        .frame(height: 190)
        .background(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .fill(Color.black.opacity(0.28))
                .overlay(
                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                        .strokeBorder(Color.white.opacity(0.08), lineWidth: 0.5)
                )
        )
        .padding(.horizontal, 10)
    }

    private var footer: some View {
        HStack(spacing: 8) {
            pillButton(title: "Drag", active: dragLock) { dragLock.toggle() }
            pillButton(title: "Left") { PointerController.shared.clickAtCurrent(buttonMask: 1) }
            pillButton(title: "Right") { PointerController.shared.clickAtCurrent(buttonMask: 2) }
            Spacer()
            Text("2-finger: scroll / right-click")
                .font(.system(size: 9))
                .foregroundStyle(.secondary)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
    }

    private func pillButton(title: String, active: Bool = false, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 11, weight: .semibold))
                .padding(.horizontal, 11)
                .padding(.vertical, 6)
                .background(
                    Capsule().fill(active ? Color.accentColor.opacity(0.9) : Color.white.opacity(0.10))
                )
                .foregroundStyle(active ? Color.black : Color.white)
        }
        .buttonStyle(.plain)
    }
}
