//
//  MapStyleSettings.swift
//  TripperDashPP
//
//  Persisted user preference for the map appearance: Light, Dark, or
//  Auto (follow local sunrise/sunset). This is the USER-FACING knob —
//  distinct from `MapStyle` (the resolved palette the renderer actually
//  paints). `MapStyleResolver` turns this mode + the live GPS fix + the
//  clock into a concrete `MapStyle`.
//
//  Storage mirrors `DashNavSettings`: a small Codable blob in
//  UserDefaults under a versioned key, observable so the settings UI and
//  the render pipeline react immediately when the rider changes it.
//

import CoreGraphics
import Foundation
import Observation

@Observable
final class MapStyleSettings {

    /// What the rider picked in Settings → Map → Appearance.
    enum Mode: String, Codable, CaseIterable, Identifiable {
        case light
        case dark
        case auto

        var id: String { rawValue }

        var label: String {
            switch self {
            case .light: return "Light"
            case .dark:  return "Dark"
            case .auto:  return "Auto (sunrise/sunset)"
            }
        }
    }

    /// What the rider picked in Settings → Map → Dash zoom. The map still
    /// zooms by itself with speed and before a turn, just from closer or
    /// farther away, and the joystick works on top.
    nonisolated enum DashZoom: String, CaseIterable, Identifiable, Sendable {
        case far, normal, closer, closest

        var id: String { rawValue }

        /// Normal when none was chosen, or one this version doesn't know.
        init(saved: String?) { self = saved.flatMap(DashZoom.init(rawValue:)) ?? .normal }

        var label: String {
            switch self {
            case .far:     return "Far"
            case .normal:  return "Normal"
            case .closer:  return "Closer"
            case .closest: return "Closest"
            }
        }

        private var factor: CGFloat {
            switch self {
            case .far:     return 0.7
            case .normal:  return 1
            case .closer:  return 1.4
            case .closest: return 1.9
            }
        }

        /// The zoom for the speed and latitude (0.8…3.1) as the rider wants it. Never
        /// under 0.8: below that only the coarse tiles cover the dash, and
        /// they are blurred. So in central Europe Far changes nothing on a
        /// motorway.
        func applied(to speedZoom: CGFloat) -> CGFloat { max(0.8, speedZoom * factor) }
    }

    /// Default Auto — the whole point of the feature is hands-off
    /// day/night switching; riders who want a fixed palette pick it
    /// explicitly.
    var mode: Mode = .auto {
        didSet { persist() }
    }

    /// Settings → Map → Map style.
    var look = MapLook(saved: nil) {
        didSet { persist() }
    }

    /// Settings → Map → 3D map: the dash map tilted towards the direction
    /// of travel (`DashPerspective`). Default on.
    var perspective = true {
        didSet { persist() }
    }

    /// Settings → Map → Dash zoom.
    var dashZoom = DashZoom.normal {
        didSet { persist() }
    }

    // MARK: - Persistence

    private static let storeKey = "mapStyleSettings.v1"

    private struct Persisted: Codable {
        var mode: Mode
        // Optional: blobs saved before the 3D toggle lack it (→ on).
        var perspective: Bool?
        // A String: a look this version doesn't know (→ Rider) must not
        // take the other settings down with it.
        var look: String?
        // The same.
        var dashZoom: String?
    }

    init() {
        load()
    }

    private func load() {
        guard let raw = UserDefaults.standard.data(forKey: Self.storeKey),
              let p = try? JSONDecoder().decode(Persisted.self, from: raw)
        else { return }
        self.mode = p.mode
        self.perspective = p.perspective ?? true
        self.look = MapLook(saved: p.look)
        self.dashZoom = DashZoom(saved: p.dashZoom)
    }

    private func persist() {
        if let raw = try? JSONEncoder().encode(Persisted(mode: mode, perspective: perspective, look: look.rawValue, dashZoom: dashZoom.rawValue)) {
            UserDefaults.standard.set(raw, forKey: Self.storeKey)
        }
    }
}
