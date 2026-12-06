//
//  TlvEtaFormatTests.swift
//  TripperDashPPTests
//
//  The ETA TLV (`05 08`) carries the arrival time as 4 ASCII digits HHMM.
//  Real-bike ground truth (Martin, 8/2026): the dash renders ETA per its
//  OWN clock menu and there is no wire flag we can drive, so we format the
//  VALUE to match the OEM app — 24-hour keeps the hour as-is, 12-hour sends
//  `hour % 12` (noon/midnight → 12), no AM/PM. These tests pin the ASCII
//  payload for both conventions across the tricky boundaries.
//

import Testing
import Foundation
import MediaPlayer
@testable import TripperDashPP

struct TlvEtaFormatTests {

    private func utcCalendar() -> Calendar {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(identifier: "UTC")!
        return cal
    }

    private func eta(_ h: Int, _ m: Int, is24Hour: Bool) -> String {
        let cal = utcCalendar()
        let d = cal.date(from: DateComponents(year: 2000, month: 1, day: 1, hour: h, minute: m))!
        let seg = K1GPacket.tlvEta(date: d, is24Hour: is24Hour, calendar: cal)
        return String(decoding: seg.payload, as: UTF8.self)
    }

    // MARK: 24-hour

    @Test func eta24HourAfternoon() {
        #expect(eta(14, 33, is24Hour: true) == "1433")
    }

    @Test func eta24HourMorningZeroPads() {
        #expect(eta(2, 5, is24Hour: true) == "0205")
    }

    @Test func eta24HourMidnight() {
        #expect(eta(0, 0, is24Hour: true) == "0000")
    }

    // MARK: 12-hour (hour % 12, noon/midnight → 12, no AM/PM)

    @Test func eta12HourAfternoonWraps() {
        // 14:33 → 02:33 on the dash — Martin's exact observation.
        #expect(eta(14, 33, is24Hour: false) == "0233")
    }

    @Test func eta12HourMorningUnchanged() {
        #expect(eta(9, 15, is24Hour: false) == "0915")
    }

    @Test func eta12HourNoonIsTwelve() {
        #expect(eta(12, 0, is24Hour: false) == "1200")
    }

    @Test func eta12HourMidnightIsTwelve() {
        #expect(eta(0, 45, is24Hour: false) == "1245")
    }

    @Test func eta12HourLateEveningWraps() {
        // 23:59 → 11:59
        #expect(eta(23, 59, is24Hour: false) == "1159")
    }

    // MARK: TLV shape

    @Test func etaSegmentTypeAndSub() {
        let cal = utcCalendar()
        let d = cal.date(from: DateComponents(year: 2000, month: 1, day: 1, hour: 8, minute: 30))!
        let seg = K1GPacket.tlvEta(date: d, is24Hour: true, calendar: cal)
        #expect(seg.type == 0x05)
        #expect(seg.sub == 0x08)
        #expect(seg.payload.count == 4)
    }
}

// MARK: - Dash now-playing card + play/pause button
//
// Kept in this file (the K1G TLV test file) to avoid a new pbxproj entry.
// Formats are from interoperability analysis of the official app, not a bike
// capture (see `K1GPacket` "Now-playing card"); these pin our exact bytes.

@MainActor
struct DashMusicTests {

    /// The TLV of a single-segment packet (`decode` also yields the header
    /// as a `02 01` pseudo-segment, so pick the `05 xx` one).
    private func tlv(_ pkt: Data) -> K1GSegment? {
        K1GPacket.decode(pkt).first { $0.type == 0x05 }
    }

    /// Hex of a seq-0 single-segment packet carrying `tlv`.
    private static func frame(_ tlv: String) -> String {
        "0016000200000000020100054B31472000" + tlv
    }

    private static func hex(_ d: Data) -> String {
        d.map { String(format: "%02X", $0) }.joined()
    }

    @Test func flagFramesAreExact() {
        let sourceOn = Self.hex(K1GPacket.makeMusicFlag(sub: 0x17, true, seq: 0))
        let sourceOff = Self.hex(K1GPacket.makeMusicFlag(sub: 0x17, false, seq: 0))
        let playing = Self.hex(K1GPacket.makeMusicFlag(sub: 0x19, true, seq: 0))
        let paused = Self.hex(K1GPacket.makeMusicFlag(sub: 0x19, false, seq: 0))
        let noArt = Self.hex(K1GPacket.makeMusicFlag(sub: 0x58, false, seq: 0))
        #expect(sourceOn == Self.frame("0517000155"))
        #expect(sourceOff == Self.frame("05170001AA"))
        #expect(playing == Self.frame("0519000155"))
        #expect(paused == Self.frame("05190001AA"))
        #expect(noArt == Self.frame("05580001AA"))
    }

