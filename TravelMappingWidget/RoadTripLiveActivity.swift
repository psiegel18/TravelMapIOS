import SwiftUI
import WidgetKit
import ActivityKit

// MARK: - Live Activity palette (design audit §13)
// The widget target can't see TMDesign (app target), so the brand hexes are
// defined locally. Live Activity surfaces are fixed-dark, so fixed hexes are correct.

private enum LAPalette {
    static let green = Color(tmwHex: 0x4FD69C)       // clinched / matching
    static let amber = Color(tmwHex: 0xF6B45A)       // paused
    static let amberDeep = Color(tmwHex: 0xE8912D)   // paused badge fill
    static let red = Color(tmwHex: 0xD6453E)         // recording
    static let gray = Color(tmwHex: 0x8A8A90)        // secondary labels
}

// MARK: - Units
// Distances arrive in meters; the app mirrors its units preference into the app
// group as "widgetUseMiles" (absent key = miles), same convention as the home widget.

private enum LAUnits {
    static var useMiles: Bool {
        (UserDefaults(suiteName: "group.com.psiegel18.TravelMapping")?
            .object(forKey: "widgetUseMiles") as? Bool) ?? true
    }

    static func distanceValue(_ meters: Double) -> String {
        let value = useMiles ? meters / 1609.344 : meters / 1000
        return String(format: "%.1f", value)
    }

    static var distanceLabel: String { useMiles ? "miles" : "km" }
    static var distanceAbbrev: String { useMiles ? "mi" : "km" }

    static func speedValue(_ mps: Double) -> String {
        let value = useMiles ? mps * 2.236936 : mps * 3.6
        return "\(max(0, Int(value.rounded())).formatted())"
    }

    static var speedLabel: String { useMiles ? "mph" : "km/h" }
}

// MARK: - Shared subviews

/// Pulsing REC capsule (amber PAUSED when paused). Live Activities render
/// out-of-process, so onAppear-driven repeating animations don't run; the pulse
/// uses `.symbolEffect(.pulse)` which the system animates in widget contexts.
/// Under Reduce Motion it degrades to a static dot.
private struct RecBadge: View {
    let isPaused: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        HStack(spacing: 5) {
            if isPaused {
                Image(systemName: "pause.fill")
                    .font(.system(size: 9, weight: .heavy))
                Text("PAUSED")
                    .font(.system(size: 12, weight: .heavy))
            } else {
                pulseDot
                Text("REC")
                    .font(.system(size: 12, weight: .heavy))
            }
        }
        .foregroundStyle(.white)
        .padding(.horizontal, 9)
        .padding(.vertical, 4)
        .background(
            (isPaused ? LAPalette.amberDeep : LAPalette.red).opacity(0.9),
            in: Capsule()
        )
        .accessibilityLabel(isPaused ? "Paused" : "Recording")
    }

    @ViewBuilder private var pulseDot: some View {
        if reduceMotion {
            Circle()
                .fill(.white)
                .frame(width: 8, height: 8)
        } else {
            Image(systemName: "circle.fill")
                .font(.system(size: 8))
                .foregroundStyle(.white)
                .symbolEffect(.pulse, options: .repeating)
        }
    }
}

/// Small status dot for the Dynamic Island (red pulse while recording).
private struct IslandPulseDot: View {
    let isPaused: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        if isPaused {
            Image(systemName: "pause.fill")
                .font(.system(size: 8, weight: .heavy))
                .foregroundStyle(LAPalette.amber)
        } else if reduceMotion {
            Circle()
                .fill(LAPalette.red)
                .frame(width: 7, height: 7)
        } else {
            Image(systemName: "circle.fill")
                .font(.system(size: 7))
                .foregroundStyle(LAPalette.red)
                .symbolEffect(.pulse, options: .repeating)
        }
    }
}

// MARK: - Lock screen banner

private struct LockScreenTripView: View {
    let tripName: String
    let state: RoadTripAttributes.ContentState
    let timerAnchor: Date

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            // Header: REC badge · trip name · timer
            HStack(spacing: 8) {
                RecBadge(isPaused: state.isPaused)
                Text(tripName)
                    .font(.system(size: 17, weight: .bold))
                    .foregroundStyle(.white)
                    .lineLimit(1)
                Spacer(minLength: 8)
                if state.isPaused {
                    Text("Paused")
                        .font(.system(size: 20, weight: .heavy, design: .monospaced))
                        .foregroundStyle(LAPalette.amber)
                } else {
                    Text(timerAnchor, style: .timer)
                        .font(.system(size: 22, weight: .heavy, design: .monospaced))
                        .monospacedDigit()
                        .foregroundStyle(.white)
                        .multilineTextAlignment(.trailing)
                        .minimumScaleFactor(0.7)
                        .frame(maxWidth: 104, alignment: .trailing)
                }
            }

