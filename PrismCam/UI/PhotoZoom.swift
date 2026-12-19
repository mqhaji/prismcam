import CoreGraphics

/// Pinch / double-tap zoom state of the RAW Lab photo canvas.
///
/// The photo is aspect-fitted to the canvas at `scale == 1`; `offset` is how far the photo's center
/// is moved from the canvas center, in points. The transform is applied while sampling the photo
/// texture in Metal, so a zoomed photo is drawn at full display resolution inside the canvas.
struct PhotoZoom: Equatable, Sendable {
    static let identity = PhotoZoom()
    private static let scaleRange: ClosedRange<CGFloat> = 1...5
    static let doubleTapScale: CGFloat = 2.5

    var scale: CGFloat = 1
    var offset: CGSize = .zero

    var isZoomed: Bool { scale > 1.001 }

    /// Zooms to `newScale` (clamped to `scaleRange`), keeping the photo point under `location` in place.
    func zoomed(to newScale: CGFloat, around location: CGPoint, canvas: CGSize, imageAspect: CGFloat) -> PhotoZoom {
        let target = min(max(newScale, Self.scaleRange.lowerBound), Self.scaleRange.upperBound)
        let ratio = target / max(scale, 0.001)
        let anchorX = location.x - canvas.width / 2
        let anchorY = location.y - canvas.height / 2
        let next = PhotoZoom(
            scale: target,
            offset: CGSize(
                width: anchorX - (anchorX - offset.width) * ratio,
                height: anchorY - (anchorY - offset.height) * ratio
            )
        )
        return next.clamped(canvas: canvas, imageAspect: imageAspect)
    }

    func panned(by delta: CGSize, canvas: CGSize, imageAspect: CGFloat) -> PhotoZoom {
        let next = PhotoZoom(
            scale: scale,
            offset: CGSize(width: offset.width + delta.width, height: offset.height + delta.height)
        )
        return next.clamped(canvas: canvas, imageAspect: imageAspect)
    }

    /// Limits panning to the photo's edges; an axis that fits inside the canvas stays centered.
    func clamped(canvas: CGSize, imageAspect: CGFloat) -> PhotoZoom {
        guard isZoomed, canvas.width > 0, canvas.height > 0, imageAspect > 0 else { return .identity }
        let fittedWidth = min(canvas.width, canvas.height * imageAspect)
        let fittedHeight = fittedWidth / imageAspect
        let limitX = max(0, (fittedWidth * scale - canvas.width) / 2)
        let limitY = max(0, (fittedHeight * scale - canvas.height) / 2)
        return PhotoZoom(
            scale: scale,
            offset: CGSize(
                width: min(max(offset.width, -limitX), limitX),
                height: min(max(offset.height, -limitY), limitY)
            )
        )
    }
}
