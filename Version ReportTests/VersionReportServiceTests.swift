import XCTest
@testable import Version_Report

@MainActor
final class VersionReportServiceTests: XCTestCase {
    private var testDirectory: URL!

    override func setUpWithError() throws {
        testDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("VersionReportTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(
            at: testDirectory,
            withIntermediateDirectories: true
        )
    }

    override func tearDownWithError() throws {
        try FileManager.default.removeItem(at: testDirectory)
    }

    func testLegacyStateMigratesFromDisplayNameToStableID() throws {
        // The migration runs once per Mac, gated by a flag in the host app's defaults
        // (an isolated domain while testing).
        let migrationKey = "versionReport.legacyStateMigrationDone"
        let originalFlag = RunEnvironment.defaults.object(forKey: migrationKey)
        RunEnvironment.defaults.removeObject(forKey: migrationKey)
        defer { RunEnvironment.defaults.set(originalFlag, forKey: migrationKey) }

        let service = makeService()
        let config = makeConfig(id: "adobe_photoshop", name: "Adobe Photoshop")
        let state = makeState(version: "26.0")

        service.saveAppConfigs([config])
        try writeState([config.name: state])

        _ = service.loadMonitoredApps()

        let migratedState = service.loadAppState()
        XCTAssertEqual(migratedState[config.id]?.version, "26.0")
        XCTAssertNil(migratedState[config.name])
    }

    func testRenamingAppPreservesObservedVersionState() {
        let service = makeService()
        let original = makeConfig(id: "adobe_photoshop", name: "Adobe Photoshop")
        let renamed = makeConfig(id: "ignored", name: "Photoshop")

        service.saveAppConfigs([original])
        service.saveAppState([original.id: makeState(version: "26.0")])

        let updated = service.updateAppConfig(renamed, replacingID: original.id)

        XCTAssertEqual(updated?.id, original.id)
        XCTAssertEqual(updated?.name, "Photoshop")
        XCTAssertEqual(service.loadAppState()[original.id]?.version, "26.0")
    }

    func testDuplicateIDsAreMadeUniqueDuringMigration() throws {
        let configs = [
            makeConfig(id: "zoom", name: "Zoom"),
            makeConfig(id: "zoom", name: "Zoom Workplace")
        ]
        let data = try JSONEncoder().encode(configs)
        try data.write(to: testDirectory.appendingPathComponent("apps.json"))

        let configsAfterMigration = makeService().loadAppConfigs()

        XCTAssertEqual(configsAfterMigration.map(\.id), ["zoom", "zoom_2"])
    }

    func testBundledLibraryMergeKeepsUserEntriesAndAddsNewOnes() throws {
        let bundledURL = testDirectory.appendingPathComponent("bundled-library.json")
        var bundledPhotoshop = makeConfig(id: "adobe_photoshop", name: "Photoshop")
        bundledPhotoshop.vendor = "Adobe"
        let bundledNewApp = makeConfig(id: "new_app", name: "New App")
        try JSONEncoder().encode([bundledPhotoshop, bundledNewApp]).write(to: bundledURL)

        let userPhotoshop = makeConfig(id: "adobe_photoshop", name: "Adobe Photoshop")
        let customConfig = makeConfig(id: "custom_tool", name: "Custom Tool")

        let service = makeService(bundledLibraryURL: bundledURL)
        service.saveAppLibrary([userPhotoshop, customConfig])
        service.mergeBundledAppLibrary()

        let library = service.loadAppLibrary()
        let photoshop = library.first(where: { $0.id == "adobe_photoshop" })
        XCTAssertEqual(photoshop?.name, "Adobe Photoshop", "The user's existing entry is never overwritten")
        XCTAssertEqual(photoshop?.vendor, "Adobe", "A never-set vendor is backfilled from the bundled library")
        XCTAssertEqual(library.first(where: { $0.id == "custom_tool" })?.name, "Custom Tool")
        XCTAssertNotNil(library.first(where: { $0.id == "new_app" }), "New bundled entries are added")
    }