            // "Now matching" strip (paused state replaces it, per spec)
            if state.isPaused {
                HStack(spacing: 8) {
                    Image(systemName: "pause.circle.fill")
                        .font(.system(size: 16))
                        .foregroundStyle(LAPalette.amber)
                    Text("Trip paused")
                        .font(.system(size: 15, weight: .bold))
                        .foregroundStyle(.white)
                    Spacer()
                    Text("\(state.matchedSegments.formatted()) matched")
                        .font(.system(size: 13, weight: .bold))
                        .foregroundStyle(LAPalette.gray)
                        .monospacedDigit()
                }
                .padding(.horizontal, 13)
                .padding(.vertical, 10)
                .background(.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 11, style: .continuous))
            } else if !state.currentRoad.isEmpty {
                HStack(spacing: 9) {
                    Image(systemName: "location.north.circle.fill")
                        .font(.system(size: 16))
                        .foregroundStyle(LAPalette.green)
                    // Route on one line, the segment on its own line below, so
                    // "KY884 → US231_S" isn't cut off. The matched count was a repeat of
                    // the stat below. Card padding/spacing keep the whole view under the
                    // 160 pt Live Activity cap, so the scale factors only act on width.
                    VStack(alignment: .leading, spacing: 1) {
                        Text(roadParts.name)
                            .font(.system(size: 15, weight: .bold))
                            .foregroundStyle(.white)
                            .lineLimit(1)
                            .minimumScaleFactor(0.8)
                        if let detail = roadParts.detail {
                            Text(detail)
                                .font(.system(size: 13, weight: .semibold))
                                .foregroundStyle(LAPalette.gray)
                                .lineLimit(1)
                                .minimumScaleFactor(0.7)
                                .accessibilityLabel(detail.replacingOccurrences(of: " → ", with: " to "))
                        }
                    }
                    Spacer(minLength: 0)
                }
                .accessibilityElement(children: .combine)
                .accessibilityLabel(roadParts.detail == nil
                    ? roadParts.name
                    : "Now matching \(roadParts.name), \(roadParts.detail!.replacingOccurrences(of: " → ", with: " to "))")
                .padding(.horizontal, 13)
                .padding(.vertical, 8)
                .background(
                    LAPalette.green.opacity(0.16),
                    in: RoundedRectangle(cornerRadius: 11, style: .continuous)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 11, style: .continuous)
                        .stroke(LAPalette.green.opacity(0.3), lineWidth: 1)
                )
            }

            // 3-up stats: distance · speed · segments
            HStack(spacing: 0) {
                statColumn(value: LAUnits.distanceValue(state.distanceMeters), label: LAUnits.distanceLabel)
                statDivider
                statColumn(value: LAUnits.speedValue(state.isPaused ? 0 : state.speedMps), label: LAUnits.speedLabel)
                statDivider
                statColumn(
                    value: "\(state.matchedSegments.formatted())",
                    label: "segments",
                    valueColor: LAPalette.green
                )
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .activityBackgroundTint(.black.opacity(0.8))
        .activitySystemActionForegroundColor(.white)
    }

    /// "FL I-95 · 12B → 13" → ("FL I-95", "12B → 13"); a status with no separator
    /// ("Resumed tracking") stays whole on the first line.
    private var roadParts: (name: String, detail: String?) {
        let parts = state.currentRoad.components(separatedBy: " · ")
        guard parts.count > 1 else { return (state.currentRoad, nil) }
        return (parts[0], parts.dropFirst().joined(separator: " · "))
    }

    private var statDivider: some View {
        Rectangle()
            .fill(.white.opacity(0.12))
            .frame(width: 1, height: 30)
    }

    private func statColumn(value: String, label: String, valueColor: Color = .white) -> some View {
        VStack(spacing: 2) {
            Text(value)
                .font(.system(size: 19, weight: .heavy))
                .monospacedDigit()
                .foregroundStyle(valueColor)
                .lineLimit(1)
                .minimumScaleFactor(0.7)
            Text(label)
                .font(.system(size: 11))
                .foregroundStyle(LAPalette.gray)
        }
        .frame(maxWidth: .infinity)
    }
}

