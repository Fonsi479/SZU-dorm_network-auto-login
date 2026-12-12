import AppKit
import SwiftUI
import Testing
@testable import SZUNETEmbedded

@Suite("Campus management button colors")
struct CampusButtonContrastTests {
    @Test("filled labels stay legible on both actions in each appearance")
    @MainActor
    func filledActionContrast() throws {
        for name in [NSAppearance.Name.aqua, .darkAqua] {
            let appearance = try #require(NSAppearance(named: name))
            let text = try luminance(CampusTheme.filledButtonLabel, in: appearance)
            for color in [CampusTheme.accent, CampusTheme.success] {
                let fill = try luminance(color, in: appearance)
                let contrast = (max(text, fill) + 0.05) / (min(text, fill) + 0.05)
                #expect(contrast >= 4.5, "Insufficient contrast in \(name.rawValue)")
            }
        }
    }

    @MainActor
    private func luminance(_ color: Color, in appearance: NSAppearance) throws -> Double {
        var resolved: NSColor?
        appearance.performAsCurrentDrawingAppearance {
            resolved = NSColor(color).usingColorSpace(.sRGB)
        }
        let rgb = try #require(resolved)
        func linear(_ component: CGFloat) -> Double {
            let value = Double(component)
            return value <= 0.04045 ? value / 12.92 : pow((value + 0.055) / 1.055, 2.4)
        }
        return 0.2126 * linear(rgb.redComponent) + 0.7152 * linear(rgb.greenComponent) + 0.0722 * linear(rgb.blueComponent)
    }
}