    func testAddFromLibraryUsesBundledDefinitionWithoutTouchingLocalLibrary() throws {
        let bundledURL = testDirectory.appendingPathComponent("bundled-library.json")
        let bundledSoundQ = makeConfig(id: "soundq", name: "SoundQ", parserValue: ".version")
        try JSONEncoder().encode([bundledSoundQ]).write(to: bundledURL)

        let staleSoundQ = makeConfig(id: "soundq", name: "SoundQ", parserValue: ".old")
        let customConfig = makeConfig(id: "custom_tool", name: "Custom Tool", parserValue: ".mine")

        let service = makeService(bundledLibraryURL: bundledURL)
        service.saveAppLibrary([staleSoundQ, customConfig])

        let offered = service.loadAppLibraryForAdding()
        XCTAssertEqual(offered.first(where: { $0.id == "soundq" }), bundledSoundQ)
        XCTAssertEqual(offered.first(where: { $0.id == "custom_tool" }), customConfig)

        let local = service.loadAppLibrary()
        XCTAssertEqual(local.first(where: { $0.id == "soundq" }), staleSoundQ, "The local library file is not modified")
    }

    func testBundledIconMergeNeverOverwritesCustomIcons() throws {
        let bundledIcons = testDirectory.appendingPathComponent("bundled-icons")
        let userIcons = testDirectory.appendingPathComponent("icons")
        try FileManager.default.createDirectory(at: bundledIcons, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: userIcons, withIntermediateDirectories: true)

        func write(_ text: String, _ url: URL) throws { try Data(text.utf8).write(to: url) }
        func read(_ name: String) throws -> String {
            try String(contentsOf: userIcons.appendingPathComponent(name), encoding: .utf8)
        }

        try write("bundled-v1", bundledIcons.appendingPathComponent("untouched.png"))
        try write("bundled-v1", bundledIcons.appendingPathComponent("custom.png"))
        try write("bundled-v1", bundledIcons.appendingPathComponent("legacy.png"))
        try write("bundled-v1", bundledIcons.appendingPathComponent("missing.png"))
        try write("user-made", userIcons.appendingPathComponent("legacy.png"))

        let service = VersionReportService(baseURL: testDirectory, bundledAppLibraryURL: nil, bundledIconsURL: bundledIcons)
        service.mergeBundledIcons()

        XCTAssertEqual(try read("missing.png"), "bundled-v1", "Missing icons are copied")
        XCTAssertEqual(try read("legacy.png"), "user-made", "An unrecorded local icon is treated as custom")

        // The user customizes one icon, then a new build ships updated bundled icons.
        try write("user-made", userIcons.appendingPathComponent("custom.png"))
        for name in ["untouched.png", "custom.png", "legacy.png", "missing.png"] {
            try write("bundled-v2", bundledIcons.appendingPathComponent(name))
        }
        service.mergeBundledIcons()

        XCTAssertEqual(try read("untouched.png"), "bundled-v2", "Untouched bundled copies get updates")
        XCTAssertEqual(try read("missing.png"), "bundled-v2")
        XCTAssertEqual(try read("custom.png"), "user-made", "Custom icons are never overwritten")
        XCTAssertEqual(try read("legacy.png"), "user-made")
    }

    func testParserAndVersionComparisonBehavior() {
        let service = makeService()

        XCTAssertEqual(
            service.firstRegexVersionMatch(
                in: "Photoshop version 26.1.2 is available",
                pattern: "Photoshop version [0-9]+(\\.[0-9]+)+"
            ),
            "26.1.2"
        )
        XCTAssertEqual(
            service.highestRegexVersionMatch(
                in: "Versions 2.9.0, 2.10.0, and 2.3.1",
                pattern: "[0-9]+(\\.[0-9]+)+"
            ),
            "2.10.0"
        )
        XCTAssertTrue(service.compareVersions("2.9.0", "2.10.0"))
        XCTAssertFalse(service.compareVersions("2.10.0", "2.9.0"))
    }

