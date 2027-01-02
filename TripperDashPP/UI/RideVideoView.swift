//
//  RideVideoView.swift
//  TripperDashPP
//
//  Ride history → a ride → Create video: choose the title, photos and numbers,
//  make the video on the phone, play it, share it. Drawing: `RideVideo/`.
//

import AVKit
import ImageIO
import PhotosUI
import SwiftUI

struct RideVideoView: View {
    @Environment(AppStatus.self) private var status
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.dismiss) private var dismiss

    let ride: RideStats
    /// Opened from the trip card, not pushed from the ride history.
    var isSheet = false

    private struct Photo: Identifiable {
        let id: PhotosPickerItem
        let image: CGImage
        let date: Date?
        let coordinate: CLLocationCoordinate2D?
        /// The place the rider set by hand.
        var chosen: Double?
        var isEditing = false
    }

    private enum Phase {
        case setup, done(AVPlayer, URL)
        case making(RideVideoRenderer.Progress)
    }

    static let maxPhotos = 10

    @State private var options = RideVideoOptions()
    @State private var picked: [PhotosPickerItem] = []
    @State private var photos: [Photo] = []
    @State private var isLoadingPhotos = false
    @State private var track: RideVideoTrack?
    @State private var hasNoTrack = false
    @State private var phase = Phase.setup
    @State private var work: Task<Void, Never>?
    @State private var leftApp = false
    @State private var isCancelling = false
    @State private var error: String?

    private var isMaking: Bool { if case .making = phase { true } else { false } }

    var body: some View {
        Group {
            switch phase {
            case .setup: setup
            case .making(let progress): making(progress)
            case .done(let player, let url): done(player, url)
            }
        }
        .navigationTitle("Create video")
        .navigationBarTitleDisplayMode(.inline)
        .navigationBarBackButtonHidden(isMaking)
        .interactiveDismissDisabled(isMaking)
        .toolbar {
            if isSheet, !isMaking { ToolbarItem(placement: .topBarLeading) { Button("Done") { dismiss() } } }
        }
        .onDisappear { work?.cancel() }
        .onChange(of: scenePhase) { _, now in if now == .background { leftApp = true } }
    }

    // MARK: - Setup

    private var setup: some View {
        Form {
            Section("Title") {
                TextField("My ride", text: $options.title)
                    .submitLabel(.done)
            }
            Section {
                Picker("Map", selection: $options.look) {
                    ForEach(RideVideoOptions.Look.allCases) { Text($0.label).tag($0) }
                }
                .pickerStyle(.segmented)
            } header: {
                Text("Map")
            } footer: {
                Text(options.look == .rider ? "The Rider map, with roads and forests." : "Pictures from 2016 and 2017, best for mountains and longer rides. In a town they are blurred.")
            }
            Section {
                PhotosPicker(selection: $picked, maxSelectionCount: Self.maxPhotos, selectionBehavior: .ordered, matching: .images, preferredItemEncoding: .current) {
                    Label(photos.isEmpty ? "Add photos" : "Change photos", systemImage: "photo.badge.plus")
                }
                if isLoadingPhotos { ProgressView() }
                ForEach($photos) { photoRow($0) }
            } header: {
                Text("Photos")
            } footer: {
                Text("Up to \(Self.maxPhotos). Each one appears where you took it. Tap a photo to move it.")
            }
            Section("Show") {
                ForEach(RideVideoOptions.Stat.allCases) { stat in
                    Toggle(stat == .ascent ? "Altitude and ascent" : stat.label, isOn: Binding(get: { options.stats.contains(stat) },
                                                     set: { if $0 { options.stats.insert(stat) } else { options.stats.remove(stat) } }))
                }
            }
            Section {
                Toggle("Hide start and finish", isOn: $options.hidesEnds)
            } footer: {
                Text("For a video that others will see. Leaves out the road within 1 to 1.6 km of both, less on a short ride. Names of towns and villages nearby stay. The numbers are those of the whole ride.")
            }
            Section {
                Button("Create video", systemImage: "film", action: start)
                    .disabled(track?.hidesEnds != options.hidesEnds || isLoadingPhotos)     // not with the track from before the switch
                if hasNoTrack { Text(RideVideoError.nothingToShow(hidesEnds: options.hidesEnds).localizedDescription).foregroundStyle(.red) }
                if let error { Text(error).foregroundStyle(.red) }
            } footer: {
                VStack(alignment: .leading, spacing: 6) {
                    Text("About \(Int(RideVideoTimeline(stops: photos.compactMap(place)).duration)) seconds long, made on your iPhone. It needs internet for the map.")
                    Link("Map data © OpenStreetMap contributors", destination: URL(string: "https://www.openstreetmap.org/copyright")!)
                    if options.look == .satellite {
                        Link(RideVideoSatellite.credit, destination: URL(string: "https://s2maps.eu")!)
                    }
                    Link("Heights: Mapzen Terrain Tiles and their sources", destination: URL(string: "https://github.com/tilezen/joerd/blob/master/docs/attribution.md")!)
                }
                .font(.caption)
            }
        }
        .task(id: options.hidesEnds) {
            let (ride, hides) = (ride, options.hidesEnds)
            let result = await Task.detached { RideVideoTrack(ride, hidesEnds: hides) }.value
            guard !Task.isCancelled else { return }
            track = result
            hasNoTrack = result == nil
        }
        .onChange(of: picked) { _, items in Task { await load(items) } }
    }

    /// Where the photo goes; the middle until the rider says, when neither
    /// its time nor its place fits the ride.
    private func place(_ photo: Photo) -> Double {
        photo.chosen ?? track?.fraction(takenAt: photo.date, near: photo.coordinate) ?? 0.5
    }

    private func photoRow(_ photo: Binding<Photo>) -> some View {
        let p = photo.wrappedValue, at = place(p)
        let isKnown = p.chosen != nil || track?.fraction(takenAt: p.date, near: p.coordinate) != nil
        let distance = RideStatsFormatting.distance(ride.distanceMeters * at, imperial: status.dashNavSettings.units == .imperial,
                                                    useCommaDecimal: status.dashNavSettings.decimalSeparator == .comma)
        return VStack(alignment: .leading) {
            Button { photo.wrappedValue.isEditing.toggle() } label: {
                HStack(spacing: 12) {
                    Image(decorative: p.image, scale: 1)
                        .resizable()
                        .scaledToFill()
                        .frame(width: 52, height: 52)
                        .clipShape(.rect(cornerRadius: 8))
                    VStack(alignment: .leading, spacing: 2) {
                        Text("\(distance) into the ride")
                        if !isKnown { Text("Can't tell where this was taken. Set its place.").font(.caption).foregroundStyle(.orange) }
                    }
                    .foregroundStyle(.primary)
                }
            }
            .accessibilityLabel("Photo \((photos.firstIndex { $0.id == p.id } ?? 0) + 1) of \(photos.count), \(distance) into the ride\(isKnown ? "" : ", place not known")")
            .accessibilityHint("Lets you move it")
            if p.isEditing || !isKnown || p.chosen != nil {
                Slider(value: Binding(get: { at }, set: { photo.wrappedValue.chosen = $0 })) { Text("Place on the ride") }
                    .accessibilityValue(distance)
            }
        }
    }

    private func load(_ items: [PhotosPickerItem]) async {
        isLoadingPhotos = true
        var all: [Photo] = []
        for item in items {
            if let known = photos.first(where: { $0.id == item }) { all.append(known); continue }
            guard let data = try? await item.loadTransferable(type: Data.self),
                  let read = await Task.detached(operation: { RideVideoPhotoFile.read(data) }).value else { continue }
            all.append(Photo(id: item, image: read.image, date: read.date, coordinate: read.coordinate))
        }
        guard items == picked else { return }        // changed again meanwhile
        photos = all
        isLoadingPhotos = false
        error = all.count < items.count ? "Some photos couldn't be read." : nil
    }

    // MARK: - Making

    private func start() {
        error = nil
        isCancelling = false
        phase = .making(.loading(0))
        work = Task { await make() }
    }

    private func make() async {
        guard let track else { return phase = .setup }
        status.isMakingVideo = true
        defer { status.isMakingVideo = false }
        var options = options
        options.title = options.title.trimmingCharacters(in: .whitespacesAndNewlines)
        if options.title.isEmpty { options.title = "My ride" }
        options.imperial = status.dashNavSettings.units == .imperial
        options.useCommaDecimal = status.dashNavSettings.decimalSeparator == .comma
        options.is24Hour = status.dashNavSettings.clockFormat == .h24
        let ride = ride, all = photos.map { RideVideoPhoto(image: $0.image, fraction: place($0)) }
        let url = URL.temporaryDirectory.appending(path: "TripperDash ride.mp4")

        while true {
            leftApp = false
            let job = Task.detached(priority: .userInitiated) { [options] in
                try await RideVideoRenderer(ride: ride, track: track, options: options, photos: all).make(url) { progress in
                    Task { @MainActor in if isMaking { phase = .making(progress) } }
                }
            }
            do {
                try await withTaskCancellationHandler { try await job.value } onCancel: { job.cancel() }
                phase = .done(AVPlayer(url: url), url)
                return
            } catch {
                // iOS allows no drawing in the background: start again once back.
                // The error can come before `onChange` tells.
                if UIApplication.shared.applicationState != .active { leftApp = true }
                while leftApp, !Task.isCancelled, UIApplication.shared.applicationState != .active { try? await Task.sleep(for: .milliseconds(300)) }
                guard leftApp, !Task.isCancelled else {
                    if !Task.isCancelled { self.error = error.localizedDescription }
                    phase = .setup
                    return
                }
            }
        }
    }

    private func making(_ progress: RideVideoRenderer.Progress) -> some View {
        VStack(spacing: 20) {
            switch progress {
            case .loading(let part): ProgressView(value: part) { Text("Loading the map…") }
            case .drawing(let part): ProgressView(value: part) { Text("Making the video…") }
            }
            Text("Keep the app open. If you leave it, the video starts again.")
                .font(.footnote)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
            // A download on its way can take a while to let go.
            Button(isCancelling ? "Cancelling…" : "Cancel", role: .cancel) {
                isCancelling = true
                work?.cancel()
            }
            .disabled(isCancelling)
        }
        .padding()
    }

    private func done(_ player: AVPlayer, _ url: URL) -> some View {
        VStack(spacing: 16) {
            VideoPlayer(player: player)
                .aspectRatio(9 / 16, contentMode: .fit)
                .clipShape(.rect(cornerRadius: 16))
                .onAppear { player.play() }
                .onDisappear { player.pause() }
            ShareLink(item: url) { Label("Share or save", systemImage: "square.and.arrow.up").frame(maxWidth: .infinity) }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
            Button("Change something") { phase = .setup }
        }
        .padding()
    }
}

