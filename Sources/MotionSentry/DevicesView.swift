// DevicesView.swift — pick a device, choose which layers it runs.
//
// Who: the person running several cameras from one iPhone.
// On opening: every device, whether it is watching, and how many layers it runs.
// The point: tap a device and switch its layers from here, without walking over
// to it. Each device does its own analysis on its own camera and keeps its own
// recordings; this screen only decides what each one looks for.

import SwiftUI
import MultipeerConnectivity

/// Which device a layer screen is about.
enum LayerTarget: Hashable {
    case thisDevice
    case peer(MCPeerID)
}

struct DevicesView: View {
    @ObservedObject private var mesh = PeerMesh.shared
    @ObservedObject private var registry = LayerRegistry.shared
    @EnvironmentObject var engine: DetectionEngine
    @Environment(\.dismiss) private var dismiss
    var startAt: MCPeerID?

    @State private var path: [LayerTarget] = []

    var body: some View {
        NavigationStack(path: $path) {
            List {
                Section {
                    NavigationLink(value: LayerTarget.thisDevice) {
                        deviceRow(name: MeshClient.shared.deviceName + " (this device)",
                                  image: nil,
                                  icon: "iphone",
                                  armed: engine.isArmed,
                                  detail: summary(registry.activeIDs, waiting: false))
                    }
                    ForEach(mesh.peers, id: \.self) { p in
                        NavigationLink(value: LayerTarget.peer(p)) {
                            deviceRow(name: p.displayName,
                                      image: mesh.frames[p],
                                      icon: "iphone.radiowaves.left.and.right",
                                      armed: mesh.peerArmed[p] ?? false,
                                      detail: mesh.peerLayers[p] == nil
                                        ? "Connected — reading its layers…"
                                        : summary(mesh.shownLayers(for: p),
                                                  waiting: mesh.pendingLayers[p] != nil))
                        }
                    }
                } footer: {
                    Text(mesh.peers.isEmpty
                         ? "Open MotionSentry on your other phones and iPads and they appear here. Each one analyzes its own camera and saves its own video."
                         : "Each device analyzes its own camera and saves its own video. Tap one to choose what it looks for.")
                }
            }
            .navigationTitle("Devices")
            .navigationDestination(for: LayerTarget.self) { DeviceLayersView(target: $0) }
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
            }
            .onAppear {
                mesh.start()
                mesh.peers.forEach { mesh.askLayers(of: $0) }
                if let startAt, mesh.peers.contains(startAt), path.isEmpty {
                    path = [.peer(startAt)]
                }
            }
        }
    }

    private func summary(_ ids: Set<String>, waiting: Bool) -> String {
        let n = ids.count
        let count = n == 0 ? "No layers on" : (n == 1 ? "1 layer on" : "\(n) layers on")
        return waiting ? count + " · sending…" : count
    }

    private func deviceRow(name: String, image: UIImage?, icon: String,
                           armed: Bool, detail: String) -> some View {
        HStack(spacing: 12) {
            ZStack {
                if let image {
                    Image(uiImage: image).resizable().aspectRatio(contentMode: .fill)
                } else {
                    Color(white: 0.15)
                    Image(systemName: icon).foregroundStyle(.white.opacity(0.7))
                }
            }
            .frame(width: 64, height: 40)
            .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))

            VStack(alignment: .leading, spacing: 2) {
                Text(name).font(Style.headline).lineLimit(1)
                Text(detail).font(Style.caption).foregroundStyle(.secondary)
            }
            Spacer(minLength: 6)
            Text(armed ? "Watching" : "Idle")
                .font(Style.footnote)
                .padding(.horizontal, 8).padding(.vertical, 3)
                .background(armed ? Color.red.opacity(0.18) : Color.gray.opacity(0.15), in: Capsule())
                .foregroundStyle(armed ? .red : .secondary)
        }
        .padding(.vertical, 2)
    }
}

/// The layers one device runs, with presets first.
struct DeviceLayersView: View {
    let target: LayerTarget
    @ObservedObject private var mesh = PeerMesh.shared
    @ObservedObject private var registry = LayerRegistry.shared
    @EnvironmentObject var engine: DetectionEngine

