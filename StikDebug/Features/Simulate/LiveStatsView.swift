import SwiftUI

struct LiveStatsView: View {
    let stats: RouteStats

    var body: some View {
        VStack(spacing: 2) {
            statsRow
            if !stats.mapStatus.isEmpty {
                Text(stats.mapStatus)
                    .font(.caption2)
                    .foregroundStyle(stats.mapDataMissing ? .red : .secondary)
                    .lineLimit(2)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 8)
            }
        }
    }

    private var statsRow: some View {
        HStack(spacing: 0) {
            statCell(
                value: String(format: "%.0f", stats.speedKmh),
                unit: "km/h",
                icon: "speedometer"
            )
            Divider().frame(height: 32)
            if let waitingAt = stats.waitingAt, stats.waitRemaining > 0 {
                statCell(
                    value: String(format: "%.0fs", stats.waitRemaining.rounded(.up)),
                    unit: waitingAt == .signal ? "red light" : "stop sign",
                    icon: "exclamationmark.octagon"
                )
            } else if stats.inTrafficJam {
                statCell(
                    value: "\(Int((stats.jamRemaining / 60).rounded(.up))) min",
                    unit: "traffic jam",
                    icon: "car.2.fill"
                )
            } else if stats.showsTrafficInfo && stats.mapLoading {
                statCell(
                    value: "…",
                    unit: "Ampeln laden",
                    icon: "arrow.triangle.2.circlepath"
                )
            } else if stats.showsTrafficInfo && stats.mapDataMissing {
                statCell(
                    value: "–",
                    unit: "keine Ampeln",
                    icon: "exclamationmark.triangle"
                )
            } else if stats.showsTrafficInfo {
                statCell(
                    value: "\(stats.lightsAhead)",
                    unit: "Ampeln vor dir",
                    icon: "light.beacon.max"
                )
            } else {
                statCell(
                    value: String(format: "%.0f°", stats.course),
                    unit: "course",
                    icon: "arrow.up.circle"
                )
            }
            Divider().frame(height: 32)
            statCell(
                value: formatDistance(stats.odometer),
                unit: "travelled",
                icon: "figure.walk"
            )
            Divider().frame(height: 32)
            statCell(
                value: String(format: "%.0f%%", stats.progress * 100),
                unit: "complete",
                icon: "percent"
            )
        }
        .padding(.vertical, 8)
        .frame(maxWidth: .infinity)
        .background(Color(.systemBackground).opacity(0.01))
    }

    private func statCell(value: String, unit: String, icon: String) -> some View {
        VStack(spacing: 2) {
            Image(systemName: icon)
                .font(.caption2)
                .foregroundStyle(.secondary)
            Text(value)
                .font(.system(.body, design: .monospaced).bold())
            Text(unit)
                .font(.caption2)
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity)
    }

    private func formatDistance(_ m: Double) -> String {
        if m >= 1000 { return String(format: "%.2fkm", m / 1000) }
        return String(format: "%.0fm", m)
    }
}

#Preview {
    LiveStatsView(stats: RouteStats(
        speedMps: 13.4,
        course: 245,
        odometer: 3400,
        totalDistance: 10000,
        elapsed: 254,
        progress: 0.34,
        eta: 493
    ))
}
