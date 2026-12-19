import SwiftUI
import UIKit

// MARK: - Ruler Spec

/// Range, tick layout, quantization, and storage of one continuous parameter.
/// Defaults always come from `PrismSettings.prismRecommended`, the single source of truth.
struct EditorRulerSpec {
    private enum Storage {
        case float(WritableKeyPath<PrismSettings, Float>)
        case flight(WritableKeyPath<PrismFlightSettings, Double>, clearsImport: Bool)
    }

    let range: ClosedRange<Double>
    /// Value distance between two neighbouring ticks.
    let tick: Double
    /// Every n-th tick is a major tick.
    let majorEvery: Int
    let step: Double
    let defaultValue: Double
    /// True for sensor-stage parameters that need a new RAW demosaic: the dial previews the number
    /// while dragging and writes the setting once, on release.
    let commitsOnSettle: Bool
    let format: (Double) -> String
    private let storage: Storage

    init(
        _ keyPath: WritableKeyPath<PrismSettings, Float>,
        _ range: ClosedRange<Double>,
        tick: Double,
        major: Int,
        step: Double,
        commitsOnSettle: Bool = false,
        format: @escaping (Double) -> String
    ) {
        self.storage = .float(keyPath)
        self.range = range
        self.tick = tick
        self.majorEvery = major
        self.step = step
        self.defaultValue = Double(PrismSettings.prismRecommended[keyPath: keyPath])
        self.commitsOnSettle = commitsOnSettle
        self.format = format
    }

    init(
        flight keyPath: WritableKeyPath<PrismFlightSettings, Double>,
        _ range: ClosedRange<Double>,
        tick: Double,
        major: Int,
        step: Double,
        clearsImport: Bool,
        format: @escaping (Double) -> String
    ) {
        self.storage = .flight(keyPath, clearsImport: clearsImport)
        self.range = range
        self.tick = tick
        self.majorEvery = major
        self.step = step
        self.defaultValue = PrismFlightSettings.prismDefault[keyPath: keyPath]
        self.commitsOnSettle = false
        self.format = format
    }

    static func noiseReduction(_ keyPath: WritableKeyPath<PrismSettings, Float>) -> Self {
        .init(keyPath, 0...1, tick: 0.02, major: 5, step: 0.01, commitsOnSettle: true) { String(format: "%.2f", $0) }
    }

    static func attenuation(_ keyPath: WritableKeyPath<PrismFlightSettings, Double>) -> Self {
        .init(flight: keyPath, 0...95, tick: 2, major: 5, step: 1, clearsImport: true) { String(format: "%.0f%%", $0) }
    }

    static func hueDrift(_ keyPath: WritableKeyPath<PrismFlightSettings, Double>) -> Self {
        .init(flight: keyPath, -25...25, tick: 1, major: 5, step: 0.5, clearsImport: true) {
            String(format: "%+.1f°", $0)
        }
    }

    func value(in settings: PrismSettings) -> Double {
        switch storage {
        case .float(let keyPath): return Double(settings[keyPath: keyPath])
        case .flight(let keyPath, _): return settings.flight[keyPath: keyPath]
        }
    }

    /// Writes only real changes, so sub-step drags never invalidate the preview.
    func set(_ newValue: Double, in settings: inout PrismSettings) {
        switch storage {
        case .float(let keyPath):
            let value = Float(newValue)
            if settings[keyPath: keyPath] != value {
                settings[keyPath: keyPath] = value
            }
        case .flight(let keyPath, let clearsImport):
            var flight = settings.flight
            flight[keyPath: keyPath] = newValue
            // Editing an individual primary returns from an imported matrix to the Oklab solver.
            if clearsImport {
                flight.clearImport()
            }
            if flight != settings.flight {
                settings.flight = flight
            }
        }
    }

    func isModified(_ value: Double) -> Bool {
        abs(value - defaultValue) > step * 0.5
    }

    func clamp(_ value: Double) -> Double {
        max(range.lowerBound, min(range.upperBound, value))
    }

    /// Snaps to `step`, landing bit-exactly on the default so presets still compare equal.
    func quantize(_ value: Double) -> Double {
        let snapped = clamp((value / step).rounded() * step)
        return abs(snapped - defaultValue) < step * 0.5 ? defaultValue : snapped
    }
}

