import SwiftUI

/// The accessory only presents the existing Mac's pixels. It never owns or
/// starts a VM, and hardware input continues through the phone's SessionView.
/// The Mac's image fills the external display; its resolution is set to match
/// the screen when the session starts (or restarts on connect/disconnect).
struct ExternalMacDisplay: View {
    let presentation: MacPresentation
    /// The id this display's view connects to the router under; a display scene passes its own.
    var surface = UUID()

    var body: some View {
        GeometryReader { geometry in
            ZStack {
                BootDisplay(display: presentation.display, role: .external, surface: surface)
                    .frame(width: geometry.size.width, height: geometry.size.height)
                // Report the external screen's size so macOS starts at its native resolution
                // (needed on iOS 27, where the scene accessory delivers the display directly).
                Color.clear.onAppear {
                    let size = geometry.size
                    if size.width > 0 && size.height > 0 {
                        presentation.display.setExternalScreenSize(size)
                    }
                }
            }
        }
        .background(.black)
        .ignoresSafeArea()
        .allowsHitTesting(false)
        .preferredColorScheme(.dark)
    }
}

/// Puts the session's Mac on an external display. iOS 27 delivers that scene only to this
/// accessory; earlier iOS connects it to ExternalDisplaySceneDelegate (LegacyExternalDisplay),
/// which is told about the session either way and acts only where iOS gives it scenes.
struct ExternalMacDisplayModifier: ViewModifier {
    let presentation: MacPresentation

    @ViewBuilder
    func body(content: Content) -> some View {
        let session = content
            .onAppear { LegacyExternalDisplay.shared.begin(presentation) }
            .onDisappear { LegacyExternalDisplay.shared.end(presentation) }
        if #available(iOS 27.0, *) { // the compiler requires this to call the iOS 27 sceneAccessory API
            session.sceneAccessory {
                ExternalNonInteractiveAccessory {
                    ExternalMacDisplay(presentation: presentation)
                }
            }
        } else {
            session
        }
    }
}
