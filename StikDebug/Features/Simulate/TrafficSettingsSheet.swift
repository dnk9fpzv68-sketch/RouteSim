import SwiftUI

/// "Verkehr & GPS": how much traffic there is and how much the GPS wobbles.
/// Every slider goes from "nichts" (left) to "viel" (right). Changes apply right away.
struct TrafficSettingsSheet: View {
    @ObservedObject var vm: SimulateViewModel
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Picker("Tageszeit", selection: $vm.dayNightMode) {
                        ForEach(DayNightMode.allCases) { mode in
                            Text(mode.title).tag(mode)
                        }
                    }
                    .pickerStyle(.segmented)

                    if TrafficSettingsStore.isNightNow {
                        Label("Nachtmodus ist gerade an", systemImage: "moon.stars.fill")
                            .font(.footnote.bold())
                            .foregroundStyle(.indigo)
                    }
                } header: {
                    Text("Tageszeit")
                } footer: {
                    Text("Nachts ist kaum was los: kein Stau, kein Rückstau und weniger rote Ampeln. \"Auto\" schaltet von 22 bis 6 Uhr von selbst auf Nacht.")
                }

                Section {
                    levelSlider(
                        title: "Rote Ampeln",
                        icon: "light.beacon.max",
                        value: $vm.trafficRedLights,
                        hint: "Wie oft eine Ampel rot ist."
                    )
                    levelSlider(
                        title: "Rückstau vor Ampeln",
                        icon: "car.rear.and.tire.marks",
                        value: $vm.trafficQueues,
                        hint: "Autos vor dir an der roten Ampel. Bei langem Stau manchmal erst bei der nächsten Grünphase drüber."
                    )
                    levelSlider(
                        title: "Stau",
                        icon: "car.2.fill",
                        value: $vm.trafficJams,
                        hint: "Zähflüssiger Verkehr oder Stop-and-go, meistens auf schnellen Straßen. Ganz rechts ungefähr alle 5 Minuten."
                    )
                    levelSlider(
                        title: "Tempo schwankt",
                        icon: "speedometer",
                        value: $vm.paceVariation,
                        hint: "Ab und zu kurz etwas langsamer als eingestellt, wie ein echter Fahrer, und dann sanft wieder hoch. Mittel: bei 50 km/h mal ca. 41–46 km/h. Ganz rechts höchstens ein Viertel langsamer."
                    )
                } header: {
                    Text("Verkehr (nur Drive)")
                } footer: {
                    if TrafficSettingsStore.isNightNow {
                        Text("Gerade ist Nacht: Stau und Rückstau sind aus, egal wo die Regler stehen.")
                    }
                }

                Section {
                    levelSlider(
                        title: "GPS-Wackeln im Stand",
                        icon: "dot.radiowaves.left.and.right",
                        value: $vm.gpsWobble,
                        hint: "Der Punkt wandert im Stand langsam ein paar Meter hin und her, wie bei einem echten Handy. Ganz rechts ungefähr 10 m."
                    )
                } header: {
                    Text("GPS")
                } footer: {
                    Text("Gilt für Hold, Pause und beim Warten an Ampeln oder im Stau.")
                }
            }
            .navigationTitle("Verkehr & GPS")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Fertig") { dismiss() }
                }
            }
        }
        .presentationDetents([.medium, .large])
    }

    private func levelSlider(
        title: String,
        icon: String,
        value: Binding<Double>,
        hint: String
    ) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Label(title, systemImage: icon)
                    .font(.subheadline.bold())
                Spacer()
                Text(Self.levelName(value.wrappedValue))
                    .font(.caption.bold())
                    .foregroundStyle(.secondary)
            }
            HStack(spacing: 8) {
                Text("nichts")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                Slider(value: value, in: 0...1, step: 0.05)
                Text("viel")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
            Text(hint)
                .font(.caption2)
                .foregroundStyle(.secondary)
        }
        .padding(.vertical, 4)
    }

    private static func levelName(_ value: Double) -> String {
        switch value {
        case ..<0.01: return "aus"
        case ..<0.25: return "wenig"
        case ..<0.5:  return "mäßig"
        case ..<0.75: return "viel"
        default:      return "sehr viel"
        }
    }
}
