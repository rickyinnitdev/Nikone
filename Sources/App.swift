import SwiftUI

@main
struct P600PhotosApp: App {
    @StateObject private var library = Library()

    var body: some Scene {
        WindowGroup {
            GalleryView()
                .environmentObject(library)
                .preferredColorScheme(.dark)
                .tint(.yellow)
        }
    }
}
