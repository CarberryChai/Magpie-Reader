import Testing
@testable import MagpieCore

@Test func packageVersionIsDefined() {
    #expect(!MagpieCore.version.isEmpty)
}
