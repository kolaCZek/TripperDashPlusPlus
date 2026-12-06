//
//  DashMediaControl.swift
//  TripperDashPP
//
//  The dash now-playing screen, both directions, for the Music app.
//
//  Buttons: while the now-playing screen is up the Tripper's joystick emits
//  CONTEXT-DEPENDENT codes (see `K1GPacket.DashButton`): `prevTrack` (0x0a) /
//  `nextTrack` (0x09), `playPause` (0x05) and `volumeUp` / `volumeDown`
//  (0x06 / 0x07), all seen on the bike. `AppStatus.wireDashButtons()`
//  routes them here.
//
//  Song details: `nowPlaying()` snapshots title / artist / album / playing
//  for `BikeLink.sendMusic`, and `onChange` fires on the Music app's
//  now-playing-item and playback-state notifications.
//
//  IMPLEMENTATION NOTE — what this can and cannot control:
//  `MPMusicPlayerController.systemMusicPlayer` needs no special entitlement.
//  It drives and reads the SYSTEM music player — Apple Music / the built-in
//  Music app queue. It does NOT control or read third-party players
//  (Spotify, YouTube Music, etc.); Apple exposes no public API for an
//  arbitrary now-playing app. While another app plays (Spotify…) and the
//  Music app isn't playing, play/pause is ignored (`play()` would resume a
//  stale Music item and stop the other app) and the dash shows no song;
//  next/previous still go to the Music app queue as before. Reading the song
//  needs the Media & Apple Music permission (NSAppleMusicUsageDescription);
//  this file only checks it and never prompts (PermissionsView asks).
//  Matches the app's keyless stance elsewhere (CLAUDE.md).
//
//  Concurrency: Apple requires the music player on the main thread, so the
//  whole type is `@MainActor` — the button callback in AppStatus already
//  runs on the main actor.
//

import AVFoundation
import Foundation
import MediaPlayer
import os.log

/// Thin wrapper over the system music player for the dash now-playing
/// screen. Holds no queue of its own: it forwards commands to, and reads
/// from, whatever the system Music app is playing.
@MainActor
final class DashMediaControl {

    private let player = MPMusicPlayerController.systemMusicPlayer
    private let log = Logger(subsystem: "eu.kolaczek.tripperdashpp", category: "DashMediaControl")
    private var generatingNotifications = false
    /// When the Music app was last seen playing. After a pause it fades out
    /// and iOS still reports it as other audio for under a second (bike log
    /// 2026-12-06: every dash pause sent "no source", then the card ~0.8 s
    /// later), so it stays the rider's music for `fadeGrace` after playing.
    private var lastPlayingAt = Date.distantPast
    private var lastState = MPMusicPlaybackState.stopped
    nonisolated static let fadeGrace: TimeInterval = 2

    /// Called on the main actor when the Music app changes song or playback
    /// state (only after `nowPlaying()` has seen the permission granted).
    var onChange: (() -> Void)?

    init() {
        for name in [Notification.Name.MPMusicPlayerControllerNowPlayingItemDidChange,
                     .MPMusicPlayerControllerPlaybackStateDidChange] {
            _ = NotificationCenter.default.addObserver(forName: name, object: player, queue: .main) { [weak self] _ in
                // `queue: .main`: already on the main actor (same as DeviceTelemetry).
                MainActor.assumeIsolated { self?.onChange?() }
            }
        }
    }

    /// Dash "next track" (button 0x09). Skips the system player to the next
    /// item in its queue. No-op against third-party players (see file note).
    func skipToNext() {
        log.info("Dash → skip to NEXT track (system music player)")
        player.skipToNextItem()
    }

    /// Dash "previous track" (button 0x0a). Calls `skipToPreviousItem` on
    /// the system player. Not checked on a device whether a press well into
    /// a song goes to the previous item or only restarts the current one.
    /// No-op against third-party players (see file note).
    func skipToPrevious() {
        log.info("Dash → skip to PREVIOUS track (system music player)")
        player.skipToPreviousItem()
    }

