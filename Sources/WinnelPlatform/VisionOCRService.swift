import Foundation
import ImageIO
import Vision
import WinnelCore

public enum VisionOCRError: Error, Equatable, Sendable {
    case invalidImage
    case canceled
    case recognitionFailed
}

/// Abstract local-only image text recognition interface enabling deterministic offline unit tests
/// alongside real on-device Apple Vision recognition.
public protocol TextRecognizing: Sendable {
    func recognizeText(from imageData: Data) async throws -> String?
}

/// On-device Apple Vision text recognizer (`VNRecognizeTextRequest` with `.accurate` recognition).
/// Strictly offline — zero network access, zero remote model downloads. Runs serially on a
/// dedicated utility queue with bounded 2048 px thumbnail decoding and direct `VNRequest.cancel()`
/// bridging from Swift task cancellation.
public final class VisionTextRecognizer: TextRecognizing, @unchecked Sendable {
    public static let maxRecognitionPixelDimension = 2_048

    private let queue = DispatchQueue(label: "org.madeordinary.winnel.ocr", qos: .utility)

    public init() {}

    /// Pauses opportunistic background OCR under heavy thermal pressure or Low Power Mode.
    public static func shouldDeferBackgroundWork() -> Bool {
        let info = ProcessInfo.processInfo
        if info.isLowPowerModeEnabled { return true }
        switch info.thermalState {
        case .serious, .critical:
            return true
        case .nominal, .fair:
            return false
        @unknown default:
            return true
        }
    }

    public func recognizeText(from imageData: Data) async throws -> String? {
        try Task.checkCancellation()
        guard CapturePolicy().permitsImage(imageData) else {
            throw VisionOCRError.invalidImage
        }

        final class CancelBox: @unchecked Sendable {
            private let lock = NSLock()
            private var cancelled = false
            private var request: VNRecognizeTextRequest?
            func attach(_ req: VNRecognizeTextRequest) -> Bool {
                lock.withLock {
                    if cancelled { return false }
                    request = req
                    return true
                }
            }
            func cancel() {
                let req: VNRecognizeTextRequest? = lock.withLock {
                    cancelled = true
                    return request
                }
                req?.cancel()
            }
            var isCancelled: Bool { lock.withLock { cancelled } }
        }

        let box = CancelBox()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                queue.async {
                    if box.isCancelled {
                        continuation.resume(throwing: CancellationError())
                        return
                    }
                    guard let cgImage = Self.decodeBoundedCGImage(from: imageData) else {
                        continuation.resume(throwing: VisionOCRError.invalidImage)
                        return
                    }
                    if box.isCancelled {
                        continuation.resume(throwing: CancellationError())
                        return
                    }
                    let request = VNRecognizeTextRequest()
                    request.recognitionLevel = .accurate
                    request.usesLanguageCorrection = true
                    request.automaticallyDetectsLanguage = true
                    guard box.attach(request) else {
                        continuation.resume(throwing: CancellationError())
                        return
                    }
                    let handler = VNImageRequestHandler(cgImage: cgImage, options: [:])
                    do {
                        try handler.perform([request])
                    } catch {
                        if box.isCancelled {
                            continuation.resume(throwing: CancellationError())
                        } else {
                            continuation.resume(throwing: VisionOCRError.recognitionFailed)
                        }
                        return
                    }
                    if box.isCancelled {
                        continuation.resume(throwing: CancellationError())
                        return
                    }
                    let observations = request.results ?? []
                    let lines = observations.compactMap { observation -> String? in
                        let candidate = observation.topCandidates(1).first?.string
                            .trimmingCharacters(in: .whitespacesAndNewlines)
                        return (candidate?.isEmpty == false) ? candidate : nil
                    }
                    let joined = lines.joined(separator: "\n")
                    continuation.resume(returning: joined.isEmpty ? nil : joined)
                }
            }
        } onCancel: {
            box.cancel()
        }
    }

    /// Decodes a bounded, orientation-applied `CGImage` (`<= 2048 px` per axis, `<= 16 MiB` RGBA)
    /// without allocating unbounded full-resolution bitmaps on 8 GB Macs.
    private static func decodeBoundedCGImage(from data: Data) -> CGImage? {
        guard let source = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary),
              CGImageSourceGetCount(source) == 1 else {
            return nil
        }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxRecognitionPixelDimension,
            kCGImageSourceShouldCacheImmediately: true
        ]
        return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
    }
}
