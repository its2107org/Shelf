import SwiftUI

struct RootView: View {
    @EnvironmentObject private var library: Library

    var body: some View {
        SavedView()
        .safeAreaInset(edge: .top) {
            if library.storageFailed {
                Label("Shelf couldn't open your saved list. Nothing has been deleted; new shares are kept safe until it opens. Close Shelf fully and open it again, or restart your iPhone.",
                      systemImage: "exclamationmark.triangle.fill")
                    .font(.footnote)
                    .padding(10)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Color.yellow.opacity(0.3))
            }
        }
    }
}