    func testWholeNumberVersionsAreExtractedWithoutBreakingDottedOnes() {
        let service = makeService()

        XCTAssertEqual(
            service.highestRegexVersionMatch(
                in: "atom-premiere_1.1.13_mac-arm64.zip atom-premiere_26_mac-arm64.zip atom-premiere_27_mac-x64.zip",
                pattern: "atom-premiere_[0-9]+(\\.[0-9]+)*_mac"
            ),
            "27"
        )
        XCTAssertEqual(
            service.firstRegexVersionMatch(
                in: "<h2>November 2026 (version 28.0)</h2>",
                pattern: "<h2>[^<]*\\(version [0-9]+(\\.[0-9]+)+\\)</h2>"
            ),
            "28.0",
            "A dotted version still wins over stray digits in the match"
        )
    }

    func testSparkleFeedVersionFromEnclosureAttributesOrItemElements() {
        let attributeFeed = """
        <rss xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle"><channel>
        <item><title>2.0</title><enclosure url="https://example.com/a.zip" sparkle:version="200" sparkle:shortVersionString="2.0"/></item>
        <item><enclosure url="https://example.com/b.zip" sparkle:version="100" sparkle:shortVersionString="1.0"/></item>
        </channel></rss>
        """
        XCTAssertEqual(SparkleXMLParser.version(in: Data(attributeFeed.utf8)), "2.0")

        let elementFeed = """
        <rss xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle" version="2.0"><channel>
        <item><title>5.5.1</title><sparkle:version>153</sparkle:version>
        <sparkle:shortVersionString>5.5.1</sparkle:shortVersionString>
        <description><![CDATA[<h3>Version 5.5.1</h3>]]></description>
        <enclosure url="https://example.com/Bezel.zip" type="application/octet-stream"/></item>
        <item><sparkle:shortVersionString>5.5</sparkle:shortVersionString></item>
        </channel></rss>
        """
        XCTAssertEqual(SparkleXMLParser.version(in: Data(elementFeed.utf8)), "5.5.1")

        let buildOnlyFeed = """
        <rss xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle"><channel>
        <item><sparkle:version>42</sparkle:version></item>
        </channel></rss>
        """
        XCTAssertEqual(SparkleXMLParser.version(in: Data(buildOnlyFeed.utf8)), "42")
    }

    func testBundleIDBackfillsOnlyWhenNeverSet() throws {
        let bundledURL = testDirectory.appendingPathComponent("bundled-library.json")
        var bundledFigma = makeConfig(id: "figma", name: "Figma")
        bundledFigma.bundleID = "com.figma.Desktop"
        var bundledZoom = makeConfig(id: "zoom", name: "Zoom")
        bundledZoom.bundleID = "us.zoom.xos"
        try JSONEncoder().encode([bundledFigma, bundledZoom]).write(to: bundledURL)

        var clearedZoom = makeConfig(id: "zoom", name: "Zoom")
        clearedZoom.bundleID = ""
        let service = makeService(bundledLibraryURL: bundledURL)
        service.saveAppConfigs([makeConfig(id: "figma", name: "Figma"), clearedZoom])
        service.backfillVendorsInMonitoredApps()

        let configs = service.loadAppConfigs()
        XCTAssertEqual(configs.first(where: { $0.id == "figma" })?.bundleID, "com.figma.Desktop")
        XCTAssertEqual(configs.first(where: { $0.id == "zoom" })?.bundleID, "", "A cleared bundle ID stays cleared")

        let roundTrip = try JSONDecoder().decode([AppConfig].self, from: JSONEncoder().encode(configs))
        XCTAssertEqual(roundTrip, configs)
    }

    func testInstalledAppSuggestionsSkipTrackedApps() throws {
        // Finder and Safari are always installed, so they stand in for library apps.
        let bundledURL = testDirectory.appendingPathComponent("bundled-library.json")
        var finder = makeConfig(id: "finder", name: "Finder")
        finder.bundleID = "com.apple.finder"
        var safari = makeConfig(id: "safari", name: "Safari")
        safari.bundleID = "com.apple.Safari"
        var missing = makeConfig(id: "missing", name: "Missing App")
        missing.bundleID = "com.example.not-installed"
        try JSONEncoder().encode([finder, safari, missing]).write(to: bundledURL)

        let service = makeService(bundledLibraryURL: bundledURL)
        XCTAssertEqual(service.installedAppSuggestions().map(\.id), ["finder", "safari"])

        service.saveAppConfigs([safari])
        XCTAssertEqual(service.installedAppSuggestions().map(\.id), ["finder"], "Tracked apps are not offered")
    }