// MARK: - Ruler Dial

/// Horizontal tick-mark scrubber in the style of the Photos editor: the ruler slides under a
/// fixed yellow needle. Dragging left raises the value, dragging right lowers it.
///
/// `value` follows the drag live, unless `spec.commitsOnSettle` is set: then the drag only updates
/// `pendingValue`, and `value` is written once when the finger lifts.
struct PhotosRulerDial: View {
    @Binding var value: Double
    @Binding var pendingValue: Double?
    let spec: EditorRulerSpec
    let label: String

    /// Unquantized value the current drag started from; re-based whenever the drag overshoots an end.
    @State private var dragBase: Double?
    /// Unquantized needle position while dragging, so the ruler glides between value steps.
    @State private var dragValue: Double?
    /// Resets even when the system cancels the gesture, unlike `onEnded`.
    @GestureState private var isDragging = false

    private static let pointsPerTick: CGFloat = 8

    var body: some View {
        ZStack {
            RulerTicks(
                value: dragValue ?? spec.clamp(value),
                range: spec.range,
                tick: spec.tick,
                majorEvery: spec.majorEvery,
                defaultValue: spec.defaultValue,
                pointsPerTick: Self.pointsPerTick
            )
            Capsule()
                .fill(Color.yellow)
                .frame(width: 2.5, height: 28)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .contentShape(Rectangle())
        .gesture(scrubGesture)
        .simultaneousGesture(
            TapGesture(count: 2).onEnded {
                EditorHaptics.selection.selectionChanged()
                withAnimation(.snappy(duration: 0.25)) {
                    value = spec.defaultValue
                }
            }
        )
        .onChange(of: isDragging) { _, dragging in
            if !dragging { endDrag() }
        }
        .accessibilityElement()
        .accessibilityLabel(label)
        .accessibilityValue(spec.format(pendingValue ?? value))
        .accessibilityAdjustableAction { direction in
            switch direction {
            case .increment: value = spec.quantize(value + spec.tick)
            case .decrement: value = spec.quantize(value - spec.tick)
            @unknown default: break
            }
        }
        .accessibilityAction(named: "Reset") { value = spec.defaultValue }
    }

    private var scrubGesture: some Gesture {
        DragGesture(minimumDistance: 2)
            .updating($isDragging) { _, state, _ in state = true }
            .onChanged { gesture in
                if dragBase == nil {
                    EditorHaptics.selection.prepare()
                }
                let base = dragBase ?? spec.clamp(value)
                let travel = Double(gesture.translation.width / Self.pointsPerTick) * spec.tick
                let position = spec.clamp(base - travel)
                // Re-base at the ends so reversing direction responds immediately.
                dragBase = position + travel
                let previous = dragValue ?? spec.clamp(value)
                dragValue = position

                let currentValue = pendingValue ?? value
                let newValue = spec.quantize(position)
                let reachedDefault = newValue == spec.defaultValue && spec.isModified(currentValue)
                if majorIndex(position) != majorIndex(previous) || reachedDefault {
                    EditorHaptics.selection.selectionChanged()
                    EditorHaptics.selection.prepare()
                }
                if spec.commitsOnSettle {
                    if pendingValue != newValue {
                        pendingValue = newValue
                    }
                } else if newValue != value {
                    value = newValue
                }
            }
            .onEnded { _ in endDrag() }
    }

    private func endDrag() {
        dragBase = nil
        guard let position = dragValue else { return }
        if spec.commitsOnSettle {
            value = spec.quantize(position)
            pendingValue = nil
        }
        // Settle from the free-gliding position onto the committed step.
        withAnimation(.snappy(duration: 0.15)) {
            dragValue = nil
        }
    }

    private func majorIndex(_ value: Double) -> Int {
        Int((value / (spec.tick * Double(spec.majorEvery)) + 1e-6).rounded(.down))
    }
}

// MARK: - Ruler Ticks

/// Draws only the ticks visible around `value`. Animatable so Reset slides the ruler into place.
@Animatable
private struct RulerTicks: View {
    var value: Double
    @AnimatableIgnored var range: ClosedRange<Double>
    @AnimatableIgnored var tick: Double
    @AnimatableIgnored var majorEvery: Int
    @AnimatableIgnored var defaultValue: Double
    @AnimatableIgnored var pointsPerTick: CGFloat

