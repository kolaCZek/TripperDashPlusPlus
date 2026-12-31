//
//  LogFileTests.swift
//  TripperDashPPTests
//
//  The log file behind Settings → Export log: what a line keeps private, and
//  that the file survives a restart, stays bounded and starts again once sent
//  (`Logger`, `LogFile`). And which of the dash's packets get a line.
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

    @Test func aSentLogIsNotSentAgain() throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let log = LogFile(folder: folder)
        log.add("[A] sent")
        #expect(try text(log).contains("[A] sent"))
        #expect(try text(log).contains("[A] sent"))   // not shared: still there
        log.add("[A] while sharing")
        log.clearExported()
        log.clearExported()                           // nothing exported since
        log.add("[A] later")
        let all = try text(log)
        #expect(!all.contains("[A] sent"))
        #expect(all.hasPrefix("TripperDash++ "))      // still says which version
        #expect(all.contains("[A] while sharing\n") && all.contains("[A] later\n"))
    }

    /// Exported right after a launch, before this launch wrote anything.
    @Test func aSentLogOfAnEarlierLaunchIsCleared() throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let before = LogFile(folder: folder)
        before.add("[A] before")
        _ = try text(before)
        let log = LogFile(folder: folder)
        #expect(try text(log).contains("[A] before"))
        log.clearExported()
        log.add("[A] now")
        let all = try text(log)
        #expect(!all.contains("[A] before") && all.contains("[A] now"))
        #expect(all.components(separatedBy: "TripperDash++ ").count == 2)
    }

    /// The file got full while the share sheet was open: nothing unsent goes.
    /// Sent after that, both files go.
    @Test func aFullFileWhileSharingLosesNothing() throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let log = LogFile(folder: folder, maxBytes: 2_000)
        log.add("[A] sent")
        _ = try text(log)
        for i in 0..<100 { log.add("[A] line \(i).") }   // full once
        log.clearExported()
        let all = try text(log)
        #expect(all.contains("line 0.") && all.contains("line 99."))
        log.clearExported()
        #expect(try !text(log).contains("line "))
    }

    @Test func theDashSaysItOnce() {
        var filter = RepeatFilter()
        func news(_ type: UInt8, _ sub: UInt8, _ payload: [UInt8]) -> Bool {
            filter.isNews(K1GSegment(type: type, sub: sub, payload: Data(payload)))
        }
        #expect(news(0x0C, 0x26, [0xBD]) && !news(0x0C, 0x26, [0xBD]))
        #expect(news(0x0C, 0x25, [0xBD]))             // another value of the dash
        #expect(news(0x0C, 0x26, [0xC7]) && !news(0x0C, 0x26, [0xC7]) && news(0x0C, 0x26, [0xBD]))
        #expect(news(0x01, 0x01, [0x4B, 0x31, 0x47, 0, 1]) && !news(0x01, 0x01, [0x4B, 0x31, 0x47, 0, 2]))
        #expect(news(0x09, 0x00, [0x13]) && news(0x09, 0x00, [0x13]))   // every press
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
