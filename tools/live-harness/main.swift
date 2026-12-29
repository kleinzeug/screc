// LiveHarness: runs the live streaming code without the app, its preferences or
// its permissions. Development only, never shipped.
//
//   LiveHarness selftest     the vendored WebRTC stack, against itself on 127.0.0.1
//   LiveHarness vectors      prints messages for the page's code to read (tools/live-e2e/vectors.mjs)
//   LiveHarness tap <folder>  records the synthetic screen into <folder> while taps look on
//   LiveHarness media <folder> encodes the synthetic screen for streaming and inspects the result
//   LiveHarness host <folder> [options]  records and streams; see HostCommand.swift
import Foundation

let usage = "usage: LiveHarness selftest | vectors | tap <folder> | media <folder> | host <folder>"
let arguments = CommandLine.arguments

switch arguments.dropFirst().first {
case "selftest":
    exit(SelfTest.run() ? 0 : 1)
case "vectors":
    FileHandle.standardOutput.write(try VectorSample.json())
case "media" where arguments.count == 3:
    let folder = URL(fileURLWithPath: arguments[2], isDirectory: true)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    exit(try await MediaCheck.run(folder: folder) ? 0 : 1)
case "host" where arguments.count >= 3:
    try await HostCommand.run(folder: URL(fileURLWithPath: arguments[2], isDirectory: true),
                              options: Array(arguments.dropFirst(3)))
case "tap" where arguments.count == 3:
    let folder = URL(fileURLWithPath: arguments[2], isDirectory: true)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    exit(try await TapCheck.run(folder: folder) ? 0 : 1)
default:
    FileHandle.standardError.write(Data((usage + "\n").utf8))
    exit(64)
}
