import Core
import Foundation

/// Runs a program to the end and returns what it printed.
@discardableResult
func run(_ program: String, _ arguments: [String], input: Data? = nil) throws -> Data {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: program)
    process.arguments = arguments
    let out = Pipe(), problem = Pipe(), feed = Pipe()
    process.standardOutput = out
    process.standardError = problem
    process.standardInput = feed
    try process.run()
    if let input { feed.fileHandleForWriting.write(input) }
    try? feed.fileHandleForWriting.close()
    let printed = out.fileHandleForReading.readDataToEndOfFile()
    let complaint = problem.fileHandleForReading.readDataToEndOfFile()
    process.waitUntilExit()
    guard process.terminationStatus == 0 else {
        let why = String(decoding: complaint, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        throw ModelError(why.isEmpty ? "\(program) failed." : why)
    }
    return printed
}
