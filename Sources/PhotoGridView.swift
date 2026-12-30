import SwiftUI

/// A folder of pictures, laid out like the Photos library.
struct PhotoGridView: View {
    @Environment(\.dismiss) private var dismiss
    let photos: PhotoSet

    private struct Selection: Identifiable {
        let id: Int
    }

    @State private var selected: Selection?
    @State private var slideshow = false
    @State private var favoritesOnly = false
    @State private var favorites = Favorites.all

    private var visible: [URL] {
        favoritesOnly ? photos.urls.filter { favorites.contains(Favorites.id($0)) } : photos.urls
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 110), spacing: 2)], spacing: 2) {
                    ForEach(visible, id: \.self) { url in
                        Thumbnail(url: url)
                            .aspectRatio(1, contentMode: .fit)
                            .overlay(alignment: .bottomLeading) {
                                if favorites.contains(Favorites.id(url)) {
                                    Image(systemName: "heart.fill").font(.caption).padding(5)
                                }
                            }
                            .onTapGesture {
                                if let index = photos.urls.firstIndex(of: url) {
                                    selected = Selection(id: index)
                                }
                            }
                    }
                }
            }
            .overlay {
                if visible.isEmpty {
                    ContentUnavailableView(
                        favoritesOnly ? "No Favorites" : "No Photos",
                        systemImage: "photo.on.rectangle",
                        description: Text(favoritesOnly ? "Tap the heart on a photo to add it." : "This folder has no pictures."))
                }
            }
            .navigationTitle(photos.title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Close", systemImage: "xmark") { dismiss() }
                }
                ToolbarItemGroup(placement: .primaryAction) {
                    Button("Favorites only", systemImage: favoritesOnly ? "heart.fill" : "heart") {
                        favoritesOnly.toggle()
                    }
                    Button("Slideshow", systemImage: "play.fill") { slideshow = true }
                        .disabled(visible.isEmpty)
                }
            }
        }
        .fullScreenCover(item: $selected, onDismiss: { favorites = Favorites.all }) { selection in
            PhotoViewer(photos: photos, start: selection.id)
                .presentationBackground(.clear)
        }
        .fullScreenCover(isPresented: $slideshow) {
            SlideshowView(urls: visible)
        }
    }
}