// MARK: - Widget

/// Live-timer anchor derived from the trip's *active* elapsed time. Anchoring to
/// attributes.startDate would keep counting through pauses; this re-anchors on
/// every content update so paused stretches are excluded.
private func timerAnchor(_ state: RoadTripAttributes.ContentState) -> Date {
    Date(timeIntervalSinceNow: -state.elapsedTime)
}

struct RoadTripLiveActivity: Widget {
    /// iOS 18+ adds the `.small` family, which CarPlay and the Apple Watch Smart Stack use.
    /// Without it CarPlay showed the compact island views — a wrapped timer and a bare
    /// segment count with no hint of what it counted. (An opaque result may differ per
    /// `#available` branch; the bundle builder can't express "below iOS 18".)
    var body: some WidgetConfiguration {
        if #available(iOS 18.0, *) {
            return ActivityConfiguration(for: RoadTripAttributes.self) { context in
                FamilyAwareTripView(
                    tripName: context.attributes.tripName,
                    state: context.state,
                    timerAnchor: timerAnchor(context.state)
                )
            } dynamicIsland: { context in
                roadTripDynamicIsland(context)
            }
            .supplementalActivityFamilies([.small])
        } else {
            return ActivityConfiguration(for: RoadTripAttributes.self) { context in
                LockScreenTripView(
                    tripName: context.attributes.tripName,
                    state: context.state,
                    timerAnchor: timerAnchor(context.state)
                )
            } dynamicIsland: { context in
                roadTripDynamicIsland(context)
            }
        }
    }
}

@available(iOS 18.0, *)
private struct FamilyAwareTripView: View {
    let tripName: String
    let state: RoadTripAttributes.ContentState
    let timerAnchor: Date
    @Environment(\.activityFamily) private var family

    var body: some View {
        switch family {
        case .small:
            SmallTripView(state: state, timerAnchor: timerAnchor)
        default:
            LockScreenTripView(tripName: tripName, state: state, timerAnchor: timerAnchor)
        }
    }
}

// MARK: - Small (CarPlay / Watch Smart Stack)

/// Glanceable while driving: timer and distance, the route being matched in large type,
/// and what the number counts spelled out.
private struct SmallTripView: View {
    let state: RoadTripAttributes.ContentState
    let timerAnchor: Date

    /// `currentRoad` is "FL I-95 · 12B → 13" while matching; anything without the
    /// separator is a status ("Paused (stationary)", "Resumed tracking", older builds)
    /// The final update ("Trip ended") keeps isPaused false; treat it as stopped
    private var isStopped: Bool { state.isPaused || state.currentRoad == "Trip ended" }

    private var route: (name: String, detail: String)? {
        guard !isStopped else { return nil }
        let parts = state.currentRoad.components(separatedBy: " · ")
        guard parts.count > 1 else { return nil }
        return (parts[0], parts.dropFirst().joined(separator: " · "))
    }

    private var status: String {
        if state.currentRoad == "Trip ended" { return "Trip ended" }
        if state.isPaused { return "Trip paused" }
        return state.currentRoad.isEmpty ? "Finding your route…" : state.currentRoad
    }

