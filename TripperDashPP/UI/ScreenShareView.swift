//
//  ScreenShareView.swift
//  TripperDashPP
//
//  Opened from the main screen's top bar: start / stop, and which part of the
//  screen goes to the dash.
//

import SwiftUI

struct ScreenShareView: View {
    @Environment(AppStatus.self) private var status
    @Environment(\.dismiss) private var dismiss

    private var share: ScreenShare { status.screenShare }
    private var picture: CGImage? { share.picture }
    private var crop: Binding<ScreenCrop> { Binding(get: { share.crop }, set: { share.crop = $0 }) }

    /// The other app's picture, or this phone's shape until there is one.
    private var screenSize: CGSize {
        if let picture { return CGSize(width: picture.width, height: picture.height) }
        let s = UIScreen.main.bounds.size   // the app itself is always upright
        return share.sideways ? CGSize(width: s.height, height: s.width) : s
    }

    /// The screen in pixels, as held.
    private var screenPixels: CGSize {
        let s = UIScreen.main.nativeBounds.size   // always upright
        return share.sideways ? CGSize(width: s.height, height: s.width) : s
    }

    var body: some View {
        Form {
            Section {
                ScreenShareButton()
                if let problem = share.problem {
                    Text(problem).font(.footnote).foregroundStyle(.orange)
                }
            } footer: {
                Text(share.state == .on
                     ? "The dash shows it while it's open. When you come back here, the dash shows the map until you open the other app again."
                     : "1. Tap Share the screen to the dash.\n2. Choose Share Entire Screen. iOS says it will be recorded, but TripperDash++ saves nothing.\n3. Open the other app, for example Waze.")
            }

            Section {
                Picker("iPhone", selection: Binding(get: { share.sideways }, set: { share.sideways = $0 })) {
                    Text("Upright").tag(false)
                    Text("Sideways").tag(true)
                }
                .pickerStyle(.segmented)
                if share.sideways {
                    Toggle("Turn it the other way", isOn: Binding(get: { share.topToTheRight }, set: { share.topToTheRight = $0 }))
                }
                ScreenCropEditor(picture: picture, size: screenSize, crop: crop)
                    .frame(maxWidth: .infinity)
                Slider(value: crop.zoom, in: ScreenCrop.zoomRange(for: screenPixels)) {
                    Text("Zoom")
                } minimumValueLabel: {
                    Text("Whole screen").font(.footnote)
                } maximumValueLabel: {
                    Text("1:1").font(.footnote)
                }
                Button("Reset") { crop.wrappedValue = ScreenCrop() }
                    .disabled(crop.wrappedValue == ScreenCrop())
            } header: {
                Text("Part of the screen")
            } footer: {
                Text("Sideways fits much more of a navigation app on the dash.\n\n" + (picture == nil
                     ? "Choose how the iPhone sits in its mount, then drag the frame. To see your app here, start sharing, open it for at least 5 seconds and come back."
                     : "Choose Upright or Sideways so that your app isn't lying on its side here, then drag the frame. The dash keeps this setting, even when you turn the iPhone."))
            }

            if let part = picture.flatMap({ ScreenFrameJob.dash($0, share.crop) }) {
                Section("On the dash") {
                    GeometryReader { geo in
                        Image(decorative: part, scale: 1)
                            .resizable()
                            .clipShape(DashPreviewPanel.glass
                                .applying(CGAffineTransform(scaleX: geo.size.width / ScreenCrop.dashSize.width,
                                                            y: geo.size.width / ScreenCrop.dashSize.width)))
                    }
                    .aspectRatio(ScreenCrop.dashSize, contentMode: .fit)
                    .accessibilityElement()
                    .accessibilityLabel("Preview of the dash")
                }
            }

            Section("Good to know") {
                Label("Locking the iPhone ends sharing. If the screen goes dark by itself in the other app, set Auto-Lock to Never in the iPhone's Settings → Display & Brightness.", systemImage: "lock.open")
                Label("Everything in the frame shows on the dash, notifications included. Do Not Disturb keeps most of them away.", systemImage: "bell.slash")
                Label("Sharing runs as a free ride, without TripperDash++ navigation.", systemImage: "motorcycle")
            }
            .font(.footnote)
        }
        .navigationTitle("Screen share")
        .navigationBarTitleDisplayMode(.inline)
        // Started: on to the free ride, whose card says to open the other app.
        .onChange(of: share.state) { _, state in
            if state == .on { dismiss() }
        }
    }
}

