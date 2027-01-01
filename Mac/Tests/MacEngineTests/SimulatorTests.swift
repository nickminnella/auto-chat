import Foundation
import Testing
@testable import MacEngine

/// A stand-in for the helper in ../Sim that is slow to know things, as a busy simulator is.
private func slowHelper(unknown: Int) throws -> String {
    let file = FileManager.default.temporaryDirectory.appendingPathComponent("slow-helper-\(UUID().uuidString).sh")
    try """
    #!/bin/sh
    echo '{"ready":true,"width":393,"height":852}'
    n=0
    while read -r line; do
      id=$(printf '%s' "$line" | sed -n 's/.*"id":\\([0-9]*\\).*/\\1/p')
      n=$((n+1))
      if [ $n -le \(unknown) ]; then
        case "$line" in
          *elements*) echo "{\\"id\\":$id,\\"ok\\":false,\\"error\\":\\"did not answer\\"}" ;;
          *) echo "{\\"id\\":$id,\\"ok\\":true,\\"pid\\":0}" ;;
        esac
      else
        echo "{\\"id\\":$id,\\"ok\\":true,\\"pid\\":42,\\"elements\\":[{\\"role\\":\\"AXButton\\",\\"label\\":\\"General\\"}]}"
      fi
    done
    """.write(to: file, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: file.path)
    return file.path
}

/// A helper that says what it was asked and, asked for a picture, writes one.
private func pictureHelper(log: URL) throws -> String {
    let file = FileManager.default.temporaryDirectory.appendingPathComponent("picture-helper-\(UUID().uuidString).sh")
    // A 1×1 PNG, which stands in for the JPEG the real one writes.
    let dot = "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR4nGP4z8DwHwAFAAH/iZk9HQAAAABJRU5ErkJggg=="
    try """
    #!/bin/sh
    echo '{"ready":true,"width":393,"height":852}'
    while read -r line; do
      printf '%s\\n' "$line" >> '\(log.path)'
      id=$(printf '%s' "$line" | sed -n 's/.*"id":\\([0-9]*\\).*/\\1/p')
      path=$(printf '%s' "$line" | sed -n 's/.*"path":"\\([^"]*\\)".*/\\1/p' | sed 's#\\\\/#/#g')
      [ -n "$path" ] && echo '\(dot)' | base64 -D > "$path"
      echo "{\\"id\\":$id,\\"ok\\":true}"
    done
    """.write(to: file, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: file.path)
    return file.path
}

@Test func takesThePictureThroughTheHelperAndCanWaitForStillness() throws {
    let log = FileManager.default.temporaryDirectory.appendingPathComponent("asked-\(UUID().uuidString)")
    let simulator = try Simulator(udid: "none", helper: pictureHelper(log: log))
    #expect(simulator.picture()?.width == 1)
    #expect(simulator.waitUntilStill())
    let asked = try String(contentsOf: log, encoding: .utf8)
    #expect(asked.contains("\"picture\"") && asked.contains("\"still\""))
}

@Test func asksAgainUntilTheSimulatorKnowsWhatIsInFront() throws {
    let simulator = try Simulator(udid: "none", helper: slowHelper(unknown: 2))
    #expect(simulator.frontPid(within: 5) == 42)
}

@Test func givesUpOnTheFrontAppInTheEnd() throws {
    let simulator = try Simulator(udid: "none", helper: slowHelper(unknown: 1000))
    #expect(simulator.frontPid(within: 1) == nil)
}

@Test func readsTheScreenAgainWhenItGoesUnanswered() throws {
    let simulator = try Simulator(udid: "none", helper: slowHelper(unknown: 2))
    #expect(simulator.elements()?.map(\.label) == ["General"])
}
