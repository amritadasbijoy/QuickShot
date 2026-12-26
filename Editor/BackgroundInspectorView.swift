import AppKit
import SwiftUI
import UniformTypeIdentifiers

struct BackgroundInspectorView: View {
    @Binding var style: BackgroundStyle
    let onCommitChange: () -> Void

    @State private var solidColor: Color = .blue

    private let gradientPresets: [(name: String, start: CodableColor, end: CodableColor, angle: Double)] = [
        ("Ocean", CodableColor(red: 0.14, green: 0.42, blue: 0.92), CodableColor(red: 0.45, green: 0.22, blue: 0.85), 135),
        ("Sunset", CodableColor(red: 0.96, green: 0.36, blue: 0.34), CodableColor(red: 0.98, green: 0.68, blue: 0.25), 120),
        ("Mint", CodableColor(red: 0.10, green: 0.72, blue: 0.62), CodableColor(red: 0.18, green: 0.48, blue: 0.82), 140),
        ("Slate", CodableColor(red: 0.16, green: 0.18, blue: 0.24), CodableColor(red: 0.30, green: 0.34, blue: 0.44), 135)
    ]

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                Toggle("Enable Background & Framing", isOn: $style.isEnabled)
                    .font(.headline)
                    .onChange(of: style.isEnabled) { _, _ in onCommitChange() }

                if style.isEnabled {
                    Divider()

                    VStack(alignment: .leading, spacing: 8) {
                        Text("Padding: \(Int(style.padding)) px")
                            .font(.caption.weight(.semibold))
                        Slider(value: $style.padding, in: 0...160, step: 4) { editing in
                            if !editing { onCommitChange() }
                        }

                        Toggle("Auto-balance uneven margins", isOn: $style.autoBalance)
                            .onChange(of: style.autoBalance) { _, _ in onCommitChange() }
                    }

                    VStack(alignment: .leading, spacing: 8) {
                        Text("Corner Radius: \(Int(style.cornerRadius)) px")
                            .font(.caption.weight(.semibold))
                        Slider(value: $style.cornerRadius, in: 0...40, step: 2) { editing in
                            if !editing { onCommitChange() }
                        }

                        Text("Shadow Strength: \(Int(style.shadowStrength * 100))%")
                            .font(.caption.weight(.semibold))
                        Slider(value: $style.shadowStrength, in: 0...1, step: 0.05) { editing in
                            if !editing { onCommitChange() }
                        }

                        Toggle("Inset border", isOn: $style.insetBorder)
                            .onChange(of: style.insetBorder) { _, _ in onCommitChange() }
                    }

                    VStack(alignment: .leading, spacing: 6) {
                        Text("Aspect Ratio")
                            .font(.caption.weight(.semibold))
                        Picker("Aspect Ratio", selection: $style.aspectRatio) {
                            ForEach(AspectRatioPreset.allCases) { preset in
                                Text(preset.title).tag(preset)
                            }
                        }
                        .pickerStyle(.segmented)
                        .labelsHidden()
                        .onChange(of: style.aspectRatio) { _, _ in onCommitChange() }
                    }

                    Divider()

                    VStack(alignment: .leading, spacing: 8) {
                        Text("Gradients")
                            .font(.caption.weight(.semibold))
                        LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible())], spacing: 8) {
                            ForEach(gradientPresets, id: \.name) { preset in
                                Button {
                                    style.fill = .gradient(
                                        start: preset.start,
                                        end: preset.end,
                                        angleDegrees: preset.angle
                                    )
                                    onCommitChange()
                                } label: {
                                    RoundedRectangle(cornerRadius: 8)
                                        .fill(
                                            LinearGradient(
                                                colors: [preset.start.swiftUIColor, preset.end.swiftUIColor],
                                                startPoint: .topLeading,
                                                endPoint: .bottomTrailing
                                            )
                                        )
                                        .frame(height: 36)
                                        .overlay(
                                            Text(preset.name)
                                                .font(.caption2.weight(.semibold))
                                                .foregroundStyle(.white)
                                        )
                                }
                                .buttonStyle(.plain)
                            }
                        }

                        ColorPicker("Solid Color", selection: $solidColor)
                            .onChange(of: solidColor) { _, newColor in
                                let nsColor = NSColor(newColor)
                                style.fill = .solid(CodableColor(nsColor: nsColor))
                                onCommitChange()
                            }

                        Button("Choose Custom Background Image…") {
                            chooseBackgroundImage()
                        }
                    }
                }
            }
            .padding(14)
        }
        .frame(width: 260)
    }

    private func chooseBackgroundImage() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.image]
        panel.allowsMultipleSelection = false
        if panel.runModal() == .OK, let url = panel.url {
            style.fill = .image(filePath: url.path)
            onCommitChange()
        }
    }
}
