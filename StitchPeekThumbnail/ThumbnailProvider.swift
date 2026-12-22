import CoreGraphics
import OSLog
import QuickLookThumbnailing
import StitchKit

/// Finder thumbnails for `.dst`.
///
/// Draws the stitches as thread on the GPU, or as lines where there isn't one.
final class ThumbnailProvider: QLThumbnailProvider {

    private static let log = Logger(subsystem: "com.bobbymarko.stitchpeek", category: "thumbnail")

    override func provideThumbnail(
        for request: QLFileThumbnailRequest,
        _ handler: @escaping (QLThumbnailReply?, Error?) -> Void
    ) {
        if request.fileURL.pathExtension.lowercased() == "emb" {
            provideEMBThumbnail(for: request, handler)
            return
        }

        do {
            // Only the line fallback needs decimating: the GPU draws every stitch faster than
            // decimation runs, and a rope needs its real length to be shaded right.
            let design = try DSTParser.parse(contentsOf: request.fileURL, decimated: !ThreadRenderer.isAvailable)

            // Keep the design's aspect ratio rather than filling a square with dead fabric.
            let contextSize = design.fittedSize(max: request.maximumSize)

            handler(
                QLThumbnailReply(contextSize: contextSize) { context in
                    DesignRenderer.render(
                        design,
                        into: context,
                        size: contextSize,
                        background: DesignRenderer.fabricColor
                    )
                    return true
                },
                nil
            )
        } catch {
            Self.log.error("could not parse \(request.fileURL.lastPathComponent, privacy: .public): \(error.localizedDescription, privacy: .public)")
            // Reporting the error lets Finder fall back to the generic document icon.
            handler(nil, error)
        }
    }

    /// Wilcom EMB: the picture stored in the file, trimmed of its grey padding. The design
    /// stream is encrypted and is never read.
    private func provideEMBThumbnail(
        for request: QLFileThumbnailRequest,
        _ handler: @escaping (QLThumbnailReply?, Error?) -> Void
    ) {
        do {
            let design = try EMBReader.parse(contentsOf: request.fileURL)
            guard let image = EMBRenderer.previewImage(for: design) else {
                handler(nil, EMBError.badPreview("the file has no preview image"))
                return
            }
            let contextSize = EMBRenderer.fittedSize(for: image, max: request.maximumSize)
            handler(
                QLThumbnailReply(contextSize: contextSize) { context in
                    // Decoded again here rather than captured, as in the preview extension.
                    guard let image = EMBRenderer.previewImage(for: design) else { return false }
                    EMBRenderer.renderThumbnail(image, into: context, size: contextSize)
                    return true
                },
                nil
            )
        } catch {
            Self.log.error("could not parse \(request.fileURL.lastPathComponent, privacy: .public): \(error.localizedDescription, privacy: .public)")
            handler(nil, error)
        }
    }
}
