import SwiftUI
import RecoverDCore

extension RecoverableFileType {
    var sfSymbolName: String {
        switch self {
        case .image: "photo"
        case .video: "film"
        case .audio: "waveform"
        case .document: "doc.richtext"
        case .archive: "archivebox"
        case .executable: "app"
        case .text: "doc.plaintext"
        case .database: "cylinder.split.1x2"
        case .other: "doc"
        case .unknown: "questionmark.folder"
        }
    }

    var filterLabel: String {
        switch self {
        case .image: "Photos"
        case .video: "Videos"
        case .audio: "Audio"
        case .document: "Documents"
        case .archive: "Archives"
        case .executable: "Apps"
        case .text: "Text"
        case .database: "Databases"
        case .other: "Other"
        case .unknown: "Unknown"
        }
    }
}

struct FileTypeFilterBar: View {
    @Binding var enabled: Set<RecoverableFileType>
    @Binding var hideLive: Bool

    private let common: [RecoverableFileType] = [.image, .video, .audio, .document]

    var body: some View {
        HStack(spacing: 8) {
            ForEach(common, id: \.self) { type in
                Toggle(isOn: selection(for: type)) {
                    Label(type.filterLabel, systemImage: type.sfSymbolName)
                }
                .toggleStyle(.button)
                .help("Filter by \(type.filterLabel.lowercased()). You can combine types.")
            }

            let other = enabled.subtracting(common)
            Menu {
                ForEach(RecoverableFileType.allCases.filter { !common.contains($0) }, id: \.self) { type in
                    Toggle(isOn: selection(for: type)) {
                        Label(type.filterLabel, systemImage: type.sfSymbolName)
                    }
                }
            } label: {
                if other.count == 1, let type = other.first {
                    Text(type.filterLabel)
                } else {
                    Text(other.isEmpty ? "More" : "More (\(other.count))")
                }
            }
            .fixedSize()
            .tint(other.isEmpty ? nil : .accentColor)
            Spacer()
            Toggle("Hide existing files", isOn: $hideLive)
                .help("Only show deleted entries and files found by signature.")
        }
    }

    private func selection(for type: RecoverableFileType) -> Binding<Bool> {
        Binding(get: { enabled.contains(type) }, set: { active in
            if active { enabled.insert(type) } else { enabled.remove(type) }
        })
    }
}
