import Core
import Foundation
import Testing
@testable import MacEngine

private let screen = CGSize(width: 393, height: 852)

private func raw(_ role: String, _ label: String = "", value: String = "", subrole: String = "",
                 x: Double = 20, y: Double = 100) -> RawElement {
    RawElement(role: role, subrole: subrole, label: label, value: value, frame: CGRect(x: x, y: y, width: 100, height: 40))
}

@Test func mapsRolesToTheNamesTheModelKnows() {
    let read = Reading.elements([
        raw("AXApplication", "Settings"), raw("AXButton", "General"),
        raw("AXTextField", value: "secret", subrole: "AXSecureTextField", y: 200),
        raw("AXCheckBox", "Wi-Fi", value: "1", subrole: "AXSwitch", y: 300),
        raw("AXGroup", y: 400), raw("AXHeading", "About", y: 500),
    ], screen: screen)
    #expect(read.map(\.type) == ["Button", "PasswordField", "Switch", "Heading"])
    #expect(read[1].value == "")
    #expect(read[2].value == "on")
}

@Test func leavesOutWhatIsOffScreenAndRepeated() {
    let read = Reading.elements([raw("AXButton", "A"), raw("AXStaticText", "A"), raw("AXButton", "B", y: 900)],
                                screen: screen)
    #expect(read.map(\.label) == ["A"])
}

@Test func findsTheKeyboardFromItsKeys() {
    let keys = ["q", "w", "e", "r", "t", "y"].enumerated().map { raw("AXButton", $1, x: Double($0) * 40, y: 600) }
    #expect(Reading.keyboardTop(Reading.elements(keys, screen: screen), height: 852) == 600)
    #expect(Reading.keyboardTop(Reading.elements(Array(keys.dropLast()), screen: screen), height: 852) == nil)
}

@Test func findsTheKeyboardInRecognisedText() {
    let found = Reading.elements(text: [("QWERTYUIOP", CGRect(x: 10, y: 600, width: 370, height: 30)),
                                        ("Send", CGRect(x: 300, y: 100, width: 50, height: 20))], screen: screen)
    #expect(found.map(\.label) == ["Send", "QWERTYUIOP"])
    #expect(Reading.keyboardTop(found, height: 852) == 588)
}

@Test func typesWhatAUSKeyboardHas() {
    #expect(Keys.presses("aB1!")?.map(\.usage) == [4, 5, 30, 30])
    #expect(Keys.presses("aB1!")?.map(\.shift) == [false, true, false, true])
    #expect(Keys.presses("http://x.co?q=1&r=2") != nil)
    #expect(Keys.presses("café") == nil)
}
