import Testing
@testable import Providers

@Suite("KaimaraProfile")
struct ProfileTests {
    @Test func resolvesFromBundleIDOrEnv() {
        #expect(KaimaraProfile.resolve(bundleID: "dev.kaimara.editor", env: nil) == nil)
        #expect(KaimaraProfile.resolve(bundleID: "dev.kaimara.editor.fresh", env: nil) == "fresh")
        #expect(KaimaraProfile.resolve(bundleID: "dev.kaimara.editor", env: "demo") == "demo")
        #expect(KaimaraProfile.resolve(bundleID: nil, env: "  ") == nil)
    }
}