    // Three rows: fits the Watch Smart Stack (~70 pt) as well as CarPlay
    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 6) {
                IslandPulseDot(isPaused: isStopped)
                if isStopped {
                    // Frozen time when stopped; row 2 says why
                    Text(Duration.seconds(state.elapsedTime).formatted(.time(pattern: .hourMinuteSecond)))
                        .font(.system(size: 16, weight: .heavy, design: .monospaced))
                        .monospacedDigit()
                        .foregroundStyle(LAPalette.amber)
                        .lineLimit(1)
                        .minimumScaleFactor(0.7)
                } else {
                    Text(timerAnchor, style: .timer)
                        .font(.system(size: 16, weight: .heavy, design: .monospaced))
                        .monospacedDigit()
                        .lineLimit(1)
                        .minimumScaleFactor(0.7)
                }
                Spacer(minLength: 4)
                Text("\(LAUnits.distanceValue(state.distanceMeters)) \(LAUnits.distanceAbbrev)")
                    .font(.system(size: 13, weight: .bold))
                    .monospacedDigit()
                    .foregroundStyle(LAPalette.gray)
                    .lineLimit(1)
            }

            Text(route?.name ?? status)
                .font(.system(size: 16, weight: route == nil ? .semibold : .bold))
                .foregroundStyle(route == nil ? LAPalette.gray : LAPalette.green)
                .lineLimit(1)
                .minimumScaleFactor(0.75)

            HStack(spacing: 6) {
                if let detail = route?.detail {
                    Text(detail)
                        .foregroundStyle(LAPalette.gray)
                        .lineLimit(1)
                        .layoutPriority(-1)
                        .accessibilityLabel(detail.replacingOccurrences(of: " → ", with: " to "))
                }
                Spacer(minLength: 4)
                Text("\(state.matchedSegments.formatted()) segment\(state.matchedSegments == 1 ? "" : "s")")
                    .monospacedDigit()
                    .foregroundStyle(.white.opacity(0.85))
                    .lineLimit(1)
            }
            .font(.system(size: 12, weight: .semibold))
        }
        .foregroundStyle(.white)
        .padding(.horizontal, 4)
        .activityBackgroundTint(.black.opacity(0.8))
    }
}

// MARK: - Dynamic Island

private func roadTripDynamicIsland(_ context: ActivityViewContext<RoadTripAttributes>) -> DynamicIsland {
    DynamicIsland {
        // Expanded view
        DynamicIslandExpandedRegion(.leading) {
            HStack(spacing: 5) {
                IslandPulseDot(isPaused: context.state.isPaused)
                Text(context.attributes.tripName)
                    .font(.system(size: 14, weight: .bold))
                    .lineLimit(1)
            }
        }

        DynamicIslandExpandedRegion(.trailing) {
            if context.state.isPaused {
                Text("Paused")
                    .font(.system(size: 16, weight: .heavy, design: .monospaced))
                    .foregroundStyle(LAPalette.amber)
            } else {
                Text(timerAnchor(context.state), style: .timer)
                    .font(.system(size: 20, weight: .heavy, design: .monospaced))
                    .monospacedDigit()
                    .multilineTextAlignment(.trailing)
                    .minimumScaleFactor(0.7)
                    .frame(maxWidth: 88, alignment: .trailing)
            }
        }

        DynamicIslandExpandedRegion(.bottom) {
            HStack {
                if context.state.isPaused {
                    Text("Trip paused")
                        .font(.system(size: 14, weight: .bold))
                        .foregroundStyle(LAPalette.amber)
                } else if !context.state.currentRoad.isEmpty {
                    Text(context.state.currentRoad)
                        .font(.system(size: 14, weight: .bold))
                        .lineLimit(1)
                        .minimumScaleFactor(0.75)
                } else {
                    Text("Recording")
                        .font(.system(size: 14, weight: .bold))
                        .foregroundStyle(LAPalette.gray)
                }
                Spacer()
                Text("\(context.state.matchedSegments.formatted()) seg · \(LAUnits.distanceValue(context.state.distanceMeters)) \(LAUnits.distanceAbbrev)")
                    .font(.system(size: 14, weight: .heavy))
                    .monospacedDigit()
                    .foregroundStyle(LAPalette.green)
            }
        }

    } compactLeading: {
        if context.state.isPaused {
            Image(systemName: "pause.fill")
                .foregroundStyle(LAPalette.amber)
        } else {
            // One line: past an hour "1:09:35" outgrew the 58 pt frame and the
            // seconds wrapped (seen in CarPlay before the .small layout existed)
            Text(timerAnchor(context.state), style: .timer)
                .font(.system(size: 14, weight: .heavy, design: .monospaced))
                .monospacedDigit()
                .multilineTextAlignment(.trailing)
                .lineLimit(1)
                .minimumScaleFactor(0.6)
                .frame(maxWidth: 64)
        }

    } compactTrailing: {
        HStack(spacing: 3) {
            IslandPulseDot(isPaused: context.state.isPaused)
            Text("\(context.state.matchedSegments.formatted())")
                .font(.system(size: 14, weight: .bold))
                .monospacedDigit()
                .foregroundStyle(LAPalette.green)
        }

    } minimal: {
        IslandPulseDot(isPaused: context.state.isPaused)
    }
}
