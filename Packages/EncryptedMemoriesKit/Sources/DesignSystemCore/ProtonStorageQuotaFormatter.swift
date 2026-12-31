import Foundation

/// Formats quota bytes using Proton's 1024-based GB and TB units.
public enum ProtonStorageQuotaFormatter {
    public struct Presentation: Equatable, Sendable {
        public let used: String
        public let maximum: String
    }

    private static let gibibyte = Int64(1_073_741_824)
    private static let tebibyte = Int64(1_099_511_627_776)

    public static func presentation(
        usedBytes: Int64,
        maximumBytes: Int64,
        locale: Locale = .current
    ) -> Presentation {
        let formatter = NumberFormatter()
        formatter.locale = locale
        formatter.numberStyle = .decimal
        formatter.roundingMode = .halfUp
        formatter.maximumSignificantDigits = 1
        return Presentation(
            used: format(usedBytes, fractionDigits: 2), maximum: format(maximumBytes, fractionDigits: 1))

        func format(_ bytes: Int64, fractionDigits: Int) -> String {
            formatter.maximumFractionDigits = fractionDigits
            let usesTerabytes = bytes >= tebibyte || (bytes == 0 && maximumBytes >= tebibyte)
            let value = Double(bytes) / Double(usesTerabytes ? tebibyte : gibibyte)
            let unit = usesTerabytes ? "TB" : "GB"
            formatter.usesSignificantDigits = value > 0 && value < 0.05
            let number = formatter.string(from: NSNumber(value: value)) ?? String(value)
            return "\(number) \(unit)"
        }
    }
}
