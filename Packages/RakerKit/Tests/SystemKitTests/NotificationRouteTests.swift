import Foundation
import Testing
@testable import SystemKit

@Suite("Notification routes")
struct NotificationRouteTests {
    @Test("A route travels in a notification's userInfo and comes back the same")
    func roundTrip() {
        let routes: [NotificationRoute] = [
            .mainWindow,
            .leftovers(appName: "Slack", bundleID: "com.tinyspeck.slackmacgap", trashedPath: "/Users/test/.Trash/Slack.app"),
            .leftovers(appName: "Bare", bundleID: nil, trashedPath: "/Users/test/.Trash/Bare.app"),
            .scan(path: "/Users/test"),
            .scan(path: "/"),
            .whatGrew(folder: "/Users/test/Library/Caches"),
        ]
        for route in routes {
            let userInfo: [AnyHashable: Any] = route.userInfo
            #expect(NotificationRoute(userInfo: userInfo) == route)
        }
    }

    @Test("A notification without a route, such as the low-space alert, has none")
    func noRoute() {
        #expect(NotificationRoute(userInfo: [:]) == nil)
        #expect(NotificationRoute(userInfo: ["raker.route": "not json"]) == nil)
    }
}
