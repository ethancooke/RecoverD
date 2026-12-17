import SwiftUI
import RecoverDCore

struct DevicePickerView: View {
    @Bindable var session: RecoverySessionViewModel
    @State private var refreshing = false

    private var externalDevices: [DeviceInfo] {
        session.devices.filter(\.isLikelyExternalRecoveryTarget)
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 0) {
                sourcePanel
                Divider()
                settingsPanel
                    .frame(width: 332)
                    .background(.background.secondary)
            }
            Divider()
            HStack(spacing: 12) {
                Image(systemName: "lock.shield.fill").foregroundStyle(.tint).font(.title2)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Read-only scan").font(.headline)
                    Text("Results stay in memory until you save a copy.")
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button("Start Scan") { session.startScan() }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.large)
                    .keyboardShortcut(.defaultAction)
                    .disabled(!session.canStart)
            }
            .padding(.horizontal, 24)
            .padding(.vertical, 16)
        }
        .task(id: session.showInternalDevices) {
            while !Task.isCancelled {
                await session.refreshDevices()
                try? await Task.sleep(for: .seconds(2))
            }
        }
    }

    private var sourcePanel: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text("Choose a source").font(.title.bold())
                Spacer()
                Button("Refresh Drives", systemImage: "arrow.clockwise") {
                    refreshing = true
                    Task {
                        await session.refreshDevices()
                        refreshing = false
                    }
                }
                .labelStyle(.iconOnly)
                .buttonStyle(.borderless)
                .disabled(refreshing)
                .symbolEffect(.bounce, value: refreshing)
                .keyboardShortcut("r")
                .help("Refresh connected drives")
            }
            .padding(24)

            if session.devices.isEmpty && session.imageURL == nil {
                VStack(spacing: 12) {
                    Image(systemName: "externaldrive.fill.badge.plus")
                        .font(.system(size: 48))
                        .symbolRenderingMode(.hierarchical)
                        .foregroundStyle(.tint)
                        .padding(.bottom, 4)
                    Text("Connect a drive").font(.title2.weight(.semibold))
                    Text("Insert an SD card or connect a USB drive or external SSD. It will appear here automatically.")
                        .multilineTextAlignment(.center)
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: 295)
                    Text("or").foregroundStyle(.secondary)
                    openImageButton
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                List(selection: $session.selectedID) {
                    if let url = session.imageURL, let imageID = session.imageID {
                        Section("Disk image") {
                            HStack(spacing: 12) {
                                Image(systemName: "opticaldisc").font(.title)
                                VStack(alignment: .leading, spacing: 3) {
                                    Text(url.lastPathComponent).font(.headline)
                                    Text(url.deletingLastPathComponent().path)
                                        .font(.callout).foregroundStyle(.secondary)
                                }
                                .lineLimit(1).truncationMode(.middle)
                            }
                            .padding(.vertical, 6)
                            .tag(imageID)
                        }
                    }

                    if !externalDevices.isEmpty {
                        Section("External drives") {
                            ForEach(externalDevices) { device in
                                DeviceRow(device: device).tag(device.id)
                            }
                        }
                    }
                    if session.showInternalDevices {
                        Section("Internal drives · Information only") {
                            ForEach(session.devices.filter { !$0.isLikelyExternalRecoveryTarget }) { device in
                                DeviceRow(device: device, isInternal: true)
                                    .selectionDisabled()
                            }
                        }
                    }
                }
                .listStyle(.inset)
                .scrollContentBackground(.hidden)
                .padding(.horizontal, 12)
            }
            HStack {
                Toggle("Show internal drives", isOn: $session.showInternalDevices)
                    .help("Internal drives are listed for inspection only.")
                Spacer()
                if !session.devices.isEmpty || session.imageURL != nil {
                    openImageButton
                }
            }
            .padding(20)
        }
        .background(.background)
    }

    private var openImageButton: some View {
        Button("Open Disk Image…", systemImage: "opticaldisc") {
            let panel = NSOpenPanel()
            panel.title = "Choose a disk image or raw file"
            panel.allowsMultipleSelection = false
            panel.canChooseDirectories = false
            panel.canChooseFiles = true
            if panel.runModal() == .OK, let url = panel.url {
                session.chooseImage(url)
            }
        }
        .keyboardShortcut("o")
        .help("Choose a .dmg, .img or raw disk image to scan")
    }

    private var settingsPanel: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                Text("Scan mode").font(.title2.bold())
                modeButton(.quick, symbol: "bolt.fill",
                           detail: "Look for deleted entries on FAT, exFAT and NTFS volumes. A fast first step.")
                modeButton(.deep, symbol: "magnifyingglass",
                           detail: "Also search for file signatures. Takes longer, but can find files after formatting or corruption.")

                if session.scanMode == .deep {
                    Toggle("Include camera RAW", isOn: $session.includeRAWCarve)
                        .help("Look for TIFF and camera RAW files. These can be large and may be incomplete.")
                    Toggle("Include uncertain matches", isOn: $session.tryHarderCarve)
                        .help("Try formats such as ZIP, GIF and MP3 whose exact size can be hard to recover.")
                }

                if let device = session.selectedDevice {
                    Divider()
                    Label("macOS may ask for administrator access to read deleted files.", systemImage: "key")
                        .foregroundStyle(.secondary)
                    if session.scanMode == .quick, let fs = device.filesystemLabel, ["APFS", "HFS+"].contains(fs) {
                        Label("Choose Deep Scan to look for deleted files on \(fs).", systemImage: "info.circle")
                    }
                }
            }
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(24)
        }
    }

    private func modeButton(_ mode: ScanMode, symbol: String, detail: String) -> some View {
        let selected = session.scanMode == mode
        return Button {
            session.scanMode = mode
        } label: {
            VStack(alignment: .leading, spacing: 7) {
                HStack {
                    Image(systemName: symbol).foregroundStyle(.tint)
                    Text(mode == .quick ? "Quick Scan" : "Deep Scan").font(.headline)
                    Spacer()
                    Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                        .foregroundStyle(selected ? Color.accentColor : .secondary)
                }
                Text(detail).foregroundStyle(.secondary).lineSpacing(2)
            }
            .multilineTextAlignment(.leading)
            .padding(14)
            .background(.background, in: RoundedRectangle(cornerRadius: 12))
            .overlay {
                RoundedRectangle(cornerRadius: 12)
                    .strokeBorder(selected ? Color.accentColor : .secondary.opacity(0.25), lineWidth: selected ? 2 : 1)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

private struct DeviceRow: View {
    let device: DeviceInfo
    var isInternal: Bool = false
    @State private var partitionsExpanded = false

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 10) {
                Image(systemName: device.connection.systemImage)
                    .font(.title3)
                    .foregroundStyle(iconColor)
                    .frame(width: 24)

                VStack(alignment: .leading, spacing: 2) {
                    Text(device.displayName)
                        .font(.body)
                        .lineLimit(1)

                    HStack(spacing: 8) {
                        Text(device.connection.displayName)
                        Text("· /dev/r\(device.bsdName)")
                        if let vol = device.volumeName, !vol.isEmpty {
                            Text("· \(vol)")
                        }
                    }
                    .font(.caption)
                    .foregroundStyle(.secondary)

                    if let vendor = device.vendorName, let model = device.modelName,
                       !vendor.isEmpty || !model.isEmpty {
                        Text([vendor, model].compactMap { $0.isEmpty ? nil : $0 }.joined(separator: " "))
                            .font(.caption2)
                            .foregroundStyle(.tertiary)
                    }
                }

                Spacer()

                VStack(alignment: .trailing, spacing: 3) {
                    if let fs = device.filesystemLabel {
                        Text(fs)
                            .font(.caption2.weight(.semibold))
                            .padding(.horizontal, 6)
                            .padding(.vertical, 1)
                            .background(.secondary.opacity(0.18), in: Capsule())
                            .foregroundStyle(.secondary)
                            .help("Detected file system")
                    }
                    Text(device.formattedSize)
                        .font(.caption)
                        .monospacedDigit()
                    if isInternal {
                        Label("Internal", systemImage: "internaldrive")
                            .font(.caption2)
                            .foregroundStyle(.orange)
                    } else if device.isRemovable {
                        Label("Removable", systemImage: "eject")
                            .font(.caption2)
                            .foregroundStyle(.blue)
                    }
                }
            }

            if !device.partitions.isEmpty {
                DisclosureGroup("Partitions (\(device.partitions.count))", isExpanded: $partitionsExpanded) {
                    ForEach(device.partitions) { partition in
                        PartitionRow(partition: partition, depth: 0)
                    }
                }
                .font(.caption)
                .padding(.leading, 34)
            }
        }
        .padding(.vertical, 4)
    }

    private var iconColor: Color {
        if isInternal { return .orange }
        switch device.connection {
        case .usb: return .blue
        case .sdCard: return .teal
        case .thunderbolt: return .purple
        case .fireWire: return .gray
        case .imageFile: return .indigo
        case .network: return .green
        case .internalDisk: return .orange
        case .unknown: return .secondary
        }
    }
}

