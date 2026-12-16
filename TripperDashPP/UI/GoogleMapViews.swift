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
