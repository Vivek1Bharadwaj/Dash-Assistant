import AppKit
import Foundation
import ImageIO
import Vision

guard CommandLine.arguments.count >= 2 else {
    fputs("Usage: dash-ocr <image-path>\n", stderr)
    exit(1)
}

let imageURL = URL(fileURLWithPath: CommandLine.arguments[1])
guard let src = CGImageSourceCreateWithURL(imageURL as CFURL, nil),
      let cgImage = CGImageSourceCreateImageAtIndex(src, 0, nil) else {
    fputs("Failed to load image at \(imageURL.path)\n", stderr)
    exit(2)
}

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
request.recognitionLevel = .accurate
request.usesLanguageCorrection = true

let handler = VNImageRequestHandler(cgImage: cgImage, options: [:])
do {
    try handler.perform([request])
    print(extractedLines.joined(separator: "\n"))
} catch {
    fputs("Vision request failed: \(error.localizedDescription)\n", stderr)
    exit(3)
}
