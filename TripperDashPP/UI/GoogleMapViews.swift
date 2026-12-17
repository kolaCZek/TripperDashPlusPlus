//
//  GoogleMapViews.swift
//  TripperDashPP
//
//  Google Maps counterparts of the in-app MapKit views (#316), used when
//  `MapProvider.current == .google`. Same inputs and camera rules as the
//  Apple view they replace, so the screens don't change around them.
//

import CoreLocation
import GoogleNavigation
import SwiftUI

/// Google version of `InteractiveMapView` (home / pre-plan map): north-up,
/// centers once on the first fix and never follows, long-press drops a
/// pin, explicit focus requests move the camera, reports when the rider's
/// dot leaves the central region. Google draws the rider's dot itself.
/// shortcut: no heading cone under the dot (Google's dot shows travel
/// direction only); add a marker with our cone if riders miss it.
struct GoogleInteractiveMapView: UIViewRepresentable {
    var userCoordinate: CLLocationCoordinate2D?
    var selectedPin: CLLocationCoordinate2D?
    var focusRequest: MapFocusRequest?
    var onTap: ((CLLocationCoordinate2D) -> Void)?
    var onRecenterVisibilityChange: ((Bool) -> Void)?

    /// About the 3 km box the Apple map opens with.
    private static let initialZoom: Float = 14

    func makeUIView(context: Context) -> GMSMapView {
        let options = GMSMapViewOptions()
        if let c = userCoordinate {
            options.camera = GMSCameraPosition(target: c, zoom: Self.initialZoom)
            context.coordinator.didInitialCenter = true
        }
        let mv = GMSMapView(options: options)
        mv.delegate = context.coordinator
        mv.isMyLocationEnabled = true
        mv.settings.rotateGestures = false
        mv.settings.tiltGestures = false
        mv.settings.compassButton = false
        context.coordinator.mapView = mv
        return mv
    }

    func updateUIView(_ mv: GMSMapView, context: Context) {
        let coord = context.coordinator
        coord.parent = self

        if !coord.didInitialCenter, focusRequest == nil, selectedPin == nil, let c = userCoordinate {
            mv.moveCamera(GMSCameraUpdate.setTarget(c, zoom: Self.initialZoom))
            coord.didInitialCenter = true
        }
        if let req = focusRequest, req.id != coord.lastFocusId {
            coord.lastFocusId = req.id
            coord.didInitialCenter = true
            mv.animate(toLocation: req.coordinate)   // keeps the zoom
        }
        if coord.pin?.position != selectedPin {
            coord.pin?.map = nil
            coord.pin = selectedPin.map { GMSMarker(position: $0) }
            coord.pin?.map = mv
        }
        coord.recomputeRecenterVisibility()
    }

    func makeCoordinator() -> Coordinator { Coordinator(parent: self) }

    @MainActor
    final class Coordinator: NSObject, GMSMapViewDelegate {
        var parent: GoogleInteractiveMapView
        weak var mapView: GMSMapView?
        var pin: GMSMarker?
        var didInitialCenter = false
        var lastFocusId: UUID?
        private var lastRecenterVisible: Bool?

        init(parent: GoogleInteractiveMapView) { self.parent = parent }

        func mapView(_ mapView: GMSMapView, didLongPressAt coordinate: CLLocationCoordinate2D) {
            parent.onTap?(coordinate)
        }

        func mapView(_ mapView: GMSMapView, didChange position: GMSCameraPosition) {
            recomputeRecenterVisibility()
        }

        /// Same rule and next-tick hop as `InteractiveMapView`: visible when
        /// the rider's dot is outside the bounds inset by 28 % per edge.
        func recomputeRecenterVisibility() {
            var visible = false
            if let user = parent.userCoordinate, let mv = mapView, mv.bounds.width > 0, mv.bounds.height > 0 {
                let b = mv.bounds
                visible = !b.insetBy(dx: b.width * 0.28, dy: b.height * 0.28).contains(mv.projection.point(for: user))
            }
            guard visible != lastRecenterVisible else { return }
            lastRecenterVisible = visible
            Task { @MainActor in self.parent.onRecenterVisibilityChange?(visible) }
        }
    }
}

/// Google version of `PlanningMapView`: every waypoint as a pin (green
/// origin, red destination, blue numbered stops; none for a "Current
/// location" origin — the rider's dot marks it), per leg the selected
/// option as a thick blue line and the alternatives as thin gray ones.
/// Tap a gray line → `onPickAlternative`, long-press → `onAddWaypoint`.
/// Re-fits when the stops change or the legs arrive, not on a selection.
struct GooglePlanningMapView: UIViewRepresentable {
    var plan: PlannedRoute
    var onPickAlternative: (_ legIndex: Int, _ optionIndex: Int) -> Void
    var onAddWaypoint: (_ coord: CLLocationCoordinate2D) -> Void