    var body: some View {
        Canvas { context, size in
            let center = size.width / 2
            let reach = Double(center / pointsPerTick) + 1
            let position = value / tick
            // Ticks sit on whole multiples of `tick`, so majors land on round values.
            let first = max((range.lowerBound / tick - 1e-6).rounded(.up), (position - reach).rounded(.up))
            let last = min((range.upperBound / tick + 1e-6).rounded(.down), (position + reach).rounded(.down))
            guard first <= last else { return }

            for index in Int(first)...Int(last) {
                let x = center + CGFloat(Double(index) - position) * pointsPerTick
                let isMajor = index.isMultiple(of: majorEvery)
                let height: CGFloat = isMajor ? 18 : 10
                let edgeFade = 1 - pow(min(1, abs(x - center) / max(1, center)), 2) * 0.85
                let rect = CGRect(x: x - 0.5, y: (size.height - height) / 2, width: 1, height: height)
                context.fill(
                    Path(rect),
                    with: .color(.white.opacity((isMajor ? 0.9 : 0.45) * edgeFade))
                )
            }

            // Small dot above the ruler marks the default value.
            let defaultX = center + CGFloat(defaultValue / tick - position) * pointsPerTick
            if defaultX > 0, defaultX < size.width {
                context.fill(
                    Path(ellipseIn: CGRect(x: defaultX - 2, y: 0, width: 4, height: 4)),
                    with: .color(.white.opacity(0.8))
                )
            }
        }
        .accessibilityHidden(true)
    }
}

// MARK: - Dial Button

/// Circular dial of one control in the carousel, ringed by its distance from the default.
struct EditorDialButton: View, Equatable {
    let control: EditorControl
    let progress: Double
    let isModified: Bool
    let isSelected: Bool
    let action: () -> Void

    /// Ignores `action`: it only captures the control and stable state storage. This keeps the
    /// untouched dials from re-rendering on every tick of a drag.
    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.control == rhs.control
            && lhs.progress == rhs.progress
            && lhs.isModified == rhs.isModified
            && lhs.isSelected == rhs.isSelected
    }

    var body: some View {
        Button(action: action) {
            VStack(spacing: 4) {
                ZStack {
                    Circle()
                        .fill(Color.white.opacity(isSelected ? 0.2 : 0.09))
                    Circle()
                        .strokeBorder(Color.white.opacity(isSelected ? 0.45 : 0.2), lineWidth: 2)
                    if isModified {
                        // Clockwise from 12 o'clock above the default, counter-clockwise below it.
                        Circle()
                            .inset(by: 1)
                            .trim(from: progress < 0 ? 1 + progress : 0, to: progress < 0 ? 1 : progress)
                            .stroke(Color.yellow, style: StrokeStyle(lineWidth: 2, lineCap: .round))
                            .rotationEffect(.degrees(-90))
                    }
                    Image(systemName: control.icon)
                        .font(.system(size: 18, weight: .medium))
                        .foregroundStyle(control.iconColor)
                }
                .frame(width: 46, height: 46)
                .overlay(alignment: .topTrailing) {
                    if isModified {
                        Circle()
                            .fill(Color.yellow)
                            .stroke(Color.black, lineWidth: 1.5)
                            .frame(width: 8, height: 8)
                    }
                }

                Text(control.shortLabel)
                    .font(.system(size: 10, weight: isSelected ? .semibold : .medium))
                    .foregroundStyle(isSelected ? Color.yellow : Color.white.opacity(0.7))
                    .multilineTextAlignment(.center)
                    .lineLimit(2)
                    .fixedSize()
            }
            .frame(width: 64, height: 76, alignment: .top)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(control.title)
        .accessibilityValue(isModified ? "Modified" : "Default")
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }
}

// MARK: - Haptics

@MainActor
private enum EditorHaptics {
    static let selection = UISelectionFeedbackGenerator()
}
