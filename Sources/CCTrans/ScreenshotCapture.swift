import AppKit
import CoreGraphics
@preconcurrency import ScreenCaptureKit

enum ScreenshotCaptureError: LocalizedError {
    case permissionDenied
    case captureFailed
    case encodingFailed
    case selectionCancelled
    case selectionInProgress
    case noRetainedScreenshot
    case commandFailed(String)

    var errorDescription: String? {
        switch self {
        case .permissionDenied:
            "Screen Recording permission is required for screenshot translation."
        case .captureFailed:
            "Could not capture the screenshot."
        case .noRetainedScreenshot:
            "No screenshot to translate. Capture one with ⇧⌘2 first."
        case .encodingFailed:
            "Could not encode the screenshot."
        case .selectionCancelled:
            "Screenshot selection was cancelled."
        case .selectionInProgress:
            "A screenshot selection is already in progress."
        case let .commandFailed(message):
            "The screencapture command failed: \(message)"
        }
    }
}

struct ScreenContextCaptureResult {
    let jpegData: Data?
    let diagnostic: String?
}

enum ScreenshotCapture {
    // ponytail: 700 KiB keeps base64 JSON below the observed HTTP/3 upload stall;
    // raise this only after the managed API accepts binary/multipart image bodies.
    private static let maximumTranslationImageBytes = 700 * 1024
    // A dense 2560x1440 point screen is ~1.4 MB as PNG but ~360 KB as JPEG at 0.8, so the
    // context screenshot usually keeps full point resolution (small UI text stays readable) under the cap.
    private static let screenContextJPEGQuality = 0.8

    static func captureSelectedRegionPNG() async throws -> Data {
        if !CGPreflightScreenCaptureAccess() {
            guard CGRequestScreenCaptureAccess() else {
                throw ScreenshotCaptureError.permissionDenied
            }
        }

        return try await Task.detached(priority: .userInitiated) {
            try captureSelectedRegionWithSystemScreencapture()
        }.value
    }

    static func captureScreenContextIfAvailable() async -> ScreenContextCaptureResult {
        if CGPreflightScreenCaptureAccess() {
            do {
                let data = try await captureScreenContextWithScreenCaptureKit()
                return ScreenContextCaptureResult(jpegData: data, diagnostic: contextDiagnostic(prefix: "ScreenCaptureKit"))
            } catch {
                return captureContextWithScreencaptureFallback(prefix: "ScreenCaptureKit failed: \(error.localizedDescription)")
            }
        }

        // Automatic text context must never open a TCC prompt during Cmd+C.
        // In SwiftPM/VS Code dev runs, the debug executable and the .app bundle can have separate TCC identities;
        // calling /usr/sbin/screencapture here may show a prompt even when the packaged app is already approved.
        return ScreenContextCaptureResult(jpegData: nil, diagnostic: "Screen Recording preflight denied; skipped automatic context capture")
    }

    static func captureScreenContext() async throws -> Data {
        guard CGPreflightScreenCaptureAccess() || CGRequestScreenCaptureAccess() else {
            throw ScreenshotCaptureError.permissionDenied
        }
        return try await captureScreenContextWithScreenCaptureKit()
    }

    private static func captureScreenContextWithScreenCaptureKit() async throws -> Data {
        let content = try await shareableContent()
        let mainDisplayID = CGMainDisplayID()
        guard let display = content.displays.first(where: { $0.displayID == mainDisplayID }) ?? content.displays.first else {
            throw ScreenshotCaptureError.captureFailed
        }

        // Models copy a translation that is visible on screen instead of translating the selection,
        // so the previous translation toast and every other CCTrans window stay out of the context.
        let ownApplications = content.applications.filter {
            $0.processID == ProcessInfo.processInfo.processIdentifier
                || $0.bundleIdentifier.hasPrefix(SharedAppStorage.productAppIdentifier)
        }
        let filter = SCContentFilter(display: display, excludingApplications: ownApplications, exceptingWindows: [])
        filter.includeMenuBar = true

        let configuration = SCStreamConfiguration()
        let bounds = CGDisplayBounds(display.displayID)
        configuration.width = max(1, Int(bounds.width.rounded()))
        configuration.height = max(1, Int(bounds.height.rounded()))
        configuration.scalesToFit = true
        configuration.showsCursor = false

        let image = try await captureImage(filter: filter, configuration: configuration)
        return try screenContextJPEG(image)
    }

    private static func captureSelectedRegionWithSystemScreencapture() throws -> Data {
        // Retina native pixels can push the base64 JSON body past Vapor's request limit.
        // Start at one logical pixel per point; the shared byte cap may shrink it further.
        try resizedPNGDataIfNeeded(captureWithSystemScreencapture(
            arguments: ["-i", "-s", "-x", "-t", "png"],
            treatsMissingOutputAsCancellation: true
        ))
    }

    private static func captureWithSystemScreencapture(
        arguments: [String],
        treatsMissingOutputAsCancellation: Bool
    ) throws -> Data {
        let fileURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("cctrans-\(UUID().uuidString).png")
        defer {
            try? FileManager.default.removeItem(at: fileURL)
        }

        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
        process.arguments = arguments + [fileURL.path]

        let errorPipe = Pipe()
        process.standardError = errorPipe

        try process.run()
        process.waitUntilExit()

        guard process.terminationStatus == 0 else {
            let errorData = errorPipe.fileHandleForReading.readDataToEndOfFile()
            let message = String(data: errorData, encoding: .utf8)?
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if message?.localizedCaseInsensitiveContains("cannot run two interactive screen captures") == true {
                throw ScreenshotCaptureError.selectionInProgress
            }
            if treatsMissingOutputAsCancellation, message?.isEmpty != false {
                throw ScreenshotCaptureError.selectionCancelled
            }
            throw ScreenshotCaptureError.commandFailed(message ?? "exit \(process.terminationStatus)")
        }

        guard let data = try? Data(contentsOf: fileURL),
              !data.isEmpty else {
            if treatsMissingOutputAsCancellation {
                throw ScreenshotCaptureError.selectionCancelled
            }
            throw ScreenshotCaptureError.captureFailed
        }
        return data
    }

