import SwiftUI
import AppKit
import UniformTypeIdentifiers
import RecoverDEngine

/// Full-size photo preview with zoom and scroll. Reads the image from the source on demand,
/// renders it into an `NSImage`, and wipes the source `SecureData` immediately after.
struct PhotoPreviewView: View {
    let contentReader: FileContentReader
    @State private var image: CGImage?
    @State private var isLoading = true
    @State private var loadError: String?
    @State private var partial = false
    @State private var embedded = false
    @State private var saving = false
    @State private var saveMessage: String?
    @State private var zoom: CGFloat = 1.0

    private var hasEmbeddedJPEG: Bool { contentReader.embeddedJPEGReader != nil }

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
        .safeAreaInset(edge: .top) {
            if partial || hasEmbeddedJPEG, let image {
                HStack {
                    Label(saveMessage ?? (embedded
                        ? "Showing the camera’s embedded JPEG. Use Recover Selected for the original file."
                        : hasEmbeddedJPEG ? "This photo also contains a JPEG preview."
                        : "Partial photo. Missing areas may look gray or distorted."), systemImage: "photo")
                    Spacer()
                    Button(hasEmbeddedJPEG ? "Save Embedded JPEG…" : "Save Partial JPEG…") { save(image) }
                        .disabled(saving)
                        .help(hasEmbeddedJPEG ? "Save the original embedded JPEG without re-encoding."
                            : "Save a new JPEG from this preview, up to 4096 pixels on its longest side.")
                }
                .padding(10)
                .background(.bar)
            }
        }
        .task { await loadImage() }
    }

    private func save(_ image: CGImage) {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.jpeg]
        let stem = (contentReader.file.displayName as NSString).lastPathComponent
        panel.nameFieldStringValue = (stem as NSString).deletingPathExtension + (hasEmbeddedJPEG ? "_preview.jpg" : "_partial.jpg")
        guard panel.runModal() == .OK, let url = panel.url else { return }
        saving = true
        Task {
            defer { saving = false }
            do {
                if hasEmbeddedJPEG {
                    try await contentReader.exportEmbeddedJPEG(to: url)
                    saveMessage = "Embedded JPEG saved."
                } else {
                    try await FileContentReader.exportPartialPhoto(image, to: url)
                    saveMessage = "Partial JPEG saved."
                }
            } catch {
                saveMessage = "Couldn’t save this JPEG."
            }
        }
    }

    private func loadImage() async {
        isLoading = true
        loadError = nil
        do {
            let decoded = try await contentReader.decodePhoto(maxBytes: maxPreviewBytes)
            try Task.checkCancellation()
            image = decoded.image
            partial = decoded.partial
            embedded = decoded.embedded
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
