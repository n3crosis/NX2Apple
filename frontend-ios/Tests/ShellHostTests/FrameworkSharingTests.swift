import Foundation
import Testing
@testable import ShellHost

struct FrameworkSharingTests {
    private let token = String(repeating: "a", count: 64)
    private let digest = String(repeating: "b", count: 64)

    @Test func localInvitationSeparatesCredentialsFromTheRequestAddress() throws {
        let url = try #require(URL(string: "http://192.168.1.7:8301/framework-share/1#\(token).\(digest).1048577"))
        let parsed = try FrameworkShareInvitation(url: url)
        #expect(parsed.external == false)
        #expect(parsed.address.fragment == nil)
        #expect(parsed.address.path == "/framework-share/1")
        #expect(parsed.token == token)
        #expect(parsed.checksum == digest)
        #expect(parsed.size == 1048577)
    }

    @Test func externalInvitationsRequireExplicitOptInAndTheExactOrigin() throws {
        let suffix = "/framework-share/1#\(token).\(digest).42"
        let valid = try #require(URL(string: "https://word-word.trycloudflare.com" + suffix))
        #expect(throws: FrameworkShareError.invitation) { try FrameworkShareInvitation(url: valid) }
        #expect(try FrameworkShareInvitation(url: valid, allowExternal: true).external)
        for origin in [
            "https://word.trycloudflare.com.invalid", "https://a.b.trycloudflare.com",
            "https://word.trycloudflare.com:8443", "https://oops@word.trycloudflare.com",
            "http://8.8.8.8:8301", "http://127.0.0.1:8301", "http://example.com:8301"
        ] {
            let url = try #require(URL(string: origin + suffix))
            #expect(throws: FrameworkShareError.invitation) {
                try FrameworkShareInvitation(url: url, allowExternal: true)
            }
        }
    }

    @Test func malformedClaimsNeverReachTheReceiver() throws {
        let base = "http://10.12.5.8:8301/framework-share/1"
        for tail in [
            "#\(token).\(digest).0", "#\(token).\(digest).01", "#\(token).\(digest).68719476737",
            "#short.\(digest).42", "?redirect=1#\(token).\(digest).42", "#\(token).\(digest).42.extra"
        ] {
            let url = try #require(URL(string: base + tail))
            #expect(throws: FrameworkShareError.invitation) { try FrameworkShareInvitation(url: url) }
        }
    }

    @Test func receiveDoesNotReplaceAnExistingDestination() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: folder) }
        let destination = folder.appendingPathComponent("kept.zip")
        let original = Data([1, 2, 3])
        try original.write(to: destination)
        let url = try #require(URL(string: "https://word.trycloudflare.com/framework-share/1#\(token).\(digest).42"))
        // This must fail before any request, even for an explicitly allowed origin.
        await #expect(throws: FrameworkShareError.destination) {
            try await FrameworkShareClient.receive(invitation: url, into: destination, allowExternal: true)
        }
        #expect(try Data(contentsOf: destination) == original)
    }
}