    func testInstalledAppLookupsAreCachedUntilRefreshed() {
        let service = makeService()
        var finder = makeConfig(id: "finder", name: "Finder")
        finder.bundleID = "com.apple.finder"
        service.saveAppConfigs([finder])

        service.loadApps()
        XCTAssertNotNil(service.apps.first?.installed, "Finder is always installed")
        let first = service.installedApp(for: finder)

        service.reloadApps()
        XCTAssertEqual(service.installedApp(for: finder), first)

        service.refreshInstalledApps()
        XCTAssertEqual(service.apps.first?.installed?.bundleID, "com.apple.finder")
    }

    func testCheckOutcomesAreAppliedInOneBatch() {
        let service = makeService()
        let updated = makeConfig(id: "updated", name: "Updated")
        let unchanged = makeConfig(id: "unchanged", name: "Unchanged")
        let newApp = makeConfig(id: "new_app", name: "New App")
        let failing = makeConfig(id: "failing", name: "Failing")
        let recovered = makeConfig(id: "recovered", name: "Recovered")

        var recoveredState = makeState(version: "3.0")
        recoveredState.lastCheckError = "Timed out"
        service.saveAppState([
            updated.id: makeState(version: "1.0"),
            unchanged.id: makeState(version: "2.0"),
            failing.id: makeState(version: "4.0"),
            recovered.id: recoveredState
        ])

        let updates = service.applyCheckOutcomes([
            .found("1.1", for: updated),
            .found("2.0", for: unchanged),
            .found("5.0", for: newApp),
            .failed("HTTP 500", for: failing),
            .found("3.0", for: recovered)
        ])

        XCTAssertEqual(updates.map(\.config.id), ["updated"])
        XCTAssertEqual(updates.first?.previousVersion, "1.0")

        let state = service.loadAppState()
        XCTAssertEqual(state["updated"]?.version, "1.1")
        XCTAssertEqual(state["updated"]?.previousVersion, "1.0")
        XCTAssertEqual(state["updated"]?.hasUnreadUpdate, true)
        XCTAssertEqual(state["unchanged"]?.hasUnreadUpdate, false)
        XCTAssertEqual(state["new_app"]?.version, "5.0")
        XCTAssertEqual(state["new_app"]?.hasUnreadUpdate, false, "A first check isn't an update")
        XCTAssertEqual(state["failing"]?.version, "4.0", "A failed check keeps the last known version")
        XCTAssertEqual(state["failing"]?.lastCheckError, "HTTP 500")
        XCTAssertNil(state["recovered"]?.lastCheckError, "A successful check clears an earlier error")

        let history = service.loadReleaseHistory()
        XCTAssertEqual(history["updated"]?.map(\.kind), [.detected])
        XCTAssertEqual(history["new_app"]?.map(\.kind), [.firstSeen])
        XCTAssertNil(history["unchanged"])
        XCTAssertNil(history["failing"])
    }

    func testAddingSeveralAppsSkipsDuplicatesAndSavesThemTogether() {
        let service = makeService()
        // A local file as the version source keeps the first check off the network.
        func localConfig(_ id: String) -> AppConfig {
            AppConfig(id: id, name: id.capitalized,
                      source: .custom(versionURL: URL(fileURLWithPath: "/dev/null"), parserType: "jq", parserValue: ".version"))
        }
        service.saveAppConfigs([localConfig("alpha")])

        service.addAppConfigs([localConfig("alpha"), localConfig("beta"), localConfig("beta"), localConfig("gamma")])

        XCTAssertEqual(service.loadAppConfigs().map(\.id), ["alpha", "beta", "gamma"])
        XCTAssertEqual(Set(service.apps.map(\.id)), ["alpha", "beta", "gamma"])

        service.addAppConfigs([localConfig("alpha")])
        XCTAssertEqual(service.statusMessage, "An app with this ID is already being tracked.")
    }