/// A partition row that recursively nests subpartitions (e.g. APFS volumes inside a container
/// partition). `depth` controls indentation level.
private struct PartitionRow: View {
    let partition: PartitionInfo
    let depth: Int
    @State private var subpartitionsExpanded = false

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 8) {
                Image(systemName: partition.hasSubpartitions ? "cylinder.split.1x2" : "externaldrive.fill")
                    .foregroundStyle(.secondary)
                VStack(alignment: .leading, spacing: 1) {
                    Text(partition.volumeName ?? partition.bsdName)
                    HStack(spacing: 6) {
                        Text("/dev/r\(partition.bsdName)")
                        if let fs = partition.filesystemLabel {
                            Text("· \(fs)")
                        }
                        if let mp = partition.mountPoint {
                            Text("· mounted at \(mp.path)")
                        }
                    }
                    .foregroundStyle(.secondary)
                }
                Spacer()
                Text(partition.formattedSize)
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
            }
            .padding(.vertical, 2)

            if partition.hasSubpartitions {
                DisclosureGroup(
                    "Volumes (\(partition.subpartitions.count))",
                    isExpanded: $subpartitionsExpanded
                ) {
                    ForEach(partition.subpartitions) { sub in
                        PartitionRow(partition: sub, depth: depth + 1)
                    }
                }
                .padding(.leading, 20)
            }
        }
        .padding(.leading, CGFloat(depth) * 20)
    }
}
