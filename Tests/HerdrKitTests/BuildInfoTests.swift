import Testing
@testable import HerdrKit

@Suite struct BuildInfoTests {
    @Test func channelComesFromTheReceipt() {
        #expect(BuildInfo.channel(receiptName: nil, hasProvisioningProfile: false) == .dev)
        #expect(BuildInfo.channel(receiptName: "sandboxReceipt", hasProvisioningProfile: false) == .testFlight)
        #expect(BuildInfo.channel(receiptName: "receipt", hasProvisioningProfile: false) == .appStore)
        #expect(BuildInfo.channel(receiptName: "sandboxReceipt", hasProvisioningProfile: true) == .dev, "Xcode installs report a receipt path too")
    }

    @Test func theLineSaysVersionBuildAndChannel() {
        #expect(BuildInfo.line(version: "0.1.17", build: "3", channel: .testFlight) == "0.1.17 (3) · TestFlight")
        #expect(BuildInfo.line(version: "0.1.17", build: nil, channel: .dev) == "0.1.17 · Dev build")
    }
}
