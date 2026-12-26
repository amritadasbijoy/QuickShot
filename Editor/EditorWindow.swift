import AppKit
import SwiftUI
import UniformTypeIdentifiers

@MainActor
final class EditorWindowController {
    private var openWindows: [UUID: NSWindow] = [:]

    func openEditor(
        item: CaptureItem,
        baseImage: CGImage,
        history: HistoryStore,
        onOCR: @escaping (CGImage) -> Void,
        onRegisterWindow: @escaping (NSWindow) -> Void,
        windowDelegate: NSWindowDelegate
    ) {
        if let existing = openWindows[item.id] {
            onRegisterWindow(existing)
            existing.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            return
        }

        let viewModel = EditorViewModel(
            baseImage: baseImage,
            document: item.document ?? AnnotationDocument()
        )

        let rootView = EditorRootView(
            item: item,
            viewModel: viewModel,
            onPersistDocument: { doc in
                history.updateDocument(doc, for: item.id)
            },
            onOCR: {
                let rendered = viewModel.renderedPreview()
                onOCR(rendered)
            },
            onDeleteOriginalRedacted: { flattened in
                try history.replaceBaseImageWithFlattened(flattened, for: item.id)
                viewModel.baseImage = flattened
                viewModel.document = AnnotationDocument()
                // Old undo steps belong to the image that is now gone.
                viewModel.undoManager.removeAllActions()
                try StillCaptureEngine.removeTempDragPNGs(for: item.id)
            }
        )

        let hosting = NSHostingController(rootView: rootView)
        let window = NSWindow(contentViewController: hosting)
        window.title = "QuickShot Editor — \(Int(item.pixelSize.width))×\(Int(item.pixelSize.height))"
        window.styleMask = [.titled, .closable, .miniaturizable, .resizable]
        window.setContentSize(NSSize(width: 1020, height: 700))
        window.center()
        window.isReleasedWhenClosed = false
        window.delegate = windowDelegate

        openWindows[item.id] = window
        onRegisterWindow(window)
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    func handleWindowClosed(_ window: NSWindow) {
        if let match = openWindows.first(where: { $0.value === window }) {
            openWindows.removeValue(forKey: match.key)
        }
    }
}

private struct EditorRootView: View {
    let item: CaptureItem
    @ObservedObject var viewModel: EditorViewModel
    let onPersistDocument: (AnnotationDocument) -> Void
    let onOCR: () -> Void
    let onDeleteOriginalRedacted: (CGImage) throws -> Void

    @State private var showDeleteOriginalConfirm = false
    @State private var statusMessage: String?

