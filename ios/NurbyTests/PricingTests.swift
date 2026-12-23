import Testing
@testable import Nurby

struct PricingTests {
    /// Used to be NaN, which crashed the app when the chat was saved.
    @Test func freeModelsCostNothing() {
        let free = Price(input: 0, output: 0, cacheRead: 0, cacheWrite: 0)
        #expect(free.cost(Usage(input: 1000, output: 200, cacheRead: 50)) == 0)
        #expect(free.cost(Usage()) == 0)
    }
}
