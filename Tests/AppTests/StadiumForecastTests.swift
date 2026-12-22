@testable import App
import XCTest

final class StadiumForecastTests: XCTestCase {
    func testForecastUsesTheRequestedHourInsteadOfTheLastAvailableHour() {
        let hours = [3600, 7200, 10800]
        XCTAssertEqual(Stadium.forecastIndex(times: hours, at: Date(timeIntervalSince1970: 7500)), 1)
        XCTAssertEqual(Stadium.forecastIndex(times: hours, at: Date(timeIntervalSince1970: 3599)), nil)
        XCTAssertEqual(Stadium.forecastIndex(times: hours, at: Date(timeIntervalSince1970: 14400)), nil)
        XCTAssertNil(Stadium.forecastIndex(times: [], at: Date(timeIntervalSince1970: 7200)))
    }
}
