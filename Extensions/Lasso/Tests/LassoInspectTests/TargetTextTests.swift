import CoreGraphics
import XCTest
import LassoCore
@testable import LassoInspect

final class TargetTextTests: XCTestCase {
    // MARK: Cleaning screen text

    func testCleanStripsControlCharactersBreaksAndInvisibles() {
        XCTAssertEqual(TargetText.clean("Save\nPlan\t now\u{0007}"), "Save Plan now")
        XCTAssertEqual(TargetText.clean("abc\u{202E}def\u{200B}g\u{2066}h\u{FEFF}"), "abcdefgh")
        XCTAssertEqual(TargetText.clean("  a  \r\n  b  "), "a b")
        XCTAssertEqual(TargetText.clean("line\u{2028}sep"), "line sep")
        XCTAssertNil(TargetText.clean("  \n\t "))
        XCTAssertNil(TargetText.clean(nil))
        XCTAssertNil(TargetText.clean("\u{200B}\u{202E}"))
    }

    func testCleanTruncatesByCharacterWithEllipsis() {
        let long = String(repeating: "ab ", count: 100)
        let cut = TargetText.clean(long, limit: 20)!
        XCTAssertLessThanOrEqual(cut.count, 20)
        XCTAssertTrue(cut.hasSuffix("…"))
        // Never splits an emoji.
        let emoji = String(repeating: "👩‍💻", count: 30)
        let cutEmoji = TargetText.clean(emoji, limit: 5)!
        XCTAssertEqual(cutEmoji, "👩‍💻👩‍💻👩‍💻👩‍💻…")
    }

    // MARK: Addresses

    func testSafeURLRedactsTokensAndCredentials() {
        XCTAssertEqual(TargetText.safeURL("https://user:pw@acme.com/a?tab=pro&token=s3cr3t&session_id=9#x"),
                       "https://acme.com/a?tab=pro&token=%E2%80%A6&session_id=%E2%80%A6#x")
        XCTAssertEqual(TargetText.safeURL("https://app.acme.com/cb#access_token=abc&scope=read"),
                       "https://app.acme.com/cb#access_token=%E2%80%A6&scope=read")
        XCTAssertEqual(TargetText.safeURL("https://acme.com/login?code=123&next=/home"),
                       "https://acme.com/login?code=%E2%80%A6&next=/home")
        XCTAssertEqual(TargetText.safeURL("https://acme.com/pricing"), "https://acme.com/pricing")
        XCTAssertLessThanOrEqual(TargetText.safeURL("data:image/png;base64," + String(repeating: "A", count: 500))!.count, 40)
    }

    func testDisplayURLShowsFilesAsPaths() {
        let home = NSHomeDirectory()
        XCTAssertEqual(TargetText.displayURL("file://\(home)/Code/App/Settings.swift"), "~/Code/App/Settings.swift")
        XCTAssertEqual(TargetText.displayURL("https://acme.com/?key=abc"), "https://acme.com/?key=%E2%80%A6")
    }

    // MARK: Class names

    func testMeaningfulClassesDropUtilitiesAndHashes() {
        let classes = ["btn", "btn-primary", "px-4", "md:hidden", "flex", "css-1q2w3e", "sc-bdVaJa", "jsx-1234",
                       "items-center", "pricing-card", "w-[200px]", "text-sm", "nav-link", "nav-link", "x1n2onr6"]
        XCTAssertEqual(TargetText.meaningfulClasses(classes), ["btn", "btn-primary", "pricing-card", "nav-link"])
    }

    // MARK: Formatting

    private let button = UIElementInfo(role: "AXButton", roleDescription: "button", label: "Start free trial",
                                       domID: "cta-trial", domClasses: ["btn", "btn-primary", "px-4"],
                                       frame: CGRect(x: 10, y: 10, width: 160, height: 40))

    func testDescribeElement() {
        XCTAssertEqual(TargetText.describe(button), "button \"Start free trial\" (#cta-trial, .btn .btn-primary)")
        let link = UIElementInfo(role: "AXLink", roleDescription: "link", label: "Pricing", domID: "nav-pricing",
                                 domClasses: ["nav-link"], url: "https://acme.com/pricing", frame: .zero)
        XCTAssertEqual(TargetText.describe(link), "link \"Pricing\" (#nav-pricing, .nav-link) → https://acme.com/pricing")
        let field = UIElementInfo(role: "AXTextField", roleDescription: "text field", label: "Email",
                                  value: "jane@acme.com", frame: .zero)
        XCTAssertEqual(TargetText.describe(field), "text field \"Email\" = \"jane@acme.com\"")
        let text = UIElementInfo(role: "AXStaticText", roleDescription: "text", value: "Say \"hi\"\nnow", frame: .zero)
        XCTAssertEqual(TargetText.describe(text), "text \"Say 'hi' now\"")
        let bare = UIElementInfo(role: "AXImage", frame: .zero)
        XCTAssertEqual(TargetText.describe(bare), "image")
    }

