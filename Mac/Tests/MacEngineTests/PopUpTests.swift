import CoreGraphics
import Testing
@testable import MacEngine

@Suite struct SystemPopUpTests {
    private func element(_ role: String, _ label: String = "") -> RawElement {
        RawElement(role: role, label: label, frame: CGRect(x: 0, y: 0, width: 10, height: 10))
    }

    @Test func aPermissionRequestIsAPopUp() {
        #expect(RemotePhone.isPopUp([
            element("AXApplication", " "), element("AXStaticText", "Allow “Safari” to use your location?"),
            element("AXStaticText", "Websites you visit may request your location."), element("AXButton", "Allow Once"),
            element("AXButton", "Allow While Using App"), element("AXButton", "Don’t Allow"),
        ]))
    }

    @Test func theHomeScreenIsNot() {
        let icons = (1...20).map { element("AXButton", "App \($0)") }
        #expect(!RemotePhone.isPopUp([element("AXApplication", " ")] + icons))
        // A widget's words, and the few buttons of a bare page.
        #expect(!RemotePhone.isPopUp(icons + [element("AXStaticText", "New Year's Day")]))
        #expect(!RemotePhone.isPopUp([element("AXButton", "Search"), element("AXButton", "Safari")]))
        #expect(!RemotePhone.isPopUp([element("AXStaticText", "Friday"), element("AXSlider", "Page 1 of 2"),
                                      element("AXButton", "Search")]))
        #expect(!RemotePhone.isPopUp([]))
    }
}
