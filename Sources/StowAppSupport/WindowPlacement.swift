import Foundation

/// Pure geometry for centering an auxiliary window (Settings, download
/// pop-ups) on the screen that hosts the active Holen window, instead of
/// the main display. Frame-based so it is unit-testable without NSScreen.
public enum WindowPlacement {
    /// First screen frame containing `point` (CGRect.contains semantics: a
    /// shared edge belongs to the screen starting there, not the one ending).
    public static func screenFrame(containing point: CGPoint, in frames: [CGRect]) -> CGRect? {
        frames.first { $0.contains(point) }
    }

    /// Target screen for a pop-up: the screen holding the Holen main window
    /// (by its centre), else the screen under the mouse, else the main screen.
    public static func targetScreenFrame(
        mainWindowFrame: CGRect?,
        screenFrames: [CGRect],
        mouseLocation: CGPoint,
        mainScreenFrame: CGRect?
    ) -> CGRect? {
        if let mainWindowFrame {
            let centre = CGPoint(x: mainWindowFrame.midX, y: mainWindowFrame.midY)
            if let frame = screenFrame(containing: centre, in: screenFrames) { return frame }
        }
        if let frame = screenFrame(containing: mouseLocation, in: screenFrames) { return frame }
        return mainScreenFrame ?? screenFrames.first
    }

    public static func centeredFrame(size: CGSize, in visibleFrame: CGRect) -> CGRect {
        let width = min(size.width, visibleFrame.width)
        let height = min(size.height, visibleFrame.height)
        let x = visibleFrame.minX + max(0, (visibleFrame.width - width) / 2)
        let y = visibleFrame.minY + max(0, (visibleFrame.height - height) / 2)
        return CGRect(x: x, y: y, width: width, height: height)
    }
}