/// Start / stop. Needs the dash: sharing replaces the map it shows.
private struct ScreenShareButton: View {
    @Environment(AppStatus.self) private var status

    /// Why the button is off.
    private var hint: String {
        guard status.bikeLink.state == .connected else { return "Connect to your bike first." }
        return status.hasStreamingIntent ? "Starting your ride…" : "Start your ride first."
    }

    var body: some View {
        switch status.screenShare.state {
        case .off:
            Button { Task { await status.startScreenShare() } } label: {
                Label("Share the screen to the dash", systemImage: "rectangle.on.rectangle")
            }
            .disabled(!status.canShareScreen)
            if !status.canShareScreen {
                Text(hint).font(.footnote).foregroundStyle(.secondary)
            }
        case .asking:
            HStack {
                ProgressView()
                Text("Waiting for your choice…")
                Spacer()
                Button("Cancel") { status.screenShare.stop() }.buttonStyle(.borderless)
            }
        case .on:
            Button(role: .destructive) { status.screenShare.stop() } label: {
                Label("Stop sharing the screen", systemImage: "stop.circle")
            }
        }
    }
}

/// The screen with the dash's frame on it. Drag to move.
private struct ScreenCropEditor: View {
    let picture: CGImage?
    let size: CGSize
    @Binding var crop: ScreenCrop
    /// The crop when the drag began.
    @State private var dragged: ScreenCrop?

    var body: some View {
        GeometryReader { geo in
            // Zoomed out, the frame is larger than the screen: fit both.
            let screen = CGRect(origin: .zero, size: size), frame = crop.rect(in: size)
            let all = screen.union(frame)
            let scale = min(geo.size.width / all.width, geo.size.height / all.height)
            let fit = CGAffineTransform(scaleX: scale, y: scale).translatedBy(x: -all.minX, y: -all.minY)
            let s = screen.applying(fit), r = frame.applying(fit)
            ZStack(alignment: .topLeading) {
                Color.black   // the bars
                    .frame(width: r.width, height: r.height)
                    .offset(x: r.minX, y: r.minY)
                Group {
                    if let picture {
                        Image(decorative: picture, scale: 1).resizable()
                    } else {
                        Color(.secondarySystemFill)
                    }
                }
                .frame(width: s.width, height: s.height)
                .offset(x: s.minX, y: s.minY)
                // What the dash doesn't get.
                Path { p in p.addRect(s); p.addRect(r.intersection(s)) }
                    .fill(.black.opacity(0.5), style: FillStyle(eoFill: true))
                // The round glass inside the frame: its corners don't show.
                DashPreviewPanel.glass
                    .applying(CGAffineTransform(scaleX: r.width / ScreenCrop.dashSize.width,
                                                y: r.width / ScreenCrop.dashSize.width))
                    .stroke(.yellow.opacity(0.7), lineWidth: 1)
                    .frame(width: r.width, height: r.height)
                    .clipped()
                    .offset(x: r.minX, y: r.minY)
                Rectangle().strokeBorder(.yellow, lineWidth: 2)
                    .frame(width: r.width, height: r.height)
                    .offset(x: r.minX, y: r.minY)
            }
            .frame(width: all.width * scale, height: all.height * scale, alignment: .topLeading)
            .clipShape(RoundedRectangle(cornerRadius: 8))
            .contentShape(Rectangle())
            .highPriorityGesture(DragGesture(minimumDistance: 2)   // over the form's scrolling
                .onChanged { drag in
                    let from = dragged ?? crop
                    dragged = from
                    crop = from.moved(by: CGSize(width: drag.translation.width / scale,
                                                 height: drag.translation.height / scale), in: size)
                }
                .onEnded { _ in dragged = nil })
            .frame(width: geo.size.width, height: geo.size.height)
        }
        .frame(height: size.width > size.height ? 200 : 380)
        .accessibilityElement()
        .accessibilityLabel("Part of the screen on the dash")
        .accessibilityValue(size.width > size.height
                            ? "\(Int((crop.x * 100).rounded())) percent from the left"
                            : "\(Int((crop.y * 100).rounded())) percent from the top")
        .accessibilityAdjustableAction { direction in
            let step: CGFloat = direction == .increment ? 0.05 : -0.05
            crop = crop.moved(by: size.width > size.height ? CGSize(width: step * size.width, height: 0)
                                                           : CGSize(width: 0, height: step * size.height), in: size)
        }
    }
}
