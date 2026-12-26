//
//  HomeFoldLayout.swift
//  LiveContainerSwiftUI
//

import Foundation

/// Where the Home Screen goes on an iPhone screen that is nearly square: both
/// displays of an iPhone Duo, and the halves of its inner one in Split View.
/// HomePhoneLayout only knows tall screens, and stretching one of those over
/// a Duo leaves four sparse columns on the inner display and crushed rows on
/// the outer one.
///
/// Everything is worked out from the window's size and safe area rather than
/// from a table, so folding, unfolding, turning and Split View all use it. The
/// safe area is lopsided on a Duo: the status bar and camera stand in a column
/// on one side, which icons and the dock keep clear of. A page always holds 24
/// icons, 4 by 6 or 6 by 4, as on every other iPhone, so apps stay on their
/// page when the phone is folded.
struct HomeFoldLayout: Equatable {
    /// Taller iPhones start at 1.78 (iPhone SE) and a Duo's displays are 1.42
    /// and 1.45.
    static let maximumAspect = 1.6
    /// The least height the dock may lie along the bottom of a wide window at.
    /// Below it, as on a turned outer display, the dock stands on the side as
    /// on other iPhones in landscape, which leaves the icons bigger.
    static let minimumWideHeight = 560.0
    /// The width from which a window spans the inner display's upright fold.
    static let spreadWidth = 800.0

    let columns: Int
    let rows: Int
    let iconSize: Double
    let pitch: CGSize
    let firstIconCenter: CGPoint
    let dockFrame: CGRect
    let dockPitch: Double
    let dockCornerRadius: Double
    let pillCenter: CGPoint
    let editControlsCenterY: Double
    let editControlsInset: Double

    /// Whether an iPhone window of `size` gets this layout.
    static func fits(_ size: CGSize) -> Bool {
        let short = Double(min(size.width, size.height))
        let long = Double(max(size.width, size.height))
        guard short > 0, long / short < maximumAspect else {
            return false
        }
        return size.height >= size.width || Double(size.height) >= minimumWideHeight
    }

    /// Lays out a window of `size` whose system bars cover the given insets.
    init(size: CGSize, top: Double, leading: Double, bottom: Double, trailing: Double) {
        let width = Double(size.width)
        let height = Double(size.height)
        let labelBlock = 19.3
        let largestIcon = 68.0
        let pillHeight = 30.0
        let margin = 14.0

        // The dock lies along the bottom, clear of the status bar's column.
        let left = max(leading, 0) + margin
        let right = width - max(trailing, 0) - margin
        let dockIcon = min(largestIcon, (right - left) / 5.2)
        let dockPadding = 14.0
        let dockHeight = dockIcon + dockPadding * 2
        let dockWidth = min(right - left, 460)
        // On a spread the middle of the window is the fold, and centering on it
        // puts the gap between the dock's second and third icons there.
        let isSpread = width >= Self.spreadWidth && width > height
        let middle = isSpread ? width / 2 : (left + right) / 2
        dockFrame = CGRect(x: middle - dockWidth / 2, y: height - margin - dockHeight, width: dockWidth, height: dockHeight)
        dockPitch = (dockWidth - dockPadding * 2) / 4
        // Concentric with the icons in it.
        dockCornerRadius = dockIcon * 0.26 + dockPadding

        pillCenter = CGPoint(x: middle, y: Double(dockFrame.minY) - 8 - pillHeight / 2)

        // Edit mode's buttons, then room for the first row's minus badges.
        editControlsCenterY = max(top * 0.53, 24)
        editControlsInset = max(leading, trailing) + 16
        let gridTop = max(top + 4, editControlsCenterY + 14 + 8 + 4)
        let gridBottom = Double(pillCenter.y) - pillHeight / 2 - 4
        let halfWidth = min(middle - left, right - middle)

        func fit(columns: Int, rows: Int) -> (pitch: CGSize, icon: Double) {
            let across = halfWidth * 2 / Double(columns)
            let down = (gridBottom - gridTop) / Double(rows)
            let icon = max(min(largestIcon, down - labelBlock - 4, across - 12), 20)
            // Columns no further apart than reads as one grid.
            return (CGSize(width: min(across, icon * 2.2), height: min(down, icon * 1.9)), icon)
        }
        let wide = fit(columns: 6, rows: 4)
        let tall = fit(columns: 4, rows: 6)
        let isWide = abs(wide.icon - tall.icon) < 1 ? width > height : wide.icon > tall.icon
        let chosen = isWide ? wide : tall
        columns = isWide ? 6 : 4
        rows = isWide ? 4 : 6
        pitch = chosen.pitch
        iconSize = chosen.icon
        let gridHeight = Double(chosen.pitch.height) * Double(rows)
        firstIconCenter = CGPoint(
            x: middle - Double(columns - 1) / 2 * Double(chosen.pitch.width),
            y: gridTop + (gridBottom - gridTop - gridHeight) / 2
                + (Double(chosen.pitch.height) - chosen.icon - labelBlock) / 2 + chosen.icon / 2
        )
    }
}
