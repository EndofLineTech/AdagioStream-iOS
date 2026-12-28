import SwiftUI
import UIKit

/// `AsyncImage` for Audiobookshelf covers (2vs3): loads through `ImageCacheService`, which
/// fetches the cover with the account's token in the header. `AsyncImage` would go through
/// the shared URLCache and send no token.
struct CoverImage<Placeholder: View>: View {
    let url: URL
    @ViewBuilder let placeholder: () -> Placeholder
    @State private var image: UIImage?

    var body: some View {
        Group {
            if let image {
                Image(uiImage: image).resizable().scaledToFit()
            } else {
                placeholder()
            }
        }
        .task(id: url) {
            image = nil
            image = await ImageCacheService.shared.image(for: url)
        }
    }
}
