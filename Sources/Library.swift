import ImageIO
import Photos
import SwiftUI

@MainActor
final class Library: ObservableObject {
    @Published var handles: [UInt32] = []
    @Published var infos: [UInt32: PhotoInfo] = [:]
    @Published var selected: Set<UInt32> = []
    @Published var connected = false
    @Published var loading = false
    @Published var status = ""
    @Published var transfer = ""  // progress of the photo being fetched
    @Published var generation = 0  // bumped to load missing thumbnails
    @Published var progress: (done: Int, total: Int)?
    @Published var errorMessage: String?
    @Published private(set) var saved = Set(UserDefaults.standard.stringArray(forKey: "saved") ?? [])

    private let camera = CameraClient()
    private let thumbnails = NSCache<NSNumber, UIImage>()
    private var originals: [(handle: UInt32, data: Data)] = []
    private var downloadTask: Task<Void, Never>?
    private var thumbnailsStopped = false

    var downloading: Bool { progress != nil }

    func isSaved(_ handle: UInt32) -> Bool {
        infos[handle].map { saved.contains($0.key) } ?? false
    }

    func connect() async {
        guard !loading, !downloading else { return }
        loading = true
        status = "Connecting to camera..."
        defer { loading = false }
        do {
            await camera.disconnect()
            let found = try await camera.run { try await $0.jpegHandles() }
            // Handles may be reused after the card changes, so forget cached data.
            thumbnails.removeAllObjects()
            originals.removeAll()
            infos.removeAll()
            selected.removeAll()
            handles = found
            generation += 1
            connected = true
            thumbnailsStopped = false
            status = found.isEmpty ? "No JPEG photos on the camera." : "\(found.count) photos"
        } catch {
            connected = false
            status = ""
            errorMessage = "\(describe(error))\n\nTurn on the camera's Wi-Fi and join it in "
                + "Settings > Wi-Fi. Also check that Settings > Nikone > Local Network is on."
        }
    }

    /// The message, with the app version so that it is clear which build it came from.
    func describe(_ error: Error) -> String {
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString")
        return "\(error.localizedDescription)\n(Nikone \(version ?? "?"))"
    }

    /// Ends the camera session when the app leaves the screen. Otherwise iOS freezes the app with
    /// the session open, and the camera may refuse the next connection.
    func setOnScreen(_ onScreen: Bool) {
        var time = UIBackgroundTaskIdentifier.invalid
        let finish = {
            UIApplication.shared.endBackgroundTask(time)
            time = .invalid
        }
        time = UIApplication.shared.beginBackgroundTask(expirationHandler: finish)
        Task {
            if onScreen {
                await camera.setPaused(false)
                generation += 1
            } else {
                await camera.setPaused(true)
            }
            finish()
        }
    }

    func info(_ handle: UInt32, isBackground: Bool) async throws -> PhotoInfo {
        if let known = infos[handle] { return known }
        let new = try await camera.run(isBackground: isBackground) { try await $0.info(handle) }
        infos[handle] = new
        return new
    }

    /// Nil if the camera has none, or if it is not known yet.
    func thumbnail(_ handle: UInt32) async -> UIImage? {
        if let cached = thumbnails.object(forKey: NSNumber(value: handle)) { return cached }
        do {
            let data = try await camera.run(isBackground: true) { try await $0.thumbnail(handle) }
            guard let image = UIImage(data: data) else { return nil }
            thumbnails.setObject(image, forKey: NSNumber(value: handle))
            return image
        } catch let error as LinkError {
            thumbnailsStopped = true
            if !downloading { status = "\(error.message)\nPull down to reconnect." }
        } catch {}
        return nil
    }

    /// Full JPEG, keeping the last few in memory.
    func original(_ handle: UInt32) async throws -> Data {
        if let hit = originals.first(where: { $0.handle == handle }) { return hit.data }
        let size = try await info(handle, isBackground: false).size
        let started = Date()
        transfer = String(format: "Fetching %.1f MB...", Double(size) / 1_000_000)
        defer { transfer = "" }
        let data = try await camera.photo(handle, size: size) { done in
            let speed = Double(done) / 1000 / max(Date().timeIntervalSince(started), 0.1)
            let text = String(format: "%.1f of %.1f MB at %.0f KB/s",
                              Double(done) / 1_000_000, Double(size) / 1_000_000, speed)
            Task { @MainActor in self.transfer = text }
        }
        originals.append((handle, data))
        if originals.count > 4 { originals.removeFirst() }
        if thumbnailsStopped {  // the camera is back
            thumbnailsStopped = false
            generation += 1
        }
        return data
    }

    nonisolated static func preview(_ data: Data) -> UIImage? {
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: 2560,
        ]
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
        else { return nil }
        return UIImage(cgImage: image)
    }

    func download(_ wanted: [UInt32]) {
        guard !downloading, !wanted.isEmpty else { return }
        progress = (0, wanted.count)
        downloadTask = Task {
            UIApplication.shared.isIdleTimerDisabled = true  // keep the screen on
            var new = 0
            do {
                let access = await PHPhotoLibrary.requestAuthorization(for: .addOnly)
                guard access == .authorized || access == .limited else {
                    throw CocoaError(.userCancelled, userInfo: [NSLocalizedDescriptionKey:
                        "Allow adding photos in Settings > Nikone > Photos."])
                }
                for (index, handle) in wanted.enumerated() {
                    try Task.checkCancellation()
                    let details = try await info(handle, isBackground: false)
                    status = "\(index + 1) of \(wanted.count): \(details.name)"
                    if !saved.contains(details.key) {
                        try await save(try await original(handle), name: details.name)
                        saved.insert(details.key)
                        UserDefaults.standard.set(Array(saved), forKey: "saved")
                        new += 1
                    }
                    progress = (index + 1, wanted.count)
                }
                selected.removeAll()
                status = "Saved \(new) new photos (\(wanted.count) checked)."
            } catch is CancellationError {
                status = "Stopped. Saved \(new) photos."
            } catch {
                status = "Saved \(new) photos before an error."
                errorMessage = describe(error)
            }
            progress = nil
            UIApplication.shared.isIdleTimerDisabled = false
        }
    }

    func cancelDownload() {
        downloadTask?.cancel()
        status = "Stopping..."
    }

    private func save(_ data: Data, name: String) async throws {
        try await PHPhotoLibrary.shared().performChanges {
            let options = PHAssetResourceCreationOptions()
            options.originalFilename = name
            PHAssetCreationRequest.forAsset().addResource(with: .photo, data: data, options: options)
        }
    }

    func forgetSaved() {
        saved.removeAll()
        UserDefaults.standard.removeObject(forKey: "saved")
    }
}
