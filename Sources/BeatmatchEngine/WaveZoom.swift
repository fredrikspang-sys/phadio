import Foundation

/// Cursor-anchored zoom for a waveform. Zoom 1 fits the whole span.
/// The closest view is one bar, and never shorter than 0.3 s or longer than 4 s,
/// unless the content itself is shorter than that.
public enum WaveZoom {
    public static func minimumSpan(content: Double, barSeconds: Double?) -> Double {
        let span = max(0, content)
        let bar = barSeconds ?? 0.4
        let target = min(max(0.3, bar), 4)
        return min(span, target)
    }

    public static func limit(zoom: Double, content: Double, minimumSpan: Double) -> Double {
        let span = max(content, 0.001)
        let floor = min(span, max(0.05, minimumSpan))
        let maxZoom = span / floor
        guard zoom.isFinite else { return 1 }
        return min(maxZoom, max(1, zoom))
    }

    public static func visibleSpan(content: Double, zoom: Double, minimumSpan: Double) -> Double {
        let span = max(content, 0.001)
        return span / limit(zoom: zoom, content: span, minimumSpan: minimumSpan)
    }

    /// `factor` > 1 zooms in. `anchorFraction` is the cursor's place in the view, 0...1.
    /// The time under that fraction stays under the cursor.
    public static func zoomAnchored(
        zoom: Double,
        origin: Double,
        contentStart: Double,
        contentEnd: Double,
        minimumSpan: Double,
        factor: Double,
        anchorFraction: Double
    ) -> (zoom: Double, origin: Double) {
        let content = max(0.001, contentEnd - contentStart)
        let oldZoom = limit(zoom: zoom, content: content, minimumSpan: minimumSpan)
        let oldSpan = content / oldZoom
        let fraction = min(1, max(0, anchorFraction))
        let anchorTime = origin + fraction * oldSpan
        let safeFactor = factor.isFinite && factor > 0 ? factor : 1
        let newZoom = limit(zoom: oldZoom * safeFactor, content: content, minimumSpan: minimumSpan)
        let newSpan = content / newZoom
        var newOrigin = anchorTime - fraction * newSpan
        let maxOrigin = contentStart + max(0, content - newSpan)
        if newOrigin < contentStart { newOrigin = contentStart }
        if newOrigin > maxOrigin { newOrigin = maxOrigin }
        return (newZoom, newOrigin)
    }

    public static func pan(
        origin: Double,
        delta: Double,
        contentStart: Double,
        contentEnd: Double,
        span: Double
    ) -> Double {
        let maxOrigin = contentStart + max(0, (contentEnd - contentStart) - span)
        let next = origin + delta
        if next < contentStart { return contentStart }
        if next > maxOrigin { return maxOrigin }
        return next
    }
}