/// What a photo's file says.
nonisolated enum RideVideoPhotoFile {
    static func read(_ data: Data) -> (image: CGImage, date: Date?, coordinate: CLLocationCoordinate2D?)? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                  kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceCreateThumbnailWithTransform: true,
                  kCGImageSourceThumbnailMaxPixelSize: 1200, kCGImageSourceShouldCacheImmediately: true] as CFDictionary) else { return nil }
        let all = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any] ?? [:]
        let exif = all[kCGImagePropertyExifDictionary] as? [CFString: Any] ?? [:], gps = all[kCGImagePropertyGPSDictionary] as? [CFString: Any] ?? [:]
        return (image, date(exif[kCGImagePropertyExifDateTimeOriginal] as? String, offset: exif[kCGImagePropertyExifOffsetTimeOriginal] as? String),
                coordinate(gps))
    }

    /// "2026:07:11 10:24:05", with "+05:30" from newer cameras; else the phone's time zone.
    static func date(_ text: String?, offset: String?, zone: TimeZone = .current) -> Date? {
        guard let text else { return nil }
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = zone
        if let offset, !offset.isEmpty {
            f.dateFormat = "yyyy:MM:dd HH:mm:ssxxx"
            if let date = f.date(from: text + offset) { return date }
        }
        f.dateFormat = "yyyy:MM:dd HH:mm:ss"
        return f.date(from: text)
    }

    static func coordinate(_ gps: [CFString: Any]) -> CLLocationCoordinate2D? {
        guard let lat = gps[kCGImagePropertyGPSLatitude] as? Double, let lon = gps[kCGImagePropertyGPSLongitude] as? Double else { return nil }
        return CLLocationCoordinate2D(latitude: gps[kCGImagePropertyGPSLatitudeRef] as? String == "S" ? -lat : lat,
                                      longitude: gps[kCGImagePropertyGPSLongitudeRef] as? String == "W" ? -lon : lon)
    }
}
