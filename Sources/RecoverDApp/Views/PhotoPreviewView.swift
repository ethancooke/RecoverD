import SwiftUI
import AppKit
import RecoverDEngine

/// Full-size photo preview with zoom and scroll. Reads the image from the source on demand,
/// renders it into an `NSImage`, and wipes the source `SecureData` immediately after.
struct PhotoPreviewView: View {
    let contentReader: FileContentReader
    @State private var image: CGImage?
    @State private var isLoading = true
    @State private var loadError: String?
    @State private var zoom: CGFloat = 1.0

    private let maxPreviewBytes: Int64 = 64 * 1024 * 1024 // 64 MB cap for preview

    var body: some View {
        ZStack {
            if let image {
                GeometryReader { geometry in
                    let width = CGFloat(image.width)
                    let height = CGFloat(image.height)
                    let scale = min(geometry.size.width / width, geometry.size.height / height, 1) * zoom
                    ScrollView([.horizontal, .vertical]) {
                        Image(decorative: image, scale: 1)
                            .resizable()
                            .frame(width: width * scale, height: height * scale)
                            .frame(minWidth: geometry.size.width, minHeight: geometry.size.height)
                    }
                    .defaultScrollAnchor(.center)
                    .overlay(alignment: .bottomTrailing) { zoomControls }
                }
            } else if isLoading {
                loadingView
            } else if let loadError {
                errorView(loadError)
            }
        }
        .task { await loadImage() }
    }

    private func loadImage() async {
        isLoading = true
        loadError = nil
        do {
            let decoded = try await contentReader.decodeImage(maxBytes: maxPreviewBytes, pixels: 4096)
            try Task.checkCancellation()
            image = decoded
            isLoading = false
        } catch {
            loadError = "This image couldn’t be previewed. It may be incomplete or in an unsupported format."
            isLoading = false
        }
    }

    private var loadingView: some View {
        VStack(spacing: 12) {
            ProgressView().controlSize(.large)
            Text("Loading image…").foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func errorView(_ message: String) -> some View {
        VStack(spacing: 12) {
            Image(systemName: "photo.badge.exclamationmark")
                .font(.system(size: 48))
                .foregroundStyle(.orange)
            Text(message)
                .multilineTextAlignment(.center)
                .foregroundStyle(.secondary)
                .padding(.horizontal)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var zoomControls: some View {
        HStack(spacing: 8) {
            Button { withAnimation { zoom = max(0.25, zoom - 0.25) } } label: {
                Image(systemName: "minus.magnifyingglass")
            }
            .disabled(zoom <= 0.25)
            .help("Zoom out")
            Text("\(Int(zoom * 100))%")
                .font(.caption)
                .monospacedDigit()
                .frame(width: 44)
            Button { withAnimation { zoom = min(4.0, zoom + 0.25) } } label: {
                Image(systemName: "plus.magnifyingglass")
            }
            .disabled(zoom >= 4)
            .help("Zoom in")
            Button { withAnimation { zoom = 1.0 } } label: {
                Image(systemName: "arrow.up.left.and.arrow.down.right")
            }
            .help("Fit to window")
        }
        .padding(8)
        .background(.thinMaterial)
        .cornerRadius(8)
        .padding(12)
    }
}