    var body: some View {
        VStack(spacing: 0) {
            // Top tool bar (clean icon + short label + single-key shortcut)
            HStack(spacing: 4) {
                ForEach(EditorTool.allCases) { tool in
                    Button {
                        viewModel.activeTool = tool
                    } label: {
                        VStack(spacing: 2) {
                            Image(systemName: tool.symbol)
                                .font(.system(size: 13))
                            Text(tool.title)
                                .font(.system(size: 9, weight: .medium))
                        }
                        .frame(minWidth: 38, minHeight: 30)
                    }
                    .buttonStyle(.bordered)
                    .tint(viewModel.activeTool == tool ? .accentColor : nil)
                    .keyboardShortcut(tool.shortcutKey, modifiers: [])
                    .help("\(tool.title) (\(String(tool.shortcutKey.character).uppercased()))")
                }

                Divider().frame(height: 24)

                ColorPicker("", selection: $viewModel.strokeColor)
                    .labelsHidden()
                    .frame(width: 28)

                Stepper(value: $viewModel.lineWidth, in: 1...20, step: 1) {
                    Text("\(Int(viewModel.lineWidth))px")
                        .font(.caption.monospacedDigit())
                }

                if viewModel.activeTool == .rectangle || viewModel.activeTool == .ellipse {
                    Toggle("Fill", isOn: $viewModel.isFilled)
                        .toggleStyle(.button)
                        .controlSize(.small)
                }

                if viewModel.activeTool == .redaction {
                    Picker("Redaction", selection: $viewModel.redactionMode) {
                        ForEach(RedactionMode.allCases) { mode in
                            Text(mode.title).tag(mode)
                        }
                    }
                    .frame(width: 150)
                }

                if viewModel.document.cropRect != nil {
                    Button("Reset Crop") {
                        viewModel.clearCrop()
                    }
                    .controlSize(.small)
                }

                Spacer()

                Button {
                    viewModel.undo()
                } label: {
                    Image(systemName: "arrow.uturn.backward")
                }
                .keyboardShortcut("z", modifiers: .command)
                .help("Undo")

                Button {
                    viewModel.redo()
                } label: {
                    Image(systemName: "arrow.uturn.forward")
                }
                .keyboardShortcut("z", modifiers: [.command, .shift])
                .help("Redo")

                if viewModel.selectedElementID != nil {
                    Button(role: .destructive) {
                        viewModel.deleteSelectedElement()
                    } label: {
                        Image(systemName: "trash")
                    }
                    .keyboardShortcut(.delete, modifiers: [])
                    .help("Delete Selected Annotation (⌫)")
                }

                Divider().frame(height: 20)

                Button {
                    viewModel.showBackgroundInspector.toggle()
                } label: {
                    Label("Background", systemImage: "square.on.square.dashed")
                }
                .buttonStyle(.bordered)
                .tint(viewModel.showBackgroundInspector ? .accentColor : nil)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)

            if viewModel.document.background?.isEnabled == true {
                HStack {
                    Image(systemName: "sparkles.rectangle.stack")
                        .foregroundStyle(Color.accentColor)
                    Text("Previewing background & framing. Pause background to draw or move annotations.")
                        .font(.caption)
                    Spacer()
                    Button("Pause Background to Edit") {
                        viewModel.document.background?.isEnabled = false
                    }
                    .controlSize(.small)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 5)
                .background(Color.accentColor.opacity(0.10))
            }

            if viewModel.activeTool == .redaction && viewModel.redactionMode != .solid {
                HStack {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange)
                    Text("Solid fill is safer — blurred or pixelated text can sometimes be recovered.")
                        .font(.caption)
                    Spacer()
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 4)
                .background(Color.orange.opacity(0.12))
            }

            Divider()

            HStack(spacing: 0) {
                AnnotationCanvasView(viewModel: viewModel)

                if viewModel.showBackgroundInspector {
                    Divider()
                    BackgroundInspectorView(
                        style: viewModel.backgroundStyleBinding,
                        onCommitChange: {
                            onPersistDocument(viewModel.document)
                        }
                    )
                }
            }

            Divider()

            // Bottom export & actions bar
            HStack(spacing: 10) {
                if let statusMessage {
                    Text(statusMessage)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                if viewModel.hasRedactions {
                    Button("Delete Original…", role: .destructive) {
                        showDeleteOriginalConfirm = true
                    }
                    .help("Replaces stored base image and thumbnail with flattened redacted pixels")
                }

                Spacer()

                Button("OCR") {
                    onOCR()
                }

                Button("Copy") {
                    let exported = viewModel.renderedPreview()
                    StillCaptureEngine.copyToClipboard(image: exported, scale: item.scale)
                    statusMessage = "Copied \(exported.width)×\(exported.height) to clipboard"
                }
                .keyboardShortcut("c", modifiers: .command)

                Button("Export PNG…") {
                    exportImage(asJPEG: false)
                }
                .keyboardShortcut("s", modifiers: .command)

                Button("Export JPEG…") {
                    exportImage(asJPEG: true)
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
        }
        .onChange(of: viewModel.document) { _, newDoc in
            onPersistDocument(newDoc)
        }
        .confirmationDialog(
            "Permanently replace the original image with the flattened redacted version?",
            isPresented: $showDeleteOriginalConfirm,
            titleVisibility: .visible
        ) {
            Button("Delete Original & Flatten", role: .destructive) {
                let flattened = viewModel.renderedPreview()
                do {
                    try onDeleteOriginalRedacted(flattened)
                    statusMessage = "Original replaced with flattened redacted image"
                } catch {
                    statusMessage = "Original NOT fully deleted: \(error.localizedDescription)"
                }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("The unredacted original image and thumbnail in QuickShot History will be permanently overwritten.")
        }
    }

    private func exportImage(asJPEG: Bool) {
        let exported = viewModel.renderedPreview()
        let panel = NSSavePanel()
        panel.allowedContentTypes = [asJPEG ? .jpeg : .png]
        let ext = asJPEG ? "jpg" : "png"
        panel.nameFieldStringValue = "QuickShot-Export.\(ext)"
        panel.canCreateDirectories = true

        if panel.runModal() == .OK, let url = panel.url {
            do {
                let data = asJPEG
                    ? try ImageCompositor.encodeJPEG(image: exported)
                    : try StillCaptureEngine.encodePNG(image: exported)
                try data.write(to: url, options: .atomic)
                statusMessage = "Saved \(exported.width)×\(exported.height) (\(ext.uppercased()))"
            } catch {
                statusMessage = "Export failed: \(error.localizedDescription)"
            }
        }
    }
}
