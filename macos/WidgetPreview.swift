import SwiftUI

@main
struct WidgetPreview {
    @MainActor static func main() throws {
        _ = NSApplication.shared
        for compact in [true, false] {
            let view = QuotaWidgetView(entry: .sample, compact: compact)
                .padding(QuotaWidgetView.contentInsets(compact: compact,
                    system: EdgeInsets(top: 18, leading: 18, bottom: 18, trailing: 18)))
                .frame(width: 344, height: compact ? 164 : 344)
                .background(Color(white: 0.12))
                .clipShape(RoundedRectangle(cornerRadius: 22, style: .continuous))
                .environment(\.colorScheme, .dark)
            let renderer = ImageRenderer(content: view)
            renderer.scale = 2
            guard let image = renderer.cgImage,
                  let png = NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:])
            else { throw CocoaError(.fileWriteUnknown) }
            let path = compact ? "medium.png" : "large.png"
            try png.write(to: URL(fileURLWithPath: path))
        }
    }
}