    private var peer: MCPeerID? {
        if case .peer(let p) = target { return p }
        return nil
    }

    private var name: String {
        peer?.displayName ?? MeshClient.shared.deviceName
    }

    private var connected: Bool {
        guard let peer else { return true }
        return mesh.peers.contains(peer)
    }

    /// The set the switches show.
    private var shown: Set<String> {
        if let peer { return mesh.shownLayers(for: peer) }
        return registry.activeIDs
    }

    private func canRun(_ id: String) -> Bool {
        if let peer {
            // Until the device has reported, assume it can run what this one can.
            if let usable = mesh.peerUsable[peer] { return usable.contains(id) }
        }
        return registry.layer(id)?.availability.isUsable ?? false
    }

    private func apply(_ ids: Set<String>) {
        if let peer {
            mesh.setLayers(ids, on: peer)
        } else {
            PeerMesh.applyLayers(ids)
            EventLog.action("devices.layers.local", ["count": ids.count])
        }
    }

    var body: some View {
        List {
            if !connected {
                Section {
                    Label("\(name) is not connected right now.", systemImage: "wifi.slash")
                        .foregroundStyle(.orange)
                }
            }

            Section {
                HStack {
                    Text(stateLine).font(Style.body)
                    Spacer()
                    if let peer, mesh.pendingLayers[peer] != nil {
                        ProgressView().controlSize(.small)
                    } else if peer != nil, mesh.peerLayers[peer!] != nil {
                        Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
                    }
                }
                Button(armed ? "Stop watching" : "Start watching") { toggleArmed() }
                    .disabled(!connected)
            }

            Section("Quick setups") {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        ForEach(LayerPreset.all) { preset in
                            let on = Set(preset.layers) == shown
                            Button {
                                apply(Set(preset.layers.filter(canRun)))
                            } label: {
                                Label(preset.name, systemImage: preset.icon)
                                    .font(Style.caption)
                                    .padding(.horizontal, 12).padding(.vertical, 8)
                                    .background(on ? Color.accentColor.opacity(0.2) : Color.gray.opacity(0.12),
                                                in: Capsule())
                            }
                            .buttonStyle(.plain)
                        }
                        Button {
                            apply([])
                        } label: {
                            Label("All off", systemImage: "xmark")
                                .font(Style.caption)
                                .padding(.horizontal, 12).padding(.vertical, 8)
                                .background(Color.gray.opacity(0.12), in: Capsule())
                        }
                        .buttonStyle(.plain)
                    }
                    .padding(.vertical, 2)
                }
                .disabled(!connected)
            }

            ForEach(LayerGroup.allCases) { group in
                let layers = registry.layers(in: group)
                if !layers.isEmpty {
                    Section {
                        ForEach(layers, id: \.id) { layer in
                            Toggle(isOn: Binding(
                                get: { shown.contains(layer.id) },
                                set: { on in
                                    var next = shown
                                    if on { next.insert(layer.id) } else { next.remove(layer.id) }
                                    apply(next)
                                })) {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(layer.title).font(Style.body)
                                    if !canRun(layer.id) {
                                        Text(peer == nil
                                             ? (layer.availability.reason ?? "Not available on this device")
                                             : "Not available on \(name)")
                                            .font(Style.footnote).foregroundStyle(.secondary)
                                    }
                                }
                            }
                            .disabled(!connected || !canRun(layer.id))
                        }
                    } header: {
                        Label(group.rawValue, systemImage: group.icon)
                    }
                }
            }
        }
        .navigationTitle(name)
        .navigationBarTitleDisplayMode(.inline)
        .onAppear { if let peer { mesh.askLayers(of: peer) } }
    }

    private var armed: Bool {
        if let peer { return mesh.peerArmed[peer] ?? false }
        return engine.isArmed
    }

    private var stateLine: String {
        let n = shown.count
        let layers = n == 0 ? "no layers" : (n == 1 ? "1 layer" : "\(n) layers")
        return (armed ? "Watching" : "Idle") + " · " + layers + " on"
    }

    private func toggleArmed() {
        if let peer {
            mesh.send(command: armed ? "disarm" : "arm", to: peer)
        } else if armed {
            engine.stop()
        } else {
            engine.start()
        }
    }
}
