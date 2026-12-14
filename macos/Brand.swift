import SwiftUI

extension Account {
    var providerColor: Color {
        switch provider {
        case "codex": .primary
        case "claude": Color(red: 217/255, green: 119/255, blue: 87/255)
        case "antigravity": Color(red: 49/255, green: 134/255, blue: 1)
        default: .secondary
        }
    }
}

@MainActor
enum Brand {
    // CoreSVG misrenders the Codex cutouts and Antigravity mask. Use raster exports for those marks.
    static let marks = Dictionary(uniqueKeysWithValues:
        ["prox", "codex", "claude", "antigravity"].compactMap { name -> (String, NSImage)? in
            guard let url = Bundle.main.url(forResource: name, withExtension: ["antigravity", "codex"].contains(name) ? "png" : "svg"),
                  let image = NSImage(contentsOf: url) else { return nil }
            image.isTemplate = name == "codex"
            return (name, image)
        })
}
