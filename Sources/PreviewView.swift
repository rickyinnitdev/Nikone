import SwiftUI

struct PreviewView: View {
    @EnvironmentObject private var library: Library
    @Environment(\.dismiss) private var dismiss
    @State var index: Int
    @State private var image: UIImage?
    @State private var file: URL?
    @State private var failure: String?

    private var handle: UInt32 { library.handles[index] }

    var body: some View {
        VStack {
            HStack {
                Button("Close") { dismiss() }
                Spacer()
                Text(library.infos[handle]?.name ?? "").font(.headline)
                Spacer()
                if let file {
                    ShareLink(item: file) { Image(systemName: "square.and.arrow.up") }
                } else {
                    Image(systemName: "square.and.arrow.up").foregroundStyle(.secondary)
                }
            }
            .padding()

            ZStack {
                if let image {
                    ZoomableImage(image: image)
                } else if let failure {
                    Text(failure).multilineTextAlignment(.center).padding()
                } else {
                    ProgressView(library.transfer.isEmpty ? "Loading photo..." : library.transfer)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)

            if library.downloading {
                Text("\(library.status)  \(library.transfer)").font(.footnote)
            }
            HStack {
                Button { index -= 1 } label: { Image(systemName: "chevron.left").padding() }
                    .disabled(index == 0)
                Spacer()
                Button(library.isSaved(handle) ? "Saved" : "Save to Photos") {
                    library.download([handle])
                }
                .disabled(library.downloading || library.isSaved(handle))
                Spacer()
                Button { index += 1 } label: { Image(systemName: "chevron.right").padding() }
                    .disabled(index >= library.handles.count - 1)
            }
            .padding(.horizontal)
        }
        .task(id: index) { await load() }
        .alert("Something went wrong", isPresented: Binding(
            get: { library.errorMessage != nil },
            set: { if !$0 { library.errorMessage = nil } })) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(library.errorMessage ?? "")
        }
    }

    private func load() async {
        let wanted = handle
        image = nil
        file = nil
        failure = nil
        do {
            let data = try await library.original(wanted)
            try Task.checkCancellation()
            image = Library.preview(data)
            if image == nil { failure = "This photo could not be shown." }
            let name = library.infos[wanted]?.name ?? "photo.jpg"
            let url = FileManager.default.temporaryDirectory.appendingPathComponent(name)
            try data.write(to: url)
            file = url
        } catch is CancellationError {
        } catch {
            failure = error.localizedDescription
        }
    }
}

/// Pinch or double-tap to zoom.
struct ZoomableImage: UIViewRepresentable {
    let image: UIImage

    func makeUIView(context: Context) -> ZoomView { ZoomView(image: image) }
    func updateUIView(_ view: ZoomView, context: Context) {}
}

final class ZoomView: UIScrollView, UIScrollViewDelegate {
    private let picture: UIImageView
    private var laidOut = CGSize.zero

    init(image: UIImage) {
        picture = UIImageView(image: image)
        super.init(frame: .zero)
        picture.contentMode = .scaleAspectFit
        addSubview(picture)
        delegate = self
        maximumZoomScale = 5
        showsVerticalScrollIndicator = false
        showsHorizontalScrollIndicator = false
        let tap = UITapGestureRecognizer(target: self, action: #selector(doubleTap))
        tap.numberOfTapsRequired = 2
        addGestureRecognizer(tap)
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    override func layoutSubviews() {
        super.layoutSubviews()
        guard bounds.size != laidOut else { return }
        laidOut = bounds.size
        zoomScale = 1
        picture.frame = CGRect(origin: .zero, size: bounds.size)
        contentSize = bounds.size
    }

    func viewForZooming(in scrollView: UIScrollView) -> UIView? { picture }

    @objc private func doubleTap() {
        setZoomScale(zoomScale > 1 ? 1 : 3, animated: true)
    }
}
