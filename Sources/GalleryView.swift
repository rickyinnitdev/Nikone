import SwiftUI

struct PreviewTarget: Identifiable {
    let id: Int  // position in library.handles
}

struct GalleryView: View {
    @EnvironmentObject private var library: Library
    @Environment(\.scenePhase) private var phase
    @State private var selecting = false
    @State private var preview: PreviewTarget?

    private let columns = [GridItem(.adaptive(minimum: 108), spacing: 3)]

    var body: some View {
        NavigationStack {
            Group {
                if library.handles.isEmpty {
                    welcome
                } else {
                    grid
                }
            }
            .navigationTitle("Nikone")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { toolbar }
            .safeAreaInset(edge: .bottom) { bottomBar }
        }
        .onChange(of: phase) { phase in
            if phase == .background { library.setOnScreen(false) }
            if phase == .active { library.setOnScreen(true) }
        }
        .fullScreenCover(item: $preview) { PreviewView(index: $0.id) }
        .alert("Something went wrong", isPresented: Binding(
            get: { library.errorMessage != nil && preview == nil },
            set: { if !$0 { library.errorMessage = nil } })) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(library.errorMessage ?? "")
        }
    }

    private var welcome: some View {
        VStack(spacing: 14) {
            Image(systemName: "camera").font(.system(size: 56)).foregroundStyle(.tint)
            Text("Your camera photos will show up here").font(.headline)
            Text("1.  Turn on Wi-Fi on the P600\n2.  Join it in iPhone Settings > Wi-Fi\n3.  Come back and tap Connect")
                .foregroundStyle(.secondary)
            Button("Connect camera") { Task { await library.connect() } }
                .buttonStyle(.borderedProminent)
                .foregroundStyle(.black)
                .disabled(library.loading)
            if library.loading { ProgressView() }
        }
        .padding()
    }

    private var grid: some View {
        ScrollView {
            LazyVGrid(columns: columns, spacing: 3) {
                ForEach(library.handles, id: \.self) { handle in
                    Cell(handle: handle, selecting: selecting)
                        .onTapGesture { tap(handle) }
                        .onLongPressGesture {
                            selecting = true
                            library.selected.insert(handle)
                        }
                }
            }
        }
        .refreshable { await library.connect() }
    }

    private func tap(_ handle: UInt32) {
        if selecting {
            library.selected.formSymmetricDifference([handle])
        } else if !library.downloading, let index = library.handles.firstIndex(of: handle) {
            preview = PreviewTarget(id: index)
        }
    }

    @ToolbarContentBuilder
    private var toolbar: some ToolbarContent {
        ToolbarItem(placement: .navigationBarLeading) {
            Menu {
                Button("Reconnect camera") { Task { await library.connect() } }
                Button("Download all new photos") { library.download(library.handles) }
                    .disabled(library.handles.isEmpty)
                Button("Forget saved history", role: .destructive) { library.forgetSaved() }
            } label: {
                Image(systemName: "ellipsis.circle")
            }
            .disabled(library.loading || library.downloading)
        }
        ToolbarItem(placement: .navigationBarTrailing) {
            if !library.handles.isEmpty {
                Button(selecting ? "Done" : "Select") {
                    selecting.toggle()
                    if !selecting { library.selected.removeAll() }
                }
            }
        }
    }

    @ViewBuilder
    private var bottomBar: some View {
        if !library.handles.isEmpty {
            VStack(spacing: 8) {
                if let progress = library.progress {
                    ProgressView(value: Double(progress.done), total: Double(progress.total))
                }
                Text(library.status).font(.footnote).foregroundStyle(.secondary)
                if !library.transfer.isEmpty {
                    Text(library.transfer).font(.footnote).monospacedDigit()
                }
                if library.downloading {
                    Button("Stop", role: .destructive) { library.cancelDownload() }
                } else if selecting {
                    HStack {
                        Button("Select all") { library.selected = Set(library.handles) }
                        Spacer()
                        Button("Download (\(library.selected.count))") {
                            library.download(library.handles.filter(library.selected.contains))
                        }
                        .disabled(library.selected.isEmpty)
                    }
                } else {
                    Button("Download all") { library.download(library.handles) }
                }
            }
            .padding()
            .frame(maxWidth: .infinity)
            .background(.bar)
        }
    }
}

struct Cell: View {
    @EnvironmentObject private var library: Library
    let handle: UInt32
    let selecting: Bool
    @State private var image: UIImage?

    var body: some View {
        Color(white: 0.14)
            .aspectRatio(1, contentMode: .fit)
            .overlay {
                if let image {
                    Image(uiImage: image).resizable().scaledToFill()
                } else {
                    ProgressView()
                }
            }
            .clipped()
            .contentShape(Rectangle())
            .overlay(alignment: .bottomTrailing) {
                if selecting {
                    Image(systemName: library.selected.contains(handle) ? "checkmark.circle.fill" : "circle")
                        .font(.title3).padding(6).foregroundStyle(.tint)
                }
            }
            .overlay(alignment: .topTrailing) {
                if library.isSaved(handle) {
                    Image(systemName: "arrow.down.circle.fill")
                        .padding(5).foregroundStyle(.white, .green)
                }
            }
            .task(id: library.generation) {
                if let loaded = await library.thumbnail(handle) { image = loaded }
                // The picture first; details (for the "saved" badge) after.
                _ = try? await library.info(handle, isBackground: true)
            }
    }
}
