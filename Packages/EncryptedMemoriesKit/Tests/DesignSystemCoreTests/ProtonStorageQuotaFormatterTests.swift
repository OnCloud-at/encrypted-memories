import DesignSystemCore
import Foundation
import Testing

struct ProtonStorageQuotaFormatterTests {
    @Test func aNearlyFullQuotaStillShowsRoomInTheUsedAmount() {
        let gibibyte = Int64(1_073_741_824)
        let locale = Locale(identifier: "en_US_POSIX")
        let maximum = 3_072 * gibibyte
        let almostFull = ProtonStorageQuotaFormatter.presentation(
            usedBytes: 3_032 * gibibyte, maximumBytes: maximum, locale: locale)
        let small = ProtonStorageQuotaFormatter.presentation(
            usedBytes: gibibyte, maximumBytes: maximum, locale: locale)

        #expect(almostFull.used == "2.96 TB")
        #expect(almostFull.maximum == "3 TB")
        #expect(small.used == "1 GB")
    }
}
