import CoreGraphics

/// The Mac's screen size at Retina density, from what UIKit says about the panel. Pure arithmetic, so the sizes
/// can be checked without a device.
///
/// A point is not a fixed number of pixels. `UIScreen.scale` is the factor the system renders at (2 on an iPad,
/// 3 on an iPhone Duo) and stays put when an iPad is set to a larger-space Display Zoom, while the panel's pixels
/// do not change: `nativeScale` is panel pixels per point and follows the zoom. Pixels from points use `nativeScale`.
enum RetinaSize {
    /// Top-only safe-aperture band (MacBook Pro below-notch style) for a built-in display whose physical corner
    /// radius `panelRadius` (in iOS pt) is larger than macOS's fixed ~20 macOS pt menu bar margin (59 pt on iPhone
    /// Duo). Dropping only the top edge by `topBand` clears both the Apple logo and the menu bar clock with zero
    /// black bars on the left, right, or bottom; the physical bezel rounds the bottom corners naturally.
    struct CornerFit: Equatable {
        let topBand: CGFloat
        let cornerRadius: CGFloat

        static let none = CornerFit(topBand: 0, cornerRadius: 0)
    }

    /// A size macOS is asked for is a multiple of 8, like every size Henge offers.
    private static func floor8(_ v: CGFloat) -> Int { Int(v) / 8 * 8 }

    /// Minimum top-only band (in iOS pt) so the macOS menu bar's Apple logo (x = 20 macOS pt, y = 7 macOS pt) and
    /// rightmost status items clear the physical display's top rounded corners with zero side or bottom bars.
    static func corners(panelRadius: CGFloat, nativeScale: CGFloat, panelWidth: CGFloat, retina: Bool) -> CornerFit {
        guard panelRadius > 0, nativeScale > 0 else { return .none }
        // 1 macOS pt in iOS pt: at 2x Retina that is 2 / nativeScale; at 1x Fit (1920 px wide) panelWidth / 1920.
        let macPt: CGFloat = retina ? (2.0 / nativeScale) : (min(panelWidth, 1920) / 1920.0)
        // Apple glyph starts at 20 macOS pt from the left edge (require 2 macOS pt clearance -> x = 18 macOS pt),
        // and its top sits 7 macOS pt below the top of the Mac screen.
        let clearX = 18.0 * macPt
        guard panelRadius > clearX + 0.5 else { return .none }
        let dx = panelRadius - clearX
        let curveY = panelRadius - (panelRadius * panelRadius - dx * dx).squareRoot()
        let glyphTopY = 7.0 * macPt
        let band = ceil(max(0, curveY - glyphTopY) + 1.0)
        return CornerFit(topBand: band, cornerRadius: 0)
    }

    /// The whole panel on its side, every physical pixel, minus any side strip and top corner-clearance band.
    /// `strip` is a width in points kept at the right (an iPhone Duo's side strip for the status bar and controls);
    /// it comes off the long side.
    static func panel(nativePixels: CGSize, nativeScale: CGFloat, strip: CGFloat = 0, cornerRadius: CGFloat = 0) -> (width: Int, height: Int) {
        let longPx = max(nativePixels.width, nativePixels.height)
        let shortPx = min(nativePixels.width, nativePixels.height)
        let fit = corners(panelRadius: cornerRadius, nativeScale: nativeScale, panelWidth: longPx / max(nativeScale, 1), retina: true)
        let long = longPx - strip * nativeScale
        let short = shortPx - fit.topBand * nativeScale
        return (floor8(long), floor8(short))
    }

    /// A space of this many points (a window, or the whole screen in the other orientation), in panel pixels.
    static func live(points: CGSize, nativeScale: CGFloat) -> (width: Int, height: Int) {
        (floor8(points.width * nativeScale), floor8(points.height * nativeScale))
    }
}
