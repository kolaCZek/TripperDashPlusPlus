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
