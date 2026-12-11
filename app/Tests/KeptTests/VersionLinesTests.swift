import XCTest
@testable import Kept

/// What Settings → Advanced shows beside "Version:".
final class VersionLinesTests: XCTestCase {
    func testAReleaseSaysWhichKeptItIsAndWhereItCameFrom() {
        XCTAssertEqual(
            Config.versionLines(
                version: "1.5", build: "7", isAppStore: false,
                developmentBuild: nil, osxphotos: "0.77.2"),
            ["Kept 1.5 (7), direct download", "osxphotos 0.77.2"])
        XCTAssertEqual(
            Config.versionLines(
                version: "1.5", build: "7", isAppStore: true,
                developmentBuild: nil, osxphotos: "0.77.2"),
            ["Kept 1.5 (7), Mac App Store", "osxphotos 0.77.2"])
    }

    func testADevelopmentBuildSaysSoAndNamesItsCommit() {
        XCTAssertEqual(
            Config.versionLines(
                version: "1.5", build: "7", isAppStore: false,
                developmentBuild: "9114b74", osxphotos: "0.77.2"),
            ["Kept 1.5 (7), direct download", "Development build from 9114b74",
             "osxphotos 0.77.2"])
    }

    func testADevelopmentBuildSaysWhenItHadChangesOfItsOwn() {
        XCTAssertEqual(
            Config.versionLines(
                version: "1.5", build: "7", isAppStore: true,
                developmentBuild: "9114b74+", osxphotos: nil),
            ["Kept 1.5 (7), Mac App Store",
             "Development build from 9114b74, with uncommitted changes"])
    }

    func testADevelopmentBuildMadeOutsideGitStillSaysSo() {
        XCTAssertEqual(
            Config.versionLines(
                version: "1.5", build: nil, isAppStore: false,
                developmentBuild: "", osxphotos: nil),
            ["Kept 1.5, direct download", "Development build"])
    }
}
