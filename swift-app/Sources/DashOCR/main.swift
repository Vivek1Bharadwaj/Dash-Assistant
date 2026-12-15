import AppKit
import Foundation
import ImageIO
import Vision

guard CommandLine.arguments.count >= 2 else {
    fputs("Usage: dash-ocr <image-path>\n", stderr)
    exit(1)
}

let imageURL = URL(fileURLWithPath: CommandLine.arguments[1])
let cgImage: CGImage = {
    guard let src = CGImageSourceCreateWithURL(imageURL as CFURL, nil) else {
        fputs("Failed to load image at \(imageURL.path)\n", stderr)
        exit(2)
    }
    let thumbOpts: [CFString: Any] = [
        kCGImageSourceCreateThumbnailFromImageAlways: true,
        kCGImageSourceCreateThumbnailWithTransform: true,
        kCGImageSourceThumbnailMaxPixelSize: 1920,
    ]
    if let scaled = CGImageSourceCreateThumbnailAtIndex(src, 0, thumbOpts as CFDictionary) {
        return scaled
    }
    if let full = CGImageSourceCreateImageAtIndex(src, 0, nil) {
        return full
    }
    fputs("Failed to decode image at \(imageURL.path)\n", stderr)
    exit(2)
}()

var extractedLines: [String] = []
let request = VNRecognizeTextRequest { req, error in
    if let error = error {
        fputs("Vision OCR error: \(error.localizedDescription)\n", stderr)
        return
    }
    guard let observations = req.results as? [VNRecognizedTextObservation] else { return }
    for obs in observations {
        if let top = obs.topCandidates(1).first {
            extractedLines.append(top.string)
        }
    }
}
request.recognitionLevel = .fast
request.usesLanguageCorrection = false

let handler = VNImageRequestHandler(cgImage: cgImage, options: [:])
do {
    try handler.perform([request])
    print(extractedLines.joined(separator: "\n"))
} catch {
    fputs("Vision request failed: \(error.localizedDescription)\n", stderr)
    exit(3)
}