    func testDroppingSeveralAppsOnAGroupAddsEachOnceAndIgnoresUnknownText() {
        let service = makeService()
        func localConfig(_ id: String) -> AppConfig {
            AppConfig(id: id, name: id.capitalized,
                      source: .custom(versionURL: URL(fileURLWithPath: "/dev/null"), parserType: "jq", parserValue: ".version"))
        }
        service.addAppConfigs([localConfig("alpha"), localConfig("beta")])
        service.createGroup(named: "Test")
        let groupID = try! XCTUnwrap(service.groups.last?.id)

        service.addApps(["alpha"], toGroup: groupID)
        service.addApps(["alpha", "beta", "beta", "some dragged text"], toGroup: groupID)

        XCTAssertEqual(service.groups.last?.appIDs, ["alpha", "beta"])
    }

    func testGitHubReleaseTagIsReadFromTheLatestReleaseRedirect() {
        func tag(_ string: String) -> String? {
            VersionReportService.gitHubReleaseTag(fromReleasePageURL: URL(string: string)!)
        }
        XCTAssertEqual(tag("https://github.com/owner/repo/releases/tag/v2026.12.01"), "v2026.12.01")
        XCTAssertEqual(tag("https://github.com/owner/repo/releases/tag/release/1.2"), "release/1.2")
        // No releases: GitHub redirects to the releases list instead of a tag.
        XCTAssertNil(tag("https://github.com/owner/repo/releases"))
        XCTAssertNil(tag("https://example.com/owner/repo/releases/tag/v1.0"))
    }

    func testIconsAreCachedAndReplacedWhenACustomIconIsSaved() {
        let service = makeService()
        let generic = service.icon(forID: "no_such_app")
        XCTAssertTrue(service.icon(forID: "no_such_app") === generic, "Decoded once, then reused")

        let custom = NSImage(size: NSSize(width: 16, height: 16), flipped: false) { rect in
            NSColor.systemRed.setFill()
            rect.fill()
            return true
        }
        service.saveCustomIcon(custom, forID: "no_such_app")

        let replaced = service.icon(forID: "no_such_app")
        XCTAssertFalse(replaced === generic, "Saving a custom icon replaces the cached one")
        XCTAssertTrue(service.icon(forID: "no_such_app") === replaced)
    }

    func testMarkingAnUpdateAsReadUpdatesTheVisibleUnreadCount() {
        let service = makeService()
        let config = makeConfig(id: "adobe_photoshop", name: "Adobe Photoshop")

        service.saveAppConfigs([config])
        service.saveAppState([
            config.id: makeState(version: "26.0", hasUnreadUpdate: true)
        ])
        service.loadApps()

        XCTAssertEqual(service.unreadUpdateCount(), 1)
        XCTAssertTrue(service.apps[0].hasUnreadUpdate)

        service.markUpdatesAsRead(for: [config.id])

        XCTAssertEqual(service.unreadUpdateCount(), 0)
        XCTAssertFalse(service.apps[0].hasUnreadUpdate)
        XCTAssertFalse(service.loadAppState()[config.id]?.hasUnreadUpdate ?? true)
    }

    func testMarkingAnUpdateAsUnreadUpdatesTheVisibleUnreadCount() {
        let service = makeService()
        let config = makeConfig(id: "adobe_photoshop", name: "Adobe Photoshop")

        service.saveAppConfigs([config])
        service.saveAppState([
            config.id: makeState(version: "26.0")
        ])
        service.loadApps()

        service.markUpdatesAsUnread(for: [config.id])

        XCTAssertEqual(service.unreadUpdateCount(), 1)
        XCTAssertTrue(service.apps[0].hasUnreadUpdate)
        XCTAssertTrue(service.loadAppState()[config.id]?.hasUnreadUpdate ?? false)
    }

    private func makeService(bundledLibraryURL: URL? = nil) -> VersionReportService {
        VersionReportService(
            baseURL: testDirectory,
            bundledAppLibraryURL: bundledLibraryURL
        )
    }

    private func makeConfig(
        id: String,
        name: String,
        parserValue: String = ".version"
    ) -> AppConfig {
        AppConfig(
            id: id,
            name: name,
            source: .custom(
                versionURL: URL(string: "https://example.com/releases")!,
                parserType: "jq",
                parserValue: parserValue
            )
        )
    }

