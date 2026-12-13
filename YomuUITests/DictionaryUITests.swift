import DictionaryTestSupport
import XCTest

/// Search and tap-lookup in the simulator. Imports the dictionaries in
/// `UITEST_DICTIONARY_ZIPS` ("|"-separated paths, e.g. the real Jitendex, JPDB and
/// Kanjium zips in the gitignored Dictionaries/ folder); otherwise builds a tiny one.
final class DictionaryUITests: XCTestCase {
    private var app: XCUIApplication!
    private var usesRealDictionaries = false

    override func setUpWithError() throws {
        continueAfterFailure = false
        app = XCUIApplication()
        var zips = ProcessInfo.processInfo.environment["UITEST_DICTIONARY_ZIPS"] ?? ""
        usesRealDictionaries = !zips.isEmpty
        if zips.isEmpty {
            var builder = TestDictionaryBuilder(title: "UITest Terms")
            builder.terms = [
                .init("食べる", "たべる", rules: "v1", glossary: ["to eat"]),
                .init("映画", "えいが", glossary: ["movie; film"]),
                .init("見る", "みる", rules: "v1", glossary: ["to see"]),
            ]
            var frequency = TestDictionaryBuilder(title: "UITest Freq")
            frequency.frequencies = [("食べる", "たべる", 184, nil)]
            var pitch = TestDictionaryBuilder(title: "UITest Pitch")
            pitch.pitches = [("食べる", "たべる", [2])]
            zips = try [builder, frequency, pitch].map { try $0.write().path(percentEncoded: false) }.joined(separator: "|")
        }
        app.launchEnvironment["UITEST_DICTIONARY_ZIPS"] = zips
    }

    func testSearchShowsDeinflectedWordWithFrequencyAndPitch() throws {
        app.launch()
        app.tabBars.buttons["Dictionary"].firstMatch.tap()
        let field = app.searchFields.firstMatch
        XCTAssertTrue(field.waitForExistence(timeout: 10))
        field.tap()
        field.typeText("食べさせられなかった")

        let results = app.webViews.firstMatch
        XCTAssertTrue(results.waitForExistence(timeout: 20))
        // iOS 27's WebKit reads the whole trace ("causative « potential or passive « …") as one text.
        // Long: on CI's slow runners the results page has taken over 20 s to render (it passed on retry).
        XCTAssertTrue(results.staticTexts.matching(NSPredicate(format: "label CONTAINS 'causative'")).firstMatch.waitForExistence(timeout: 45),
                      "deinflection trace shown")
        XCTAssertTrue(results.staticTexts.matching(NSPredicate(format: "label CONTAINS 'べる'")).firstMatch.exists, "headword 食べる shown")
        XCTAssertTrue(results.staticTexts["[2]"].exists, "pitch accent shown")
        if !usesRealDictionaries {
            XCTAssertTrue(results.staticTexts.matching(NSPredicate(format: "label CONTAINS '184'")).firstMatch.exists, "frequency shown")
        }
        if usesRealDictionaries {
            XCTAssertTrue(results.staticTexts.matching(NSPredicate(format: "label CONTAINS 'to eat'")).firstMatch.exists)
        }
        snapshot("search-tabesaserarenakatta")
    }

    func testTappingAWordInASentenceLooksItUp() throws {
        app.launch()
        app.tabBars.buttons["Dictionary"].firstMatch.tap()
        app.buttons["Sentence"].tap()
        let editor = app.textViews["search.sentenceEditor"]
        XCTAssertTrue(editor.waitForExistence(timeout: 10))
        editor.tap()
        editor.typeText("昨日映画を見た")
        app.buttons["search.sentenceDone"].tap()

        let text = app.webViews.staticTexts["昨日映画を見た"].firstMatch
        // A cold WebKit start can take a while on CI before the page's text is reachable.
        XCTAssertTrue(text.waitForExistence(timeout: 30), "the sentence shows")
        // 映 is the third of seven characters.
        text.coordinate(withNormalizedOffset: CGVector(dx: 2.5 / 7, dy: 0.5)).tap()
        let popup = app.webViews.element(boundBy: 1)
        XCTAssertTrue(popup.waitForExistence(timeout: 10), "lookup sheet opened")
        XCTAssertTrue(popup.staticTexts.matching(NSPredicate(format: "label CONTAINS 'movie' OR label CONTAINS 'film'")).firstMatch
            .waitForExistence(timeout: 10), "映画 looked up")
        snapshot("sentence-tap-eiga")
    }

    func testTappingInsideADefinitionOpensItAndBackReturns() throws {
        try XCTSkipUnless(usesRealDictionaries, "Needs Jitendex's example sentences.")
        app.launch()
        app.tabBars.buttons["Dictionary"].firstMatch.tap()
        let field = app.searchFields.firstMatch
        XCTAssertTrue(field.waitForExistence(timeout: 10))
        field.tap()
        field.typeText("映画\n")

        let results = app.webViews.firstMatch
        // Jitendex's example for 映画: その映画をもう一度見たいな。 Each kanji with furigana is its own
        // accessibility element; tap 見 (見たい → 見る).
        let miru = results.staticTexts["見"].firstMatch
        XCTAssertTrue(miru.waitForExistence(timeout: 20))
        miru.tap()

        let back = app.buttons["Back"].firstMatch
        XCTAssertTrue(back.waitForExistence(timeout: 10), "a new page was pushed")
        XCTAssertTrue(app.webViews.firstMatch.staticTexts.matching(NSPredicate(format: "label CONTAINS 'to see'")).firstMatch
            .waitForExistence(timeout: 10), "見る looked up from inside the definition")
        snapshot("recursive-miru")
        back.tap()
        XCTAssertTrue(app.webViews.firstMatch.staticTexts["movie"].waitForExistence(timeout: 10), "back to 映画")
    }

