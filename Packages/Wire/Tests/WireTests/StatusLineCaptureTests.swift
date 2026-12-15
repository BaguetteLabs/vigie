import Foundation
import Testing

@testable import Wire

@Suite struct StatusLineCaptureTests {
    @Test func accountIDsAreSlugs() {
        for good in ["default", "work", "work-2", "a", String(repeating: "a", count: 32)] {
            #expect(StatusLineCapture.isValidAccountID(good))
        }
        for bad in ["", "Work", "../x", "a/b", "9a", "-a", "a b", String(repeating: "a", count: 33), "é"] {
            #expect(!StatusLineCapture.isValidAccountID(bad))
        }
    }

    @Test func fileLivesUnderTheStatusLineFolderOfTheFlavor() throws {
        let support = URL(fileURLWithPath: "/tmp/vigie-wire-sl", isDirectory: true)
        let dev = AppEnvironment(flavor: .dev, applicationSupportURL: support)
        #expect(dev.statusLineDirectory == support.appendingPathComponent("statusline", isDirectory: true))
        #expect(dev.statusLineFileURL(account: "work")?.path == "/tmp/vigie-wire-sl/statusline/work.json")
        #expect(dev.statusLineFileURL(account: "../x") == nil)
        let release = AppEnvironment(flavor: .release)
        #expect(release.statusLineDirectory.path.hasSuffix("/Vigie/statusline"))
        #expect(AppEnvironment(flavor: .dev).statusLineDirectory.path.hasSuffix("/Vigie Dev/statusline"))
    }

    @Test func extractionKeepsOnlyKnownMembers() throws {
        let json = try JSONDecoder().decode(
            JSONValue.self,
            from: Data(
                #"{"cwd":"/x","rate_limits":{"five_hour":{"used_percentage":1,"resets_at":2,"x":3},"junk":{"a":1},"spend_limit":{"used":4,"deep":{"a":1}}}}"#
                    .utf8))
        let limits = try #require(StatusLineCapture.extractRateLimits(from: json))
        #expect(
            limits
                == .object([
                    "five_hour": .object(["used_percentage": .number(1), "resets_at": .number(2)]),
                    "spend_limit": .object(["used": .number(4)]),
                ]))
    }

    @Test func noWindowMeansNothingToCapture() throws {
        for text in [
            #"{}"#, #"{"rate_limits":{}}"#, #"{"rate_limits":{"spend_limit":{"used":1}}}"#, #"{"rate_limits":[]}"#,
            #"{"rate_limits":{"five_hour":{"used_percentage":"a"}}}"#,
        ] {
            let json = try JSONDecoder().decode(JSONValue.self, from: Data(text.utf8))
            #expect(StatusLineCapture.extractRateLimits(from: json) == nil)
        }
    }
}
