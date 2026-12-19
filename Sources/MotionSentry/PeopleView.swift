import SwiftUI

/// Everyone face memory knows, with the names it has learned.
///
/// Tap someone to name or rename them — a typed name always beats one that was
/// overheard. Swipe to forget one person. Nothing here leaves this phone.
struct PeopleView: View {
    @ObservedObject private var gallery = FaceGallery.shared
    @Environment(\.dismiss) private var dismiss
    @State private var editing: FaceGallery.Person?
    @State private var draftName = ""
    @State private var confirmForgetAll = false
    @State private var learnNames = FaceGallery.shared.learnNames
    @State private var share = FaceGallery.shared.shareWithGroup

    private static let sameDay: DateFormatter = {
        let f = DateFormatter(); f.dateFormat = "h:mm a"; return f
    }()
    private static let otherDay: DateFormatter = {
        let f = DateFormatter(); f.dateFormat = "MMM d, h:mm a"; return f
    }()

    var body: some View {
        // Read so SwiftUI redraws when the camera side changes the gallery.
        let _ = gallery.revision
        let everyone = gallery.snapshot()
        let named = everyone.filter { $0.name != nil }
            .sorted { $0.lastSeen > $1.lastSeen }
        let unnamed = everyone.filter { $0.name == nil }
            .sorted { $0.lastSeen > $1.lastSeen }

        NavigationStack {
            List {
                Section {
                    Toggle("Learn names when they're said", isOn: $learnNames)
                        .onChange(of: learnNames) { _, on in gallery.learnNames = on }
                } footer: {
                    Text("With \"Remember faces and names\" on, the app listens on this phone for a name being said — \"hey Mike\", \"this is Sarah\" — and gives it to whoever is in view. It only names someone once it has heard the same name with them more than once.")
                }

                Section {
                    Toggle("Share with my other cameras", isOn: $share)
                        .onChange(of: share) { _, on in gallery.shareWithGroup = on }
                    if share {
                        LabeledContent("Status", value: syncStatus)
                    }
                } footer: {
                    Text("Every camera running this app in your group uses one list of faces and names, so someone seen at one location is recognized at the other. Forgetting someone removes them from every camera.")
                }

                if everyone.isEmpty {
                    Section {
                        Text("Nobody yet. Switch on \"Remember faces and names\" in Layers and point the camera at people.")
                            .foregroundStyle(.secondary)
                    }
                }

                if !named.isEmpty {
                    Section("Named") {
                        ForEach(named) { row($0) }
                            .onDelete { idx in idx.forEach { gallery.forget(named[$0].label) } }
                    }
                }
                if !unnamed.isEmpty {
                    Section("Not named yet") {
                        ForEach(unnamed) { row($0) }
                            .onDelete { idx in idx.forEach { gallery.forget(unnamed[$0].label) } }
                    }
                }
            }
            .navigationTitle("People")
            .onAppear { FaceSync.shared.start(); FaceSync.shared.syncSoon() }
            .refreshable { FaceSync.shared.syncSoon() }
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    if !everyone.isEmpty {
                        Button("Forget everyone", role: .destructive) { confirmForgetAll = true }
                    }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Done") { dismiss() }
                }
            }
            .confirmationDialog("Forget everyone?", isPresented: $confirmForgetAll,
                                titleVisibility: .visible) {
                Button("Forget everyone", role: .destructive) { gallery.forgetEveryone() }
            } message: {
                Text("Every face, name and picture is deleted from this phone and from your other cameras.")
            }
            .alert("Name", isPresented: Binding(get: { editing != nil },
                                                set: { if !$0 { editing = nil } })) {
                TextField("Name", text: $draftName)
                    .textInputAutocapitalization(.words)
                Button("Save") {
                    if let p = editing { gallery.rename(p.label, to: draftName) }
                    editing = nil
                }
                Button("Cancel", role: .cancel) { editing = nil }
            } message: {
                Text("Leave it empty to let the app learn the name by listening again.")
            }
        }
    }

    private func row(_ p: FaceGallery.Person) -> some View {
        Button {
            draftName = p.name ?? ""
            editing = p
        } label: {
            HStack(spacing: 12) {
                thumbnail(p.label)
                VStack(alignment: .leading, spacing: 3) {
                    Text(p.displayName).font(.headline)
                    Text("Seen \(p.sightings) time\(p.sightings == 1 ? "" : "s") · last \(when(p.lastSeen))")
                        .font(.caption).foregroundStyle(.secondary)
                    if p.name == nil, let heard = bestGuess(p) {
                        Text("Heard nearby: \(heard)")
                            .font(.caption).foregroundStyle(.orange)
                    } else if p.nameIsManual == true {
                        Text("Named by you").font(.caption2).foregroundStyle(.secondary)
                    }
                }
                Spacer(minLength: 0)
            }
            .frame(minHeight: 56)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func thumbnail(_ label: Int) -> some View {
        let url = gallery.thumbnailURL(for: label)
        return Group {
            if let img = UIImage(contentsOfFile: url.path) {
                Image(uiImage: img).resizable().scaledToFill()
            } else {
                Image(systemName: "person.crop.circle.fill")
                    .resizable().foregroundStyle(.secondary)
            }
        }
        .frame(width: 48, height: 48)
        .clipShape(Circle())
    }

    private var syncStatus: String {
        let sync = FaceSync.shared
        if let t = sync.lastSuccess { return "\(sync.lastResult) · \(when(t))" }
        return sync.lastResult
    }

    private func when(_ d: Date) -> String {
        Calendar.current.isDateInToday(d)
            ? PeopleView.sameDay.string(from: d)
            : PeopleView.otherDay.string(from: d)
    }

    /// The name leading so far, before it has enough evidence to be shown.
    private func bestGuess(_ p: FaceGallery.Person) -> String? {
        p.nameVotes?.max { $0.value < $1.value }?.key
    }
}
