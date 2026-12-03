import SwiftUI

/// The heads-up display over the sky: status chips, the target and how to reach it, the level gauge and the controls.
///
/// The whole display is laid out for the orientation the phone is clamped in and turned with it, in quarter turns, so
/// its text reads upright for the photographer; a phone clamped sideways gets a wide layout. The sky itself and the big
/// arrow stay in the phone's own screen axes.
struct GuidanceHUD: View {
    let model: AimViewModel
    @Binding var sheet: AimSheet?
    let isActive: Bool

    var body: some View {
        GeometryReader { geometry in
            let rotation = model.hudRotation
            let size = geometry.size
            // A sideways HUD is laid out in the swapped size and turned back into the screen.
            let layoutSize = rotation.swapsAxes ? CGSize(width: size.height, height: size.width) : size
            ZStack {
                AimHUDLayout(model: model, sheet: $sheet, isActive: isActive, isWide: layoutSize.width > layoutSize.height)
                    .frame(width: layoutSize.width, height: layoutSize.height)
                    .rotationEffect(.degrees(rotation.degrees))
                    .frame(width: size.width, height: size.height)
                    .id(rotation)
                    .transition(.opacity)
            }
            .animation(.easeInOut(duration: 0.2), value: rotation)
        }
    }
}

/// The HUD's content for a given shape: controls under the readout in a tall layout, beside it in a wide one.
///
/// The cards and the buttons can be put away with the round button at the lower left of the free space (they cover the
/// reticle on a small phone, with large text or with the time bar open); the chips, the level gauge and the arrow stay.
private struct AimHUDLayout: View {
    let model: AimViewModel
    @Binding var sheet: AimSheet?
    let isActive: Bool
    let isWide: Bool
    @Environment(\.palette) private var palette
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    /// The readout does not grow wider than this in a wide layout.
    private static let wideReadoutWidth: CGFloat = 420

    var body: some View {
        Group {
            if isWide { wideLayout } else { tallLayout }
        }
        .padding(.horizontal, 12)
        .padding(.top, 4)
        .padding(.bottom, 8)
        .foregroundStyle(palette.primaryText)
        .dynamicTypeSize(.xSmall ... .xxxLarge)
    }

    private var tallLayout: some View {
        VStack(spacing: 8) {
            AimStatusChips(model: model, sheet: $sheet)
            levelGaugeSlot
            if !model.isPanelHidden {
                VStack(spacing: 8) {
                    MountAimStrip(model: model, sheet: $sheet)
                    AimReadout(model: model, sheet: $sheet, isActive: isActive)
                    AimTimeBar(model: model, sheet: $sheet)
                    AimControlsBar(model: model, sheet: $sheet)
                }
                .transition(panelTransition(edge: .bottom))
            }
        }
    }

    /// The free space between the chips and the cards, with the level gauge in its upper right corner: right under the
    /// chips, however many rows they take, and clear of the arrow around the reticle. The space takes all the height
    /// the other children leave, and the gauge is drawn whenever that is as tall as the gauge; while the cards leave
    /// less (a mount's tall card, large text), it is left out instead of drawn over them. The button that puts the
    /// cards away sits in its lower left corner, left of the arrow; it is drawn even when the space is too low for it,
    /// over the chips, as that is when the cards cover the most.
    private var levelGaugeSlot: some View {
        Color.clear
            .frame(maxHeight: .infinity)
            // Told to the arrow behind the display, whose big number must not lie under a card.
            .anchorPreference(key: AimFreeSpaceKey.self, value: .bounds) { $0 }
            .overlay(alignment: .topTrailing) {
                // Offered the size the space ended up with, so it fits exactly when there is room.
                ViewThatFits(in: .vertical) {
                    AimLevelGauge(model: model, isActive: isActive)
                    Color.clear
                }
            }
            .overlay(alignment: .bottomLeading) {
                AimPanelToggle(model: model)
            }
    }

    private var wideLayout: some View {
        HStack(alignment: .top, spacing: 10) {
            VStack(spacing: 8) {
                AimStatusChips(model: model, sheet: $sheet)
                // The chips take the column's whole width, so this space does too, and its corner is the column's.
                Color.clear
                    .frame(maxHeight: .infinity)
                    .overlay(alignment: .bottomLeading) {
                        AimPanelToggle(model: model)
                    }
                if !model.isPanelHidden {
                    VStack(spacing: 8) {
                        MountAimStrip(model: model, sheet: $sheet)
                        AimReadout(model: model, sheet: $sheet, isActive: isActive)
                        AimTimeBar(model: model, sheet: $sheet)
                    }
                    .transition(panelTransition(edge: .bottom))
                }
            }
            .frame(maxWidth: Self.wideReadoutWidth)
            Spacer(minLength: 0)
            VStack(spacing: 8) {
                AimLevelGauge(model: model, isActive: isActive)
                if !model.isPanelHidden {
                    AimControlsBar(model: model, sheet: $sheet, axis: .vertical)
                        .transition(panelTransition(edge: .trailing))
                }
            }
        }
    }

    /// The cards slide off the nearest edge as they fade, or only fade for people who asked for less motion.
    private func panelTransition(edge: Edge) -> AnyTransition {
        reduceMotion ? .opacity : .move(edge: edge).combined(with: .opacity)
    }
}

/// The round button that puts the cards and the buttons of the Aim screen away, so the reticle and the sky under them
/// can be seen, and brings them back: a chevron pointing the way they will go.
private struct AimPanelToggle: View {
    let model: AimViewModel
    @Environment(\.palette) private var palette

    /// At least the size of a touch target, like the buttons of the bar.
    private static let size: CGFloat = 44

    var body: some View {
        let isHidden = model.isPanelHidden
        Button {
            withAnimation(.easeInOut(duration: 0.25)) {
                model.togglePanel()
            }
        } label: {
            Image(systemName: isHidden ? "chevron.up" : "chevron.down")
                .font(.system(size: 17, weight: .semibold))
                .foregroundStyle(palette.accent)
                .frame(width: Self.size, height: Self.size)
                .background(Circle().fill(palette.surface.opacity(0.97)))
                .overlay(Circle().strokeBorder(palette.stroke, lineWidth: 0.75))
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(isHidden ? "Show controls" : "Hide controls")
        .accessibilityHint(isHidden ? "Brings back the target card and the buttons."
                                    : "Puts the target card and the buttons away, to see the sky under them.")
    }
}

/// The free space of the tall layout, between the status chips and the cards, which the arrow behind the display reads
/// to keep its big number clear of the cards. The wide layout has no such space and sets nothing.
struct AimFreeSpaceKey: PreferenceKey {
    static var defaultValue: Anchor<CGRect>? { nil }

    static func reduce(value: inout Anchor<CGRect>?, nextValue: () -> Anchor<CGRect>?) {
        value = nextValue() ?? value
    }
}
