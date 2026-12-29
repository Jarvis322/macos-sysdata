import Testing
@testable import SysDataMenu

struct PanelHeightTests {
    @Test func aHeightThatFitsIsKept() {
        #expect(PanelHeight.clamped(800, available: 1000) == 800)
    }

    @Test func itStopsBeforeTheEdgeOfTheScreen() {
        let height = PanelHeight.clamped(2000, available: 1000)
        #expect(height < 1000 && height > 950)
    }

    @Test func itNeverGetsTooShortToUse() {
        #expect(PanelHeight.clamped(0, available: 1000) == PanelHeight.minimum)
        #expect(PanelHeight.clamped(640, available: 300) == PanelHeight.minimum)
    }
}
