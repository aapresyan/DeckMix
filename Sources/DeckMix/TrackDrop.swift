import AppKit
import SwiftUI
import UniformTypeIdentifiers

/// The track being dragged out of the browser. The item provider hands drop targets a temporary
/// copy of the file that is deleted right after delivery, so in-app drags load the original instead.
@MainActor enum DragSource { static var url: URL? }

/// Accepts a track dragged from the browser (or an audio file from Finder) and loads it on a deck.
struct TrackDrop: ViewModifier {
    @Environment(AppModel.self) private var app
    let deck: Int
    @State private var targeted = false

    func body(content: Content) -> some View {
        content
            .overlay(RoundedRectangle(cornerRadius: V.rounding).stroke(V.primary, lineWidth: targeted ? 2 : 0))
            .onDrop(of: [.fileURL], isTargeted: $targeted) { providers in
                guard let p = providers.first else { return false }
                if let url = DragSource.url {
                    DragSource.url = nil
                    app.load(url: url, to: deck)
                    return true
                }
                // From Finder: read the file URL itself (the original path), not a copied file.
                _ = p.loadDataRepresentation(forTypeIdentifier: UTType.fileURL.identifier) { data, _ in
                    guard let data, let url = URL(dataRepresentation: data, relativeTo: nil) else { return }
                    let path = (url as NSURL).filePathURL ?? url
                    DispatchQueue.main.async { app.load(url: path, to: deck) }
                }
                return true
            }
    }
}

/// Test renders (`--snapshot`) draw drop zones as yellow marks, so they leave them out.
nonisolated(unsafe) var trackDropEnabled = true

extension View {
    @ViewBuilder func trackDrop(deck: Int) -> some View {
        if trackDropEnabled { modifier(TrackDrop(deck: deck)) } else { self }
    }
}
