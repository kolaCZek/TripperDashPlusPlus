//
//  LogFileTests.swift
//  TripperDashPPTests
//
//  The log file behind Settings → Export log: what a line keeps private, and
//  that the file survives a restart and stays bounded (`Logger`, `LogFile`).
//

import Foundation
import Testing
@testable import TripperDashPP

struct LogFileTests {
    private let folder = FileManager.default.temporaryDirectory.appending(path: "LogFileTests-\(UUID().uuidString)")

    private func text(_ log: LogFile) throws -> String {
        let url = try log.export()
        defer { try? FileManager.default.removeItem(at: url) }
        return try String(contentsOf: url, encoding: .utf8)
    }

    @Test func onlyPublicTextIsWritten() {
        let street = "Main Street", count = 3, seconds = 1.26
        func line(_ m: LogMessage) -> String { m.text }
        #expect(line("plain") == "plain")
        #expect(line("to \(street)") == "to <private>")
        #expect(line("to \(street, privacy: .public)") == "to Main Street")
        #expect(line("\(count) of \(count, privacy: .private), \(true)") == "3 of <private>, true")
        #expect(line("\(seconds, format: .fixed(precision: 1), privacy: .public) s") == "1.3 s")
        // An error's text can hold an address: only when marked.
        #expect(line("\(CocoaError(.fileNoSuchFile))") == "<private>")
    }

    @Test func aRestartKeepsTheEarlierLines() throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let first = LogFile(folder: folder)
        first.add("[A] before the crash")
        #expect(try text(first).contains("[A] before the crash"))
        let second = LogFile(folder: folder)
        second.add("[A] after it")
        let all = try text(second)
        let before = try #require(all.range(of: "before the crash")), after = try #require(all.range(of: "after it"))
        #expect(before.upperBound < after.lowerBound)
        #expect(all.components(separatedBy: "TripperDash++ ").count == 3)   // a header per launch
    }

    @Test func theOldestLinesGoFirst() throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let log = LogFile(folder: folder, maxBytes: 2_000)
        for i in 0..<300 { log.add("[A] line \(i).") }
        let all = try text(log)
        #expect(all.utf8.count <= 4_000)
        #expect(all.hasPrefix("TripperDash++ "))   // still says which version
        #expect(all.contains("line 299.") && all.contains("line 260.") && !all.contains("line 5."))
    }

    @Test func aStoppedLogLeavesNothing() throws {
        let log = LogFile(folder: folder)
        log.add("[A] x")
        log.stop()
        log.add("[A] y")
        #expect(throws: (any Error).self) { try log.export() }
        #expect(!FileManager.default.fileExists(atPath: folder.path))
    }
}