    private func makeState(version: String, hasUnreadUpdate: Bool = false) -> AppState {
        AppState(
            version: version,
            previousVersion: nil,
            lastChecked: ISO8601DateFormatter().string(from: Date()),
            lastUpdated: nil,
            hasUnreadUpdate: hasUnreadUpdate
        )
    }

    private func writeState(_ state: [String: AppState]) throws {
        let data = try JSONEncoder().encode(state)
        try data.write(to: testDirectory.appendingPathComponent("app-state.json"))
    }
}


final class UpdateCycleTests: XCTestCase {

    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    private func history(daysAgo: [Double], kind: ReleaseHistoryEntry.Kind = .released) -> [ReleaseHistoryEntry] {
        daysAgo.enumerated().map { index, days in
            ReleaseHistoryEntry(version: "1.\(index)", date: now.addingTimeInterval(-days * 86400), kind: kind)
        }
    }

    func testMonthlyAppPastTwoCyclesIsOverdue() throws {
        let cycle = try XCTUnwrap(UpdateCycle.from(history(daysAgo: [70, 100, 130, 160, 190]), now: now))
        XCTAssertEqual(cycle.typicalDays, 30, accuracy: 0.01)
        XCTAssertTrue(cycle.isOverdue)
    }

    func testMonthlyAppWithinCycleIsOnSchedule() throws {
        let cycle = try XCTUnwrap(UpdateCycle.from(history(daysAgo: [20, 50, 80, 110, 140]), now: now))
        XCTAssertFalse(cycle.isOverdue)
    }

    func testWeeklyAppNotFlaggedBeforeThirtyDays() throws {
        let weekly = (0..<20).map { Double(25 + $0 * 7) }
        let cycle = try XCTUnwrap(UpdateCycle.from(history(daysAgo: weekly), now: now))
        XCTAssertEqual(cycle.typicalDays, 7, accuracy: 0.01)
        XCTAssertFalse(cycle.isOverdue, "25 days quiet is under the 30-day floor")
    }

    func testLaunchBurstHasNoCycle() {
        XCTAssertNil(UpdateCycle.from(history(daysAgo: [15, 16, 17, 18, 19, 20, 21]), now: now))
    }

    func testTooFewReleasesHasNoCycle() {
        XCTAssertNil(UpdateCycle.from(history(daysAgo: [10, 100, 200]), now: now))
    }

    func testFirstSeenDatesAreIgnored() {
        var entries = history(daysAgo: [70, 100, 130])
        entries.append(ReleaseHistoryEntry(version: "0.9", date: now.addingTimeInterval(-400 * 86400), kind: .firstSeen))
        XCTAssertNil(UpdateCycle.from(entries, now: now), "Only three real releases, so no cycle yet")
    }

    func testOneLongGapDoesNotSkewTypicalCycle() throws {
        let cycle = try XCTUnwrap(UpdateCycle.from(history(daysAgo: [10, 40, 70, 100, 400]), now: now))
        XCTAssertEqual(cycle.typicalDays, 30, accuracy: 0.01)
    }
}


final class LibraryDocumentationTests: XCTestCase {

    /// LIBRARY.md is generated from the bundled library. If this fails, run
    /// `python3 scripts/generate-library-md.py` and commit the result.
    func testLibraryMarkdownListsEveryBundledApp() throws {
        let repoRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let libraryURL = repoRoot.appendingPathComponent("Version Report/Resources/app-library.json")
        let markdownURL = repoRoot.appendingPathComponent("LIBRARY.md")

        let configs = try JSONDecoder().decode([AppConfig].self, from: Data(contentsOf: libraryURL))
        let markdown = try String(contentsOf: markdownURL, encoding: .utf8)

        let documentedNames = markdown
            .split(separator: "\n")
            .filter { $0.hasPrefix("| ") && !$0.hasPrefix("| App |") }
            .compactMap { line in
                line.dropFirst(2)
                    .components(separatedBy: " | ")
                    .first?
                    .replacingOccurrences(of: "\\|", with: "|")
            }

        XCTAssertEqual(
            documentedNames.sorted(),
            configs.map(\.name).sorted(),
            "LIBRARY.md is out of date. Run: python3 scripts/generate-library-md.py"
        )
        XCTAssertTrue(
            markdown.contains("**\(configs.count) apps**"),
            "LIBRARY.md app count is out of date. Run: python3 scripts/generate-library-md.py"
        )
    }
}