    func makeUIView(context: Context) -> GMSMapView {
        let mv = GMSMapView(options: GMSMapViewOptions())
        mv.delegate = context.coordinator
        mv.isMyLocationEnabled = true
        mv.settings.rotateGestures = false   // planning is north-up
        mv.settings.tiltGestures = false
        context.coordinator.mapView = mv
        return mv
    }

    func updateUIView(_ mv: GMSMapView, context: Context) {
        context.coordinator.parent = self
        context.coordinator.sync()
    }

    func makeCoordinator() -> Coordinator { Coordinator(parent: self) }

    @MainActor
    final class Coordinator: NSObject, GMSMapViewDelegate {
        var parent: GooglePlanningMapView
        weak var mapView: GMSMapView?
        private var drawnSignature: Int?
        private var fitSignature: Int?

        init(parent: GooglePlanningMapView) { self.parent = parent }

        func sync() {
            guard let mv = mapView else { return }
            let plan = parent.plan
            var h = Hasher()
            for wp in plan.waypoints { h.combine(wp.id); h.combine(wp.coordinate) }
            for leg in plan.legs { h.combine(leg.selectedOptionIndex); leg.options.forEach { h.combine($0.id) } }
            let signature = h.finalize()
            if signature != drawnSignature {
                drawnSignature = signature
                redraw(mv, plan)
            }
            fitIfNeeded(mv, plan)
        }

        private func redraw(_ mv: GMSMapView, _ plan: PlannedRoute) {
            mv.clear()
            for (legIndex, leg) in plan.legs.enumerated() {
                for (optionIndex, option) in leg.options.enumerated() {
                    let path = GMSMutablePath()
                    option.coordinates.forEach { path.add($0) }
                    let line = GMSPolyline(path: path)
                    let selected = optionIndex == leg.selectedOptionIndex
                    line.strokeColor = selected ? .systemBlue : UIColor.systemGray.withAlphaComponent(0.7)
                    line.strokeWidth = selected ? 7 : 4
                    line.zIndex = selected ? 2 : 1
                    line.isTappable = !selected
                    line.userData = [legIndex, optionIndex]
                    line.map = mv
                }
            }
            let wps = plan.waypoints
            for (i, wp) in wps.enumerated() where !wp.isCurrentLocation {
                let marker = GMSMarker(position: wp.coordinate)
                let color: UIColor = i == 0 ? .systemGreen : i == wps.count - 1 ? .systemRed : .systemBlue
                marker.icon = GMSMarker.markerImage(with: color)
                marker.title = i == 0 || i == wps.count - 1 ? wp.name : "\(i). \(wp.name)"
                marker.zIndex = 3
                marker.map = mv
            }
        }

        /// Selected legs' geometry, else the stops (not the "Current
        /// location" snapshot). Waits for a laid-out map.
        private func fitIfNeeded(_ mv: GMSMapView, _ plan: PlannedRoute) {
            var h = Hasher()
            for wp in plan.waypoints { h.combine(wp.id) }
            h.combine(plan.isComputed)
            let signature = h.finalize()
            guard signature != fitSignature else { return }
            guard mv.bounds.width > 0 else {
                DispatchQueue.main.async { [weak self] in self?.sync() }
                return
            }
            var bounds = GMSCoordinateBounds()
            for leg in plan.legs { leg.selected?.coordinates.forEach { bounds = bounds.includingCoordinate($0) } }
            if !bounds.isValid {
                for wp in plan.waypoints where !wp.isCurrentLocation { bounds = bounds.includingCoordinate(wp.coordinate) }
            }
            guard bounds.isValid else { return }
            let update = GMSCameraUpdate.fit(bounds, with: UIEdgeInsets(top: 60, left: 40, bottom: 60, right: 40))
            if fitSignature == nil { mv.moveCamera(update) } else { mv.animate(with: update) }
            fitSignature = signature
        }

        func mapView(_ mapView: GMSMapView, didTap overlay: GMSOverlay) {
            guard let pick = overlay.userData as? [Int], pick.count == 2 else { return }
            parent.onPickAlternative(pick[0], pick[1])
        }

        func mapView(_ mapView: GMSMapView, didLongPressAt coordinate: CLLocationCoordinate2D) {
            parent.onAddWaypoint(coordinate)
        }
    }
}

