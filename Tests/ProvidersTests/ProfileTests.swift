import Testing
@testable import Providers

@Suite("CairnProfile")
struct ProfileTests {
    @Test func resolvesFromBundleIDOrEnv() {
        #expect(CairnProfile.resolve(bundleID: "dev.cairn.editor", env: nil) == nil)
        #expect(CairnProfile.resolve(bundleID: "dev.cairn.editor.fresh", env: nil) == "fresh")
        #expect(CairnProfile.resolve(bundleID: "dev.cairn.editor", env: "demo") == "demo")
        #expect(CairnProfile.resolve(bundleID: nil, env: "  ") == nil)
    }
}
