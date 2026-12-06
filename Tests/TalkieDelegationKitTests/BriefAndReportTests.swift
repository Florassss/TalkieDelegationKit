import XCTest
@testable import TalkieDelegationKit

final class BriefAndReportTests: XCTestCase {
    func testBriefRendersAndParsesBack() {
        let brief = Brief(title: "Fix login", intent: "Return people to where they came from.",
                          doneWhen: ["Sign-in from /settings returns there", "Auth tests pass"],
                          owns: ["src/auth/", "tests/auth/"], mustNot: ["Change the cookie format"],
                          context: "Issue #42.")
        let parsed = Brief.parse(brief.rendered())
        XCTAssertEqual(parsed, brief)
    }

    func testUnlabeledTextBecomesIntent() {
        let parsed = Brief.parse("Make the build faster")
        XCTAssertEqual(parsed.intent, "Make the build faster")
        XCTAssertEqual(parsed.title, "Make the build faster")
    }

    func testBriefWarnings() {
        XCTAssertEqual(Brief(title: "x", intent: "").warnings.count, 2)
        XCTAssertTrue(Brief(title: "x", intent: "y", doneWhen: ["z"]).warnings.isEmpty)
    }

    func testReportParsesAllFieldsWithMarkdown() {
        let text = """
            I made the change.

            **Outcome:** Login now redirects back.
            - Changed: src/auth/redirect.ts, commit abc123
            Checked: ran `npm test`, 42 passed
            Needs you: nothing
            Noticed: the logout path has the same bug
            and so does signup.
            """
        let report = Report.parse(text)
        XCTAssertEqual(report.outcome, "Login now redirects back.")
        XCTAssertEqual(report.changed, "src/auth/redirect.ts, commit abc123")
        XCTAssertEqual(report.checked, "ran `npm test`, 42 passed")
        XCTAssertNil(report.needsYou)
        XCTAssertEqual(report.noticed, "the logout path has the same bug\nand so does signup.")
        XCTAssertFalse(report.isWaitingOnPerson)
        XCTAssertTrue(report.isStructured)
    }

    func testNeedsYouVariantsThatMeanNone() {
        for none in ["nothing", "None.", "n/a", "- nothing to decide", "\"none\"", "Nothing needed right now"] {
            XCTAssertNil(Report.parse("Outcome: done\nNeeds you: \(none)").needsYou, none)
        }
        XCTAssertEqual(Report.parse("Outcome: half done\nNeeds you: Keep the old API or drop it?").needsYou,
                       "Keep the old API or drop it?")
    }

    func testUnstructuredMessageBecomesOutcome() {
        let report = Report.parse("All done, tests pass.")
        XCTAssertEqual(report.outcome, "All done, tests pass.")
        XCTAssertNil(report.needsYou)
    }
}