/// Google version of the route thumbnails (`RouteProgressMap` on the
/// HUDs, `SavedRoutePreviewMap` in the route/ride details): a still map,
/// travelled trace grey, route ahead in `aheadColor`, green start, red end,
/// a "you are here" dot. Lines and dot move every fix; the camera re-fits
/// only when the framed box changes (same rounding as the Apple one).
/// A live map instead of a snapshot: Google has no iOS snapshotter.
struct GoogleRouteThumbnail: UIViewRepresentable {
    var traveled: [CLLocationCoordinate2D] = []
    var ahead: [CLLocationCoordinate2D]
    var position: CLLocationCoordinate2D? = nil
    var aheadColor: UIColor = .systemBlue
    var framesPosition = false

    func makeUIView(context: Context) -> GMSMapView {
        let mv = GMSMapView(options: GMSMapViewOptions())
        mv.settings.setAllGesturesEnabled(false)
        mv.settings.compassButton = false
        mv.isUserInteractionEnabled = false
        mv.setMinZoom(kGMSMinZoomLevel, maxZoom: 17)   // a one-point route doesn't zoom to the curb
        let c = context.coordinator
        c.traveledLine.strokeColor = UIColor.systemGray.withAlphaComponent(0.9)
        c.aheadLine.zIndex = 1
        for line in [c.traveledLine, c.aheadLine] { line.strokeWidth = 4; line.map = mv }
        c.start.icon = Self.dot(.systemGreen, radius: 5)
        c.end.icon = Self.dot(.systemRed, radius: 5)
        c.puck.icon = Self.dot(.systemBlue, radius: 6)
        for m in [c.start, c.end, c.puck] { m.groundAnchor = CGPoint(x: 0.5, y: 0.5); m.zIndex = 2 }
        c.puck.zIndex = 3
        return mv
    }

    func updateUIView(_ mv: GMSMapView, context: Context) {
        let c = context.coordinator
        c.traveledLine.path = Self.path(traveled)
        c.aheadLine.path = Self.path(ahead)
        c.aheadLine.strokeColor = aheadColor
        Self.place(c.start, at: traveled.first ?? ahead.first, on: mv)
        Self.place(c.end, at: ahead.count > 1 || !traveled.isEmpty ? ahead.last : nil, on: mv)
        Self.place(c.puck, at: position, on: mv)

        c.framing = traveled + ahead + (framesPosition ? position.map { [$0] } ?? [] : [])
        c.position = position
        c.fit(mv)
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    @MainActor
    final class Coordinator {
        let traveledLine = GMSPolyline()
        let aheadLine = GMSPolyline()
        let start = GMSMarker()
        let end = GMSMarker()
        let puck = GMSMarker()
        var framing: [CLLocationCoordinate2D] = []
        var position: CLLocationCoordinate2D?
        private var framedKey: String?

        func fit(_ mv: GMSMapView) {
            guard mv.bounds.width > 0 else {
                // Not laid out yet: fit on the next pass.
                DispatchQueue.main.async { [weak self, weak mv] in if let mv { self?.fit(mv) } }
                return
            }
            if let span = GPXGeometry.boundingSpan(framing) {
                let key = "\(Int(span.center.latitude * 1e3)),\(Int(span.center.longitude * 1e3))|\(Int(span.latDelta * 1e3))x\(Int(span.lonDelta * 1e3))|\(Int(mv.bounds.width))x\(Int(mv.bounds.height))"
                guard key != framedKey else { return }
                framedKey = key
                let bounds = framing.reduce(GMSCoordinateBounds()) { $0.includingCoordinate($1) }
                mv.moveCamera(GMSCameraUpdate.fit(bounds, withPadding: 16))
            } else if let p = position {
                // Free ride: ~1.2 km around the rider.
                let key = "\(Int(p.latitude * 1e3)),\(Int(p.longitude * 1e3))"
                guard key != framedKey else { return }
                framedKey = key
                mv.moveCamera(GMSCameraUpdate.setTarget(p, zoom: 15))
            }
        }
    }

    private static func path(_ coords: [CLLocationCoordinate2D]) -> GMSPath {
        let p = GMSMutablePath()
        coords.forEach { p.add($0) }
        return p
    }

    private static func place(_ marker: GMSMarker, at coord: CLLocationCoordinate2D?, on mv: GMSMapView) {
        guard let coord else { marker.map = nil; return }
        marker.position = coord
        if marker.map == nil { marker.map = mv }
    }

    /// A colored dot in a white ring, like the Apple thumbnails draw.
    private static func dot(_ color: UIColor, radius: CGFloat) -> UIImage {
        let d = (radius + 2) * 2
        return UIGraphicsImageRenderer(size: CGSize(width: d, height: d)).image { ctx in
            UIColor.white.setFill()
            ctx.cgContext.fillEllipse(in: CGRect(x: 0, y: 0, width: d, height: d))
            color.setFill()
            ctx.cgContext.fillEllipse(in: CGRect(x: 2, y: 2, width: radius * 2, height: radius * 2))
        }
    }
}