    private static func captureContextWithScreencaptureFallback(prefix: String) -> ScreenContextCaptureResult {
        do {
            let png = try captureWithSystemScreencapture(arguments: ["-x", "-t", "png"], treatsMissingOutputAsCancellation: false)
            guard let image = NSBitmapImageRep(data: png)?.cgImage else {
                throw ScreenshotCaptureError.encodingFailed
            }
            return ScreenContextCaptureResult(
                jpegData: try screenContextJPEG(image),
                diagnostic: contextDiagnostic(prefix: "screencapture fallback")
            )
        } catch {
            return ScreenContextCaptureResult(
                jpegData: nil,
                diagnostic: "\(prefix); screencapture fallback failed: \(error.localizedDescription)"
            )
        }
    }

    /// One image pixel per display point: ScreenCaptureKit already captures at that size, while
    /// `screencapture` returns Retina pixels. Photo-heavy or 1x 4K screens shrink until under the cap.
    private static func screenContextJPEG(_ image: CGImage) throws -> Data {
        let bounds = CGDisplayBounds(CGMainDisplayID())
        var current = image.width > Int(bounds.width.rounded())
            ? try scaled(image, width: Int(bounds.width.rounded()), height: Int(bounds.height.rounded()))
            : image
        var data = try jpegData(current)
        while data.count > maximumTranslationImageBytes {
            let scale = sqrt(Double(maximumTranslationImageBytes) / Double(data.count)) * 0.9
            current = try scaled(
                image,
                width: max(1, Int((Double(current.width) * scale).rounded())),
                height: max(1, Int((Double(current.height) * scale).rounded()))
            )
            data = try jpegData(current)
        }
        return data
    }

    private static func jpegData(_ image: CGImage) throws -> Data {
        guard let data = NSBitmapImageRep(cgImage: image).representation(
            using: .jpeg,
            properties: [.compressionFactor: screenContextJPEGQuality]
        ) else {
            throw ScreenshotCaptureError.encodingFailed
        }
        return data
    }

    private static func resizedPNGDataIfNeeded(_ data: Data) throws -> Data {
        guard let source = NSBitmapImageRep(data: data)?.cgImage else {
            return data
        }

        let bounds = CGDisplayBounds(CGMainDisplayID())
        let displayScale = min(
            1,
            bounds.width / CGFloat(source.width),
            bounds.height / CGFloat(source.height)
        )
        let byteScale = data.count > maximumTranslationImageBytes
            ? min(0.9, sqrt(Double(maximumTranslationImageBytes) / Double(data.count)) * 0.9)
            : 1
        var scale = min(displayScale, CGFloat(byteScale))
        var image = source
        var resized = data

        while scale < 1 {
            image = try scaled(
                source,
                width: max(1, Int((CGFloat(image.width) * scale).rounded())),
                height: max(1, Int((CGFloat(image.height) * scale).rounded()))
            )

            let bitmap = NSBitmapImageRep(cgImage: image)
            guard let encoded = bitmap.representation(using: .png, properties: [:]) else {
                throw ScreenshotCaptureError.encodingFailed
            }
            resized = encoded
            scale = resized.count > maximumTranslationImageBytes
                ? min(0.9, CGFloat(sqrt(Double(maximumTranslationImageBytes) / Double(resized.count)) * 0.9))
                : 1
        }

        return resized
    }

    private static func scaled(_ source: CGImage, width: Int, height: Int) throws -> CGImage {
        guard let context = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            throw ScreenshotCaptureError.encodingFailed
        }

        context.interpolationQuality = .high
        context.draw(source, in: CGRect(x: 0, y: 0, width: width, height: height))
        guard let image = context.makeImage() else {
            throw ScreenshotCaptureError.encodingFailed
        }
        return image
    }

    private static func contextDiagnostic(prefix: String) -> String {
        "\(prefix), full display context"
    }

    private static func shareableContent() async throws -> SCShareableContent {
        try await withCheckedThrowingContinuation { continuation in
            SCShareableContent.getExcludingDesktopWindows(false, onScreenWindowsOnly: true) { content, error in
                if let error {
                    continuation.resume(throwing: error)
                    return
                }

                guard let content else {
                    continuation.resume(throwing: ScreenshotCaptureError.captureFailed)
                    return
                }

                continuation.resume(returning: content)
            }
        }
    }

    private static func captureImage(
        filter: SCContentFilter,
        configuration: SCStreamConfiguration
    ) async throws -> CGImage {
        try await withCheckedThrowingContinuation { continuation in
            SCScreenshotManager.captureImage(contentFilter: filter, configuration: configuration) { image, error in
                if let error {
                    continuation.resume(throwing: error)
                    return
                }

                guard let image else {
                    continuation.resume(throwing: ScreenshotCaptureError.captureFailed)
                    return
                }

                continuation.resume(returning: image)
            }
        }
    }
}
