import SwiftUI

/// How file names are drawn throughout the app.
enum NameFont {
    static let designs = ["System", "Rounded", "Serif", "Monospaced"]
    static let families = [
        "American Typewriter", "Avenir Next", "Chalkboard SE", "Futura", "Georgia",
        "Helvetica Neue", "Marker Felt", "Noteworthy",
    ]

    static func font(_ name: String, size: Double) -> Font {
        switch name {
        case "System": return .system(size: size)
        case "Rounded": return .system(size: size, design: .rounded)
        case "Serif": return .system(size: size, design: .serif)
        case "Monospaced": return .system(size: size, design: .monospaced)
        default: return .custom(name, size: size)
        }
    }
}

private struct FileNameStyle: ViewModifier {
    @AppStorage("nameFont") private var font = "System"
    @AppStorage("nameSize") private var size = 17.0
    @AppStorage("nameBold") private var bold = true
    @AppStorage("nameItalic") private var italic = false

    func body(content: Content) -> some View {
        content
            .font(NameFont.font(font, size: size))
            .bold(bold)
            .italic(italic)
    }
}

extension View {
    func fileNameStyle() -> some View { modifier(FileNameStyle()) }
}

struct SettingsView: View {
    @Environment(\.dismiss) private var dismiss
    @AppStorage("nameFont") private var font = "System"
    @AppStorage("nameSize") private var size = 17.0
    @AppStorage("nameBold") private var bold = true
    @AppStorage("nameItalic") private var italic = false

    var body: some View {
        NavigationStack {
            Form {
                Section("Preview") {
                    Text("My Video 2026-12-29").fileNameStyle().lineLimit(1)
                }
                Section("File Name Text") {
                    VStack(alignment: .leading) {
                        Text("Size: \(Int(size))")
                        Slider(value: $size, in: 12...26, step: 1)
                    }
                    Toggle("Bold", isOn: $bold)
                    Toggle("Italic", isOn: $italic)
                }
                Section {
                    Picker("Font", selection: $font) {
                        ForEach(NameFont.designs + NameFont.families, id: \.self) { name in
                            Text(name).font(NameFont.font(name, size: 17)).tag(name)
                        }
                    }
                    .pickerStyle(.inline)
                    .labelsHidden()
                } header: {
                    Text("Font")
                }
                Button("Reset to Default") {
                    font = "System"
                    size = 17
                    bold = true
                    italic = false
                }
            }
            .navigationTitle("Settings")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
        }
    }
}
