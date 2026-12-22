import AppKit
import SwiftUI

/// Dedicated **Tools → Media → Manager** window for generating AI images (Nano Banana 3 Cloud + Local Metal Diffusion)
/// and managing all media created across the app, main chats, and sub-conversations.
struct MediaManagerWindowView: View {
    @ObservedObject var media: MediaManagerViewModel
    @State private var showModelDownloader: Bool = false
    @State private var lightboxItem: MediaItem? = nil

    private let columns = [
        GridItem(.adaptive(minimum: 155, maximum: 200), spacing: 12)
    ]

    var body: some View {
        HStack(spacing: 0) {
            // Left: Image Generation Studio (fixed clean width — no nested NSSplitView glitches)
            studioSidebar
                .frame(width: 330)
                .background(Color(nsColor: .windowBackgroundColor))

            Divider()

            // Right: Toolbar + Selected Preview + Responsive Thumbnail Grid
            galleryPane
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .frame(minWidth: 920, idealWidth: 1040, minHeight: 620, idealHeight: 700)
        .sheet(item: $lightboxItem) { item in
            MediaLightboxSheet(
                item: item,
                imageURL: media.fileURL(for: item),
                onOpenInPreview: { media.openInDefaultApp(item) },
                onCopy: { media.copyImageToClipboard(item) },
                onAttachToChat: {
                    media.attachToChat(item)
                    lightboxItem = nil
                },
                onShowInFinder: { media.openInFinder(item) },
                onReusePrompt: {
                    media.reusePrompt(item)
                    lightboxItem = nil
                }
            )
        }
        .onAppear {
            media.refreshLibrary()
            media.refreshLocalModels()
        }
    }

    // MARK: - Left Studio Sidebar

    private var studioSidebar: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                HStack(spacing: 10) {
                    Image(systemName: "photo.stack.fill")
                        .font(.title2)
                        .foregroundStyle(Color.accentColor)
                    VStack(alignment: .leading, spacing: 1) {
                        Text("Picture Studio")
                            .font(.headline)
                        Text("Nano Banana 3, Local Metal & MCP")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }

                GroupBox("Image Backend") {
                    VStack(alignment: .leading, spacing: 8) {
                        Picker("Backend", selection: $media.selectedBackend) {
                            ForEach(ImageGenerationBackend.allCases) { b in
                                Text(b.displayName).tag(b)
                            }
                        }
                        .labelsHidden()
                        .frame(maxWidth: .infinity, alignment: .leading)

                        if media.selectedBackend == .localMetal {
                            if media.availableLocalModels.isEmpty {
                                Text("No local image models found yet. Download one below to generate offline on Metal.")
                                    .font(.caption2)
                                    .foregroundStyle(.orange)
                            } else {
                                VStack(alignment: .leading, spacing: 4) {
                                    Text("Local Model")
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                    Picker("Local Model", selection: $media.selectedLocalModelURL) {
                                        ForEach(media.availableLocalModels, id: \.self) { url in
                                            Text(url.lastPathComponent).tag(Optional(url))
                                        }
                                    }
                                    .labelsHidden()
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                }
                            }

                            HStack(spacing: 8) {
                                Text("Steps: \(Int(media.localSteps))")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .frame(width: 62, alignment: .leading)
                                Slider(value: $media.localSteps, in: 4...30, step: 1)
                            }

                            HStack(spacing: 6) {
                                Circle()
                                    .fill(media.sdCLIAvailable ? Color.green : Color.orange)
                                    .frame(width: 7, height: 7)
                                Text(media.sdCLIAvailable ? "Metal sd-cli ready" : "sd-cli not found in ~/.local/bin")
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                            }
                        } else if media.selectedBackend == .mcpServer {
                            if media.availableMCPServers.isEmpty {
                                Text("No External MCP servers configured. Add one in Settings (⌘,) → MCP Servers.")
                                    .font(.caption2)
                                    .foregroundStyle(.orange)
                            } else {
                                VStack(alignment: .leading, spacing: 6) {
                                    Text("MCP Server")
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                    Picker("MCP Server", selection: Binding(
                                        get: { media.selectedMCPServerID ?? media.availableMCPServers.first?.id },
                                        set: { media.selectedMCPServerID = $0 }
                                    )) {
                                        ForEach(media.availableMCPServers) { srv in
                                            Text(srv.name).tag(Optional(srv.id))
                                        }
                                    }
                                    .labelsHidden()
                                    .frame(maxWidth: .infinity, alignment: .leading)

                                    HStack {
                                        Text("Resolution")
                                            .font(.caption)
                                            .foregroundStyle(.secondary)
                                        Spacer()
                                        Picker("Resolution", selection: $media.mcpResolution) {
                                            Text("256px (Fast)").tag(256)
                                            Text("384px (Balanced)").tag(384)
                                            Text("512px (Detailed)").tag(512)
                                        }
                                        .labelsHidden()
                                        .frame(width: 145)
                                    }

                                    HStack(spacing: 8) {
                                        Text("Steps: \(Int(media.mcpSteps))")
                                            .font(.caption)
                                            .foregroundStyle(.secondary)
                                            .frame(width: 62, alignment: .leading)
                                        Slider(value: $media.mcpSteps, in: 4...20, step: 1)
                                    }

                                    Text("Generates remotely via `/v1/images/generations` or MCP `generate_image` tool.")
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                }
                            }
                        } else {
                            Text("Uses your Google Gemini API key (Settings ⌘,) with `\(media.selectedBackend.rawValue)`.")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(6)
                }

                GroupBox("Prompt") {
                    VStack(alignment: .leading, spacing: 8) {
                        ZStack(alignment: .topLeading) {
                            TextEditor(text: $media.promptText)
                                .font(.body)
                                .scrollContentBackground(.hidden)
                                .padding(6)
                                .frame(height: 96)
                                .background(Color(nsColor: .textBackgroundColor))
                                .clipShape(RoundedRectangle(cornerRadius: 6))
                                .overlay(
                                    RoundedRectangle(cornerRadius: 6)
                                        .stroke(Color.secondary.opacity(0.25), lineWidth: 1)
                                )
                            if media.promptText.isEmpty {
                                Text("Describe the image you want to create…")
                                    .font(.body)
                                    .foregroundStyle(.tertiary)
                                    .padding(.horizontal, 10)
                                    .padding(.vertical, 8)
                                    .allowsHitTesting(false)
                            }
                        }

                        if media.selectedBackend == .localMetal || media.selectedBackend == .mcpServer {
                            TextField("Negative prompt (optional, e.g. blurry, watermark)", text: $media.negativePromptText)
                                .textFieldStyle(.roundedBorder)
                                .font(.caption)
                        }

                        HStack {
                            Text("Aspect Ratio")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            Spacer()
                            Picker("Aspect Ratio", selection: $media.selectedAspectRatio) {
                                ForEach(ImageAspectRatio.allCases) { r in
                                    Text(r.label).tag(r)
                                }
                            }
                            .labelsHidden()
                            .frame(width: 155)
                        }

                        Button {
                            media.generateFromUI()
                        } label: {
                            if media.isGenerating {
                                HStack(spacing: 6) {
                                    ProgressView().controlSize(.small)
                                    Text("Creating image…")
                                }
                                .frame(maxWidth: .infinity)
                            } else {
                                HStack(spacing: 6) {
                                    Image(systemName: "wand.and.stars")
                                    Text("Generate Image")
                                }
                                .frame(maxWidth: .infinity)
                            }
                        }
                        .buttonStyle(.borderedProminent)
                        .disabled(media.isGenerating || media.promptText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)

                        if media.isGenerating, let startedAt = media.generationStartedAt {
                            TimelineView(.periodic(from: startedAt, by: 1.0)) { ctx in
                                let elapsed = max(0, ctx.date.timeIntervalSince(startedAt))
                                let total = max(1.0, media.generationEstimatedSeconds)
                                VStack(alignment: .leading, spacing: 4) {
                                    ProgressView(value: min(0.95, elapsed / total), total: 1.0)
                                        .progressViewStyle(.linear)
                                    Text(AIImageGenerator.formatETA(elapsed: elapsed, estimatedTotal: total))
                                        .font(.caption2.monospacedDigit())
                                        .foregroundStyle(.secondary)
                                }
                            }
                        } else if !media.statusMessage.isEmpty {
                            Text(media.statusMessage)
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                        if let err = media.errorMessage {
                            Text(err)
                                .font(.caption2)
                                .foregroundStyle(.red)
                                .textSelection(.enabled)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(6)
                }

                DisclosureGroup("Local Image Models (\(media.availableLocalModels.count) installed)", isExpanded: $showModelDownloader) {
                    VStack(alignment: .leading, spacing: 8) {
                        ForEach(DownloadableImageModel.catalog) { m in
                            let installed = media.isLocalModelInstalled(m)
                            HStack(alignment: .top, spacing: 8) {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(m.name)
                                        .font(.caption.weight(.semibold))
                                    Text("\(m.sizeLabel) • \(m.summary)")
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                }
                                Spacer(minLength: 4)
                                if installed {
                                    Label("Installed", systemImage: "checkmark.circle.fill")
                                        .font(.caption2)
                                        .foregroundStyle(.green)
                                        .fixedSize()
                                } else if media.activeDownloadID == m.id {
                                    Button("Cancel") {
                                        media.cancelDownload()
                                    }
                                    .buttonStyle(.bordered)
                                    .controlSize(.mini)
                                } else {
                                    Button("Download") {
                                        media.startDownload(m)
                                    }
                                    .buttonStyle(.bordered)
                                    .controlSize(.mini)
                                    .disabled(media.activeDownloadID != nil)
                                }
                            }
                            .padding(6)
                            .background(Color(nsColor: .controlBackgroundColor))
                            .clipShape(RoundedRectangle(cornerRadius: 6))
                        }

                        if media.activeDownloadID != nil {
                            ProgressView(value: media.downloadProgress)
                            Text(media.downloadStatusText)
                                .font(.caption2.monospacedDigit())
                                .foregroundStyle(.secondary)
                        }
                    }
                    .padding(.top, 6)
                }
                .font(.caption.weight(.semibold))
            }
            .padding(14)
        }
    }

    // MARK: - Right Gallery Pane

    private var galleryPane: some View {
        VStack(spacing: 0) {
            // Top search & utility bar
            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass")
                    .foregroundStyle(.secondary)
                TextField("Search generated images by prompt or model…", text: $media.searchQuery)
                    .textFieldStyle(.plain)
                Spacer()
                Text("\(media.filteredItems.count) item\(media.filteredItems.count == 1 ? "" : "s")")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Button {
                    media.refreshLibrary()
                    media.refreshLocalModels()
                } label: {
                    Image(systemName: "arrow.clockwise")
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .help("Refresh Media Library")

                Button {
                    media.openMediaFolderInFinder()
                } label: {
                    Label("Folder", systemImage: "folder")
                        .font(.caption)
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .background(.bar)

            Divider()

            if media.filteredItems.isEmpty {
                VStack(spacing: 10) {
                    Image(systemName: "photo.on.rectangle.angled")
                        .font(.system(size: 40))
                        .foregroundStyle(.secondary)
                    Text("No generated images yet")
                        .font(.headline)
                    Text("Generate an image on the left with Nano Banana 3 or Local Metal Diffusion, or ask the AI inside any chat or sub-conversation to generate one.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                        .frame(maxWidth: 380)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                // Fixed, rock-solid Selected Preview Header
                if let current = media.selectedItem {
                    selectedPreviewHeader(for: current)
                    Divider()
                }

                // Clean bounded thumbnail grid
                ScrollView {
                    LazyVGrid(columns: columns, alignment: .leading, spacing: 12) {
                        ForEach(media.filteredItems) { item in
                            MediaThumbnailCard(
                                item: item,
                                imageURL: media.fileURL(for: item),
                                isSelected: media.selectedItem?.id == item.id,
                                onSelect: { media.selectedItemID = item.id },
                                onDoubleClick: {
                                    media.selectedItemID = item.id
                                    lightboxItem = item
                                }
                            )
                        }
                    }
                    .padding(14)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
    }

    private func selectedPreviewHeader(for current: MediaItem) -> some View {
        let imgURL = media.fileURL(for: current)
        return HStack(alignment: .top, spacing: 16) {
            ZStack {
                RoundedRectangle(cornerRadius: 10)
                    .fill(Color(nsColor: .controlBackgroundColor))
                if let nsImg = MediaImageCache.shared.image(for: imgURL) {
                    Image(nsImage: nsImg)
                        .resizable()
                        .scaledToFit()
                        .padding(4)
                } else {
                    Image(systemName: "photo")
                        .font(.title)
                        .foregroundStyle(.secondary)
                }
            }
            .frame(width: 260, height: 195)
            .clipShape(RoundedRectangle(cornerRadius: 10))
            .overlay(
                RoundedRectangle(cornerRadius: 10)
                    .stroke(Color.secondary.opacity(0.22), lineWidth: 1)
            )
            .contentShape(Rectangle())
            .onTapGesture(count: 2) {
                lightboxItem = current
            }
            .help("Double-click to open full-size image")

            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 6) {
                    Text(current.backend)
                        .font(.caption.weight(.semibold))
                        .padding(.horizontal, 7)
                        .padding(.vertical, 2)
                        .background(Color.accentColor.opacity(0.16))
                        .foregroundStyle(Color.accentColor)
                        .clipShape(Capsule())
                    Text("\(current.width)×\(current.height) • \(current.aspectRatio)")
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.secondary)
                    Spacer()
                    Text("Double-click to open")
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                        .lineLimit(1)
                }

                Text(current.modelName)
                    .font(.caption2.monospaced())
                    .foregroundStyle(.secondary)
                    .lineLimit(1)

                ScrollView {
                    Text(current.prompt)
                        .font(.caption)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(maxHeight: 84)

                Spacer(minLength: 0)

                HStack(spacing: 6) {
                    Button {
                        lightboxItem = current
                    } label: {
                        Label("Open", systemImage: "arrow.up.left.and.arrow.down.right")
                            .font(.caption)
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                    .fixedSize()

                    Button {
                        media.attachToChat(current)
                    } label: {
                        Label("Attach", systemImage: "paperclip")
                            .font(.caption)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .fixedSize()

                    Button("Copy") {
                        media.copyImageToClipboard(current)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .fixedSize()

                    Button("Reuse") {
                        media.reusePrompt(current)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .fixedSize()

                    Button("Preview") {
                        media.openInDefaultApp(current)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .fixedSize()

                    Button("Finder") {
                        media.openInFinder(current)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .fixedSize()

                    Spacer(minLength: 0)

                    Button(role: .destructive) {
                        media.deleteItem(current)
                    } label: {
                        Image(systemName: "trash")
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .help("Delete image")
                }
            }
            .frame(maxWidth: .infinity, minHeight: 195, maxHeight: 195, alignment: .topLeading)
        }
        .padding(14)
        .background(Color(nsColor: .underPageBackgroundColor).opacity(0.45))
    }
}

private struct MediaThumbnailCard: View {
    let item: MediaItem
    let imageURL: URL
    let isSelected: Bool
    let onSelect: () -> Void
    let onDoubleClick: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            // Bounded container prevents wide/tall images from overflowing adjacent grid cards
            Color(nsColor: .controlBackgroundColor)
                .frame(height: 112)
                .overlay {
                    if let nsImg = MediaImageCache.shared.image(for: imageURL) {
                        Image(nsImage: nsImg)
                            .resizable()
                            .scaledToFill()
                    } else {
                        Image(systemName: "photo")
                            .foregroundStyle(.secondary)
                    }
                }
                .clipped()
                .clipShape(RoundedRectangle(cornerRadius: 8))

            Text(item.prompt)
                .font(.caption2.weight(.medium))
                .lineLimit(2)
                .foregroundStyle(.primary)
                .frame(height: 28, alignment: .topLeading)

            HStack {
                Text(item.backend)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                Spacer()
                Text(item.aspectRatio)
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.tertiary)
            }
        }
        .padding(7)
        .background(isSelected ? Color.accentColor.opacity(0.14) : Color(nsColor: .controlBackgroundColor))
        .clipShape(RoundedRectangle(cornerRadius: 10))
        .overlay(
            RoundedRectangle(cornerRadius: 10)
                .stroke(isSelected ? Color.accentColor : Color.secondary.opacity(0.16), lineWidth: isSelected ? 1.5 : 1)
        )
        .contentShape(Rectangle())
        .onTapGesture(count: 2) {
            onDoubleClick()
        }
        .onTapGesture(count: 1) {
            onSelect()
        }
        .help("Click to select • Double-click to open full size")
    }
}

private struct MediaLightboxSheet: View {
    let item: MediaItem
    let imageURL: URL
    let onOpenInPreview: () -> Void
    let onCopy: () -> Void
    let onAttachToChat: () -> Void
    let onShowInFinder: () -> Void
    let onReusePrompt: () -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var zoomScale: CGFloat = 1.0

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(item.filename)
                        .font(.headline)
                        .lineLimit(1)
                    Text("\(item.backend) • \(item.modelName) • \(item.width)×\(item.height) (\(item.aspectRatio))")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Spacer()

                HStack(spacing: 4) {
                    Button {
                        zoomScale = max(0.5, zoomScale - 0.25)
                    } label: {
                        Image(systemName: "minus.magnifyingglass")
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)

                    Button("\(Int(zoomScale * 100))%") {
                        zoomScale = 1.0
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)

                    Button {
                        zoomScale = min(3.0, zoomScale + 0.25)
                    } label: {
                        Image(systemName: "plus.magnifyingglass")
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }

                Button("Open in Preview") {
                    onOpenInPreview()
                }
                .buttonStyle(.bordered)
                .controlSize(.small)

                Button("Done") {
                    dismiss()
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                .keyboardShortcut(.cancelAction)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
            .background(.bar)

            Divider()

            GeometryReader { geo in
                ScrollView([.horizontal, .vertical]) {
                    if let nsImg = MediaImageCache.shared.image(for: imageURL) {
                        Image(nsImage: nsImg)
                            .resizable()
                            .scaledToFit()
                            .frame(
                                width: max(geo.size.width - 32, (geo.size.width - 32) * zoomScale),
                                height: max(geo.size.height - 32, (geo.size.height - 32) * zoomScale)
                            )
                            .padding(16)
                    } else {
                        Text("Could not load image at \(imageURL.path)")
                            .foregroundStyle(.secondary)
                            .frame(width: geo.size.width, height: geo.size.height)
                    }
                }
            }
            .background(Color(nsColor: .textBackgroundColor))

            Divider()

            HStack(spacing: 8) {
                Text(item.prompt)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
                    .textSelection(.enabled)
                Spacer()
                Button("Attach to Chat", action: onAttachToChat)
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                Button("Copy", action: onCopy)
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                Button("Reuse Prompt", action: onReusePrompt)
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                Button("Finder", action: onShowInFinder)
                    .buttonStyle(.bordered)
                    .controlSize(.small)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
            .background(.bar)
        }
        .frame(minWidth: 820, idealWidth: 920, minHeight: 580, idealHeight: 680)
    }
}