    func testAudioButtonFindsAudio() throws {
        try XCTSkipUnless(usesRealDictionaries, "Uses the default JapanesePod101 source over the network.")
        app.launch()
        app.tabBars.buttons["Dictionary"].firstMatch.tap()
        let field = app.searchFields.firstMatch
        XCTAssertTrue(field.waitForExistence(timeout: 10))
        field.tap()
        field.typeText("食べる\n")
        let play = app.webViews.firstMatch.buttons["Play audio"].firstMatch
        XCTAssertTrue(play.waitForExistence(timeout: 20))
        play.tap()
        let noAudio = app.staticTexts["No audio"]
        XCTAssertFalse(noAudio.waitForExistence(timeout: 8), "JapanesePod101 should have 食べる")
    }

    private func snapshot(_ name: String) {
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    /// A daily goal set in Stats: the chart shows it and the days met, and the home's Today row a ring.
    func testDailyGoal() throws {
        let app = XCUIApplication()
        app.launchEnvironment["UITEST_STATS"] = "1"
        // The home's Today row shows with a Kavita server (the test account; nothing is changed there).
        let env = ProcessInfo.processInfo.environment
        let kavita = env["UITEST_KAVITA_URL"].flatMap { url in env["UITEST_KAVITA_KEY"].map { (url, $0) } }
        if let (url, key) = kavita {
            app.launchEnvironment["UITEST_KAVITA_URL"] = url
            app.launchEnvironment["UITEST_KAVITA_KEY"] = key
        }
        app.launch()
        app.tabBars.buttons["Stats"].tap()
        let goalButton = app.buttons["stats.dailyGoal"].firstMatch
        XCTAssertTrue(goalButton.waitForExistence(timeout: 10))
        XCTAssertFalse(app.descendants(matching: .any)["stats.goalMet"].exists, "no goal yet")
        goalButton.tap()
        app.switches["goal.on"].firstMatch.switches.firstMatch.tap()
        let stepper = app.steppers["goal.target"].firstMatch
        XCTAssertTrue(stepper.waitForExistence(timeout: 5))
        stepper.buttons.element(boundBy: 0).tap() // 3,000 → 2,500
        app.buttons["goal.save"].firstMatch.tap()
        let met = app.descendants(matching: .any)["stats.goalMet"].firstMatch
        XCTAssertTrue(met.waitForExistence(timeout: 5), "the goal's days")
        XCTAssertTrue(met.label.hasPrefix("Goal met on"), met.label)
        XCTAssertTrue(app.staticTexts["字"].exists, "the chart counts the goal's characters")
        snapshot("stats goal")

        if kavita != nil {
            checkHomeRing(app)
        }

        // Off again: nothing shows.
        app.tabBars.buttons["Stats"].tap()
        goalButton.tap()
        app.switches["goal.on"].firstMatch.switches.firstMatch.tap()
        app.buttons["goal.save"].firstMatch.tap()
        XCTAssertTrue(met.waitForNonExistence(timeout: 5))
        // Setting the goal switched the chart to characters (remembered): back to time for the next run.
        app.descendants(matching: .any)["stats.measure"].firstMatch.tap()
        app.buttons["Time read"].firstMatch.tap()
    }

    private func checkHomeRing(_ app: XCUIApplication) {
        app.tabBars.buttons["Library"].tap()
        let ring = app.descendants(matching: .any)["home.goal"].firstMatch
        XCTAssertTrue(ring.waitForExistence(timeout: 10), "the Today row's ring")
        XCTAssertTrue((ring.value as? String ?? "").contains("of 2,500 characters"), "\(ring.value ?? "")")
        snapshot("home goal")
    }

    /// The Stats tab with a few days of seeded reading (a screenshot to check by eye).
    func testStatsTab() throws {
        let app = XCUIApplication()
        app.launchEnvironment["UITEST_STATS"] = "1"
        app.launch()
        app.tabBars.buttons["Stats"].tap()
        XCTAssertTrue(app.descendants(matching: .any)["stats.streak"].waitForExistence(timeout: 10), "streak shown")
        XCTAssertTrue(app.descendants(matching: .any)["stats.series"].firstMatch.exists, "by series")
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = "stats"
        attachment.lifetime = .keepAlways
        add(attachment)

        // Time by default (books and manga alike); the menu switches to pages or characters.
        let total = app.descendants(matching: .any)["stats.total"].firstMatch
        XCTAssertFalse(total.label.contains("字"), "time first: \(total.label)")
        app.descendants(matching: .any)["stats.measure"].firstMatch.tap()
        app.buttons["Pages read"].firstMatch.tap()
        XCTAssertTrue(app.staticTexts["pages"].waitForExistence(timeout: 5), "counted in pages")
        let pages = XCTAttachment(screenshot: app.screenshot())
        pages.name = "stats pages"
        pages.lifetime = .keepAlways
        add(pages)
        app.descendants(matching: .any)["stats.measure"].firstMatch.tap()
        app.buttons["Characters read"].firstMatch.tap()
        XCTAssertTrue(app.staticTexts["字"].waitForExistence(timeout: 5), "counted in characters")
        // The choice is remembered: back to time for the next run.
        app.descendants(matching: .any)["stats.measure"].firstMatch.tap()
        app.buttons["Time read"].firstMatch.tap()
    }
}