    func testLinesForWebAndNativeTargets() {
        let web = MarkTarget(appName: "Safari", bundleID: "com.apple.Safari", windowTitle: "Acme — Pricing",
                             pageURL: "https://acme.com/pricing?token=abc",
                             elements: [button, UIElementInfo(role: "AXHeading", roleDescription: "heading",
                                                              label: "Plans for teams", frame: .zero)])
        XCTAssertEqual(TargetText.lines(for: web), [
            "button \"Start free trial\" (#cta-trial, .btn .btn-primary) on https://acme.com/pricing?token=%E2%80%A6",
            "also: heading \"Plans for teams\""
        ])
        let native = MarkTarget(appName: "Xcode", windowTitle: "Settings",
                                elements: [UIElementInfo(role: "AXButton", roleDescription: "button", label: "Save Plan", frame: .zero)])
        XCTAssertEqual(TargetText.lines(for: native), ["button \"Save Plan\" in Xcode › Settings"])
        XCTAssertEqual(TargetText.lines(for: MarkTarget(appName: "Xcode", windowTitle: "Settings")), ["Xcode › Settings"])
        XCTAssertEqual(TargetText.lines(for: MarkTarget(appName: "Safari", pageURL: "https://acme.com/")), ["Safari · https://acme.com/"])
        XCTAssertEqual(TargetText.lines(for: MarkTarget(appName: "Finder", windowTitle: "Finder")), ["Finder"])
        XCTAssertEqual(TargetText.lines(for: MarkTarget()), [])
    }

    func testSearchHints() {
        let target = MarkTarget(pageURL: "https://acme.com/pricing/teams?x=1", elements: [
            button,
            UIElementInfo(role: "AXStaticText", roleDescription: "text", value: "Cancel anytime", frame: .zero),
            UIElementInfo(role: "AXGroup", roleDescription: "group", domClasses: ["flex", "pricing-card"], frame: .zero)
        ])
        XCTAssertEqual(TargetText.searchHints(for: target), [
            "\"Start free trial\"", "cta-trial", "btn", "btn-primary", "\"Cancel anytime\"", "pricing-card", "/pricing/teams"
        ])
        XCTAssertEqual(TargetText.searchHints(for: target, limit: 2), ["\"Start free trial\"", "cta-trial"])
    }

    // MARK: Role words

    func testRoleWordsAreEnglishWhateverTheSystemLanguage() {
        XCTAssertEqual(ElementRoles.word(role: "AXButton", subrole: nil, systemDescription: "Taste"), "button")
        XCTAssertEqual(ElementRoles.word(role: "AXRadioButton", subrole: "AXTabButton", systemDescription: "Tab"), "tab")
        XCTAssertEqual(ElementRoles.word(role: "AXTextField", subrole: "AXSecureTextField", systemDescription: nil), "password field")
        XCTAssertEqual(ElementRoles.word(role: "AXGroup", subrole: "AXLandmarkNavigation", systemDescription: "Navigation"), "navigation")
        XCTAssertEqual(ElementRoles.word(role: "AXTimelineRuler", subrole: nil, systemDescription: "Zeitleiste ä"), "timeline ruler")
        XCTAssertEqual(ElementRoles.word(role: "AXTimelineRuler", subrole: nil, systemDescription: "Timeline"), "timeline")
    }

    func testMeaningfulElementFilter() {
        XCTAssertEqual(ElementRoles.kind(role: "AXButton", subrole: nil, hasText: false, hasIdentity: false, hasClasses: false), .control)
        XCTAssertEqual(ElementRoles.kind(role: "AXStaticText", subrole: nil, hasText: true, hasIdentity: false, hasClasses: false), .text)
        XCTAssertEqual(ElementRoles.kind(role: "AXStaticText", subrole: nil, hasText: false, hasIdentity: false, hasClasses: false), .none)
        XCTAssertEqual(ElementRoles.kind(role: "AXGroup", subrole: nil, hasText: false, hasIdentity: false, hasClasses: false), .none)
        XCTAssertEqual(ElementRoles.kind(role: "AXGroup", subrole: nil, hasText: false, hasIdentity: true, hasClasses: false), .container)
        XCTAssertEqual(ElementRoles.kind(role: "AXGroup", subrole: nil, hasText: false, hasIdentity: false, hasClasses: true), .container)
        XCTAssertEqual(ElementRoles.kind(role: "AXGroup", subrole: "AXLandmarkMain", hasText: false, hasIdentity: false, hasClasses: false), .container)
        XCTAssertEqual(ElementRoles.kind(role: "AXWebArea", subrole: nil, hasText: true, hasIdentity: true, hasClasses: true), .none)
        XCTAssertEqual(ElementRoles.kind(role: "AXScrollArea", subrole: nil, hasText: true, hasIdentity: true, hasClasses: false), .none)
        XCTAssertEqual(ElementRoles.kind(role: "AXCell", subrole: nil, hasText: false, hasIdentity: false, hasClasses: false), .none)
        XCTAssertEqual(ElementRoles.kind(role: "AXHeading", subrole: nil, hasText: true, hasIdentity: false, hasClasses: false), .content)
    }
}
