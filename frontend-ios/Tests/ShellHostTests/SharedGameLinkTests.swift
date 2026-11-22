import Foundation
import Testing
@testable import ShellHost

@Suite struct SharedGameLinkTests {
    private let fragment = String(repeating: "a", count: 64) + "." + String(repeating: "b", count: 64) + ".1024"

    @Test func wrapsBothTransportsWithoutChangingTheInvitation() throws {
        let origins = ["http://192.168.1.4:3396", "https://synthetic-link.trycloudflare.com"]
        for origin in origins {
            let raw = try #require(URL(string: origin + "/framework-share/1#" + fragment))
            let opened = try SharedGameLink.wrap(raw)
            #expect(SharedGameLink.isAppLink(opened))
            #expect(try SharedGameLink.invitation(from: opened) == raw)
            #expect(try SharedGameLink.invitation(from: raw) == raw)
        }
    }

    @Test func rejectsMalformedWrappersAndDoesNotConsumeLaunchLinks() throws {
        let raw = try #require(URL(string: "http://192.168.1.4:3396/framework-share/1#" + fragment))
        let valid = try SharedGameLink.wrap(raw)
        let duplicates = try #require(URL(string: valid.absoluteString + "&url=https://example.com"))
        #expect(throws: FrameworkShareError.self) { try SharedGameLink.invitation(from: duplicates) }
        let loopback = try #require(URL(string: "http://127.0.0.1:3396/framework-share/1#" + fragment))
        #expect(throws: FrameworkShareError.self) { try SharedGameLink.invitation(from: loopback) }
        let launch = try #require(URL(string: "nx2apple://launch?id=01007EF00011E000"))
        #expect(!SharedGameLink.isAppLink(launch))
        #expect(throws: FrameworkShareError.self) { try SharedGameLink.invitation(from: launch) }
    }
}