final class InstalledAppsTests: XCTestCase {

    private func installed(_ version: String) -> InstalledAppInfo {
        InstalledAppInfo(bundleID: "com.example.app", version: version, url: URL(fileURLWithPath: "/Applications/Example.app"))
    }

    private func status(_ installedVersion: String, _ available: String) -> InstallStatus {
        InstalledApps.status(installed: installed(installedVersion), available: available, tracksInstall: true)
    }

    func testOlderInstalledVersionIsOutdated() {
        XCTAssertEqual(status("5.8.1", "6.0.1,3221"), .outdated)
        XCTAssertEqual(status("2.9.0", "2.10.0"), .outdated)
        XCTAssertEqual(status("126.11.8", "126.12.7"), .outdated)
    }

    func testDifferentlyFormattedSameReleaseIsUpToDate() {
        XCTAssertEqual(status("6.0.1", "6.0.1,3221"), .upToDate)
        XCTAssertEqual(status("7.2.5 (90525)", "7.2.5.90525"), .upToDate)
        XCTAssertEqual(status("21.2.0", "21.2"), .upToDate)
        XCTAssertEqual(status("27", "27"), .upToDate)
    }

    func testBuildNumberIsUsedWhenTheSourcePublishesIt() {
        let office = InstalledAppInfo(bundleID: "com.microsoft.Word", version: "16.115.1", build: "16.115.26111533",
                                      url: URL(fileURLWithPath: "/Applications/Microsoft Word.app"))
        XCTAssertEqual(InstalledApps.status(installed: office, available: "16.115.26111533", tracksInstall: true), .upToDate)
        XCTAssertEqual(InstalledApps.status(installed: office, available: "16.116.26120101", tracksInstall: true), .outdated)
    }

    func testPlainBuildCounterDoesNotHideAnUpdate() {
        let transmit = InstalledAppInfo(bundleID: "com.panic.transmit", version: "5.11.6", build: "774261",
                                        url: URL(fileURLWithPath: "/Applications/Transmit.app"))
        XCTAssertEqual(InstalledApps.status(installed: transmit, available: "5.11.7", tracksInstall: true), .outdated)
    }

    func testNewerInstalledVersionIsNotFlagged() {
        XCTAssertEqual(status("2.3.0", "2.2.9"), .upToDate)
    }

    func testMissingOrUncomparableVersions() {
        XCTAssertEqual(status("5.0", "Unknown"), .unknown)
        XCTAssertEqual(InstalledApps.status(installed: nil, available: "1.0", tracksInstall: true), .notInstalled)
        XCTAssertEqual(InstalledApps.status(installed: nil, available: "1.0", tracksInstall: false), .notTracked)
    }

    func testEveryBundledLibraryEntryHasAUniqueBundleID() throws {
        let libraryURL = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("Version Report/Resources/app-library.json")
        let configs = try JSONDecoder().decode([AppConfig].self, from: Data(contentsOf: libraryURL))

        let missing = configs.filter { $0.displayBundleID == nil }.map(\.name)
        XCTAssertEqual(missing, [], "Every built-in app needs a bundleId")

        let ids = configs.compactMap(\.displayBundleID)
        XCTAssertEqual(Set(ids).count, ids.count, "Bundle IDs must be unique")
    }
}


final class RunEnvironmentTests: XCTestCase {

    func testTestHostNeverUsesTheUsersRealDataOrSettings() {
        XCTAssertTrue(RunEnvironment.isTestHost)
        XCTAssertTrue(RunEnvironment.isIsolated)
        XCTAssertFalse(RunEnvironment.allowsExternalEffects, "No Sparkle, notifications, or Teams while testing")
        XCTAssertFalse(RunEnvironment.runsLaunchCheck, "Tests don't fetch every source at launch")

        let realData = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Version Report").standardizedFileURL.path
        XCTAssertNotEqual(RunEnvironment.dataDirectory.standardizedFileURL.path, realData)
        XCTAssertNotEqual(versionReportBaseURL.standardizedFileURL.path, realData)
        XCTAssertFalse(RunEnvironment.defaults === UserDefaults.standard)
    }
}
