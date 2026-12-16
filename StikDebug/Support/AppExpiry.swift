import Foundation
import SwiftUI

/// When does this install of RouteSim stop working?
///
/// Apps installed with a free Apple ID (iloader / SideStore) carry a
/// provisioning profile that expires 7 days after installing. The profile
/// ships inside the app as `embedded.mobileprovision`.
enum AppExpiry {
    static let expirationDate: Date? = {
        guard let url = Bundle.main.url(forResource: "embedded", withExtension: "mobileprovision"),
              let data = try? Data(contentsOf: url) else { return nil }

        // The file is a signed blob; the readable part is a normal XML plist inside it.
        guard let start = data.range(of: Data("<?xml".utf8)),
              let end = data.range(of: Data("</plist>".utf8), in: start.lowerBound..<data.endIndex)
        else { return nil }

        let plistData = data.subdata(in: start.lowerBound..<end.upperBound)
        guard let plist = try? PropertyListSerialization.propertyList(from: plistData, format: nil)
                as? [String: Any]
        else { return nil }
        return plist["ExpirationDate"] as? Date
    }()

    /// "Noch 5 T 3 Std · bis 23.12., 14:10"
    static func label(remaining seconds: TimeInterval, expiry: Date) -> String {
        if seconds <= 0 { return "Abgelaufen – neu installieren" }

        let totalMinutes = Int(seconds / 60)
        let days = totalMinutes / (60 * 24)
        let hours = (totalMinutes / 60) % 24
        let minutes = totalMinutes % 60

        let left: String
        if days >= 1 {
            left = "Noch \(days) T \(hours) Std"
        } else if hours >= 1 {
            left = "Noch \(hours) Std \(minutes) Min"
        } else {
            left = "Noch \(minutes) Min"
        }
        return "\(left) · bis \(dateFormatter.string(from: expiry))"
    }

    /// Green while there is plenty of time, orange on the last 2 days, red on the last day.
    static func color(remaining seconds: TimeInterval) -> Color {
        if seconds <= 24 * 3600 { return .red }
        if seconds <= 2 * 24 * 3600 { return .orange }
        return .green
    }

    private static let dateFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "de_DE")
        f.dateFormat = "dd.MM., HH:mm"
        return f
    }()
}

/// Small line under the title that counts down until the app has to be reinstalled.
struct AppExpiryBadge: View {
    var body: some View {
        if let expiry = AppExpiry.expirationDate {
            TimelineView(.periodic(from: .now, by: 60)) { context in
                let remaining = expiry.timeIntervalSince(context.date)
                Text(AppExpiry.label(remaining: remaining, expiry: expiry))
                    .font(.caption2.bold())
                    .foregroundStyle(AppExpiry.color(remaining: remaining))
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
            }
        }
    }
}
