import Foundation

@main
enum AppHarness {
    static func main() async throws {
        // Run RoothideRoot first before Foundation caches a home path.
        runRoothideRootTests()
        runMessageImageLayoutTests()
        runTokenClimbTests()
        try await runComposerDropTests()
        runDeviceOwnerCheckTests()
        runOnboardingTests()
        try await runJournalTests()
        try await runSkillFolderTests()
        try runApelinLinkTests()
        try await runGitHubDeviceFlowTests()
        try await runGitHubSkillsTests()
        runModelGroupTests()
        print("ok: AppHarness (12 suites)")
    }
}