    @Test func textFrameIsAlbumTitleArtist() {
        let np = K1GPacket.NowPlaying(title: "Song", artist: "Artist", album: "Album", playing: true)
        let pkt = Self.hex(K1GPacket.makeNowPlayingText(np, seq: 0))
        // Same bytes as test_now_playing.py PINNED_TEXT.
        #expect(pkt == "0026000200000000020100054B31472000050D0011416C62756D00536F6E6700417274697374")
    }

    @Test func textIsDashSafeAndCutTo19() throws {
        let np = K1GPacket.NowPlaying(title: "Café del Mar (Energy 52 Remix)", artist: "Zdeněk", album: "", playing: false)
        let seg = try #require(tlv(K1GPacket.makeNowPlayingText(np, seq: 0)))
        let parts: [Data] = seg.payload.split(separator: 0x00, omittingEmptySubsequences: false)
        let fields: [String] = parts.map { String(decoding: $0, as: UTF8.self) }
        #expect(fields == ["", "Cafe del Mar (Energ", "Zdenek"])
    }

    @Test func noTitleShowsNowPlaying() throws {
        let np = K1GPacket.NowPlaying(title: "", artist: "Artist", album: "Album", playing: true)
        let seg = try #require(tlv(K1GPacket.makeNowPlayingText(np, seq: 0)))
        let expected = Data([0x00]) + Data("Now Playing".utf8) + Data([0x00])
        #expect(seg.payload == expected)
    }

    @Test func updateOrderAndDedupe() {
        let song = K1GPacket.NowPlaying(title: "Song", artist: "Artist", album: "Album", playing: true)
        var paused = song
        paused.playing = false
        func subs(_ pkts: [Data]) -> [String] {
            pkts.compactMap { tlv($0) }.map { seg -> String in
                let flag: UInt8 = seg.payload.count == 1 ? seg.payload[0] : 0
                return String(format: "%02X%02X", seg.sub, flag)
            }
        }
        let first = K1GPacket.makeMusicUpdate(song, last: nil, seq: RollingSeq())
        #expect(subs(first) == ["1755", "0D00", "58AA", "1755", "1955"])
        let pause = K1GPacket.makeMusicUpdate(paused, last: song, seq: RollingSeq())
        #expect(subs(pause) == ["1755", "19AA"])
        let gone = K1GPacket.makeMusicUpdate(nil, last: song, seq: RollingSeq())
        #expect(subs(gone) == ["17AA"])
        let same = K1GPacket.makeMusicUpdate(song, last: song, seq: RollingSeq())
        #expect(same.isEmpty)
        let idle = K1GPacket.makeMusicUpdate(nil, last: nil, seq: RollingSeq())
        #expect(idle.isEmpty)
    }

    @Test func playPauseButtonMapping() {
        #expect(K1GPacket.DashButton(code: 0x05) == .playPause)
        #expect(K1GPacket.DashButton(code: 0x06) == .volumeUp)
        #expect(K1GPacket.DashButton(code: 0x07) == .volumeDown)
        #expect(K1GPacket.DashButton(code: 0x0B) == nil)
        #expect(DashMediaControl.shouldPause(.playing))
        #expect(!DashMediaControl.shouldPause(.paused))
        #expect(!DashMediaControl.shouldPause(.stopped))
        #expect(!DashMediaControl.shouldPause(.interrupted))
        // Another app playing while the Music app isn't: leave it alone.
        #expect(DashMediaControl.ownsMusic(.playing, otherAudioPlaying: true))
        #expect(DashMediaControl.ownsMusic(.paused, otherAudioPlaying: false))
        #expect(!DashMediaControl.ownsMusic(.paused, otherAudioPlaying: true))
        #expect(!DashMediaControl.ownsMusic(.stopped, otherAudioPlaying: true))
        // Just paused from the dash: the Music app's fade still reads as
        // other audio, but it stays the rider's music.
        #expect(DashMediaControl.ownsMusic(.paused, otherAudioPlaying: true, playedRecently: true))
    }
}