    /// Dash "play/pause" (button 0x05): pause when playing, otherwise play.
    func togglePlayPause() {
        let pause = Self.shouldPause(player.playbackState)
        guard ownsMusicNow() else {
            log.info("Dash → play/pause ignored: another app is playing audio")
            return
        }
        log.info("Dash → \(pause ? "PAUSE" : "PLAY", privacy: .public) (system music player)")
        if pause { player.pause() } else { player.play() }
    }

    /// Dash volume up / down (0x06 / 0x07): system volume in 1/16 steps,
    /// like the phone's buttons. The player's `volume` is marked unavailable
    /// to Swift (deprecated since iOS 7; the only replacement is an on-screen
    /// `MPVolumeView`, useless with the phone locked), so it is set through
    /// KVC on the Objective-C property, guarded so a missing property is a
    /// logged no-op, not a crash. Works on the bike, also with the screen
    /// off (iOS 27.2.1, 2026-12-06). `AVAudioSession.outputVolume` stayed at
    /// 0.4 throughout that test, so it is not logged: it doesn't track this.
    func changeVolume(up: Bool) {
        let dir = up ? "UP" : "DOWN"
        guard player.responds(to: NSSelectorFromString("volume")),
              player.responds(to: NSSelectorFromString("setVolume:")),
              let before = (player.value(forKey: "volume") as? NSNumber)?.floatValue else {
            log.info("Dash → volume \(dir, privacy: .public) ignored: player has no volume property")
            return
        }
        let target = min(1, max(0, before + Float(up ? 1 : -1) / 16))
        player.setValue(target, forKey: "volume")
        let after = (player.value(forKey: "volume") as? NSNumber)?.floatValue ?? -1
        log.info("Dash → volume \(dir, privacy: .public): player \(before, privacy: .public) → \(target, privacy: .public) (reads \(after, privacy: .public))")
    }

    /// Only `.playing` pauses; paused, stopped, interrupted and seeking all
    /// resume playback.
    nonisolated static func shouldPause(_ state: MPMusicPlaybackState) -> Bool {
        state == .playing
    }

    /// The Music app is the rider's music unless it isn't playing (and
    /// didn't just play: the pause fade) while another app is
    /// (`isOtherAudioPlaying` is also true for the Music app itself, hence
    /// the `.playing` check first).
    nonisolated static func ownsMusic(_ state: MPMusicPlaybackState, otherAudioPlaying: Bool,
                                      playedRecently: Bool = false) -> Bool {
        state == .playing || playedRecently || !otherAudioPlaying
    }

    private func ownsMusicNow() -> Bool {
        let state = player.playbackState
        // Stamp while playing and on the first sighting after it, so a pause
        // from Control Center / AirPods counts from when it was seen.
        // Only a recent `.playing` sighting: one from before a suspension
        // (hours old) must not fake ownership over another app.
        if state == .playing
            || (lastState == .playing && Date().timeIntervalSince(lastPlayingAt) < Self.fadeGrace) {
            lastPlayingAt = Date()
        }
        lastState = state
        return Self.ownsMusic(state,
                              otherAudioPlaying: AVAudioSession.sharedInstance().isOtherAudioPlaying,
                              playedRecently: Date().timeIntervalSince(lastPlayingAt) < Self.fadeGrace)
    }

    /// The Music app's current song for the dash, or `nil` (no music source)
    /// when the media-library permission isn't granted or nothing is loaded.
    /// Never prompts for the permission.
    func nowPlaying() -> K1GPacket.NowPlaying? {
        guard MPMediaLibrary.authorizationStatus() == .authorized else { return nil }
        if !generatingNotifications {
            player.beginGeneratingPlaybackNotifications()
            generatingNotifications = true
        }
        guard let item = player.nowPlayingItem, ownsMusicNow() else { return nil }
        return K1GPacket.NowPlaying(
            title: item.title ?? "",
            artist: item.artist ?? "",
            album: item.albumTitle ?? "",
            playing: player.playbackState == .playing
        )
    }
}
