@testable import App
import XCTVapor

final class RouteParameterTests: XCTestCase {
    func testSharedRoutePrefixesUseConsistentParameterNames() throws {
        let app = Application(.testing)
        defer { app.shutdown() }
        try routes(app)

        // RoutingKit traps on mismatched names when Vapor creates its responder.
        var names: [String: String] = [:]
        for route in app.routes.all {
            var prefix = route.method.rawValue
            for component in route.path {
                if case .parameter(let name) = component {
                    prefix += "/:"
                    XCTAssertEqual(names[prefix, default: name], name, "Conflicting parameters at \(prefix) in \(route)")
                    names[prefix] = name
                } else {
                    prefix += "/\(component)"
                }
            }
        }
    }
}
