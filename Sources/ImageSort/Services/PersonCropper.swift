import Foundation
import Vision
import CoreGraphics

/// Finner personer i et bilde med Apple Vision og lager ett utsnitt per person.
/// Utsnittene er små, så den lokale modellen bruker langt kortere tid enn på hele bildet.
enum PersonCropper {
    static let cropMaxPixel = 448
    static let maxCrops = 6

    /// Bokser (Vision-koordinater, origo nede til venstre) for personene i bildet, største først.
    static func personBoxes(in image: CGImage) -> [CGRect] {
        let humans = VNDetectHumanRectanglesRequest()
        humans.upperBodyOnly = false
        let faces = VNDetectFaceRectanglesRequest()
        try? VNImageRequestHandler(cgImage: image).perform([humans, faces])

        var boxes = (humans.results ?? []).filter { $0.confidence > 0.3 }.map(\.boundingBox)
        // Ansikter uten tilhørende kropp (f.eks. et barn på fanget) får en boks rundt hode og overkropp.
        for f in (faces.results ?? []).map(\.boundingBox) where f.width > 0.02 {
            let covered = boxes.contains { $0.intersection(f).area > 0.6 * f.area }
            if !covered {
                let w = f.width * 3, h = f.height * 4
                boxes.append(CGRect(x: f.midX - w / 2, y: f.maxY + f.height * 0.4 - h, width: w, height: h))
            }
        }
        boxes = boxes.map { $0.intersection(CGRect(x: 0, y: 0, width: 1, height: 1)) }.filter { $0.area > 0.004 }
        // Slå sammen bokser som er nesten den samme personen.
        var merged: [CGRect] = []
        for b in boxes.sorted(by: { $0.area > $1.area }) {
            if let i = merged.firstIndex(where: { $0.intersection(b).area > 0.7 * min($0.area, b.area) }) {
                // Behold den største (allerede i listen), men ikke dupliser.
                _ = i
                continue
            }
            merged.append(b)
        }
        return Array(merged.prefix(maxCrops))
    }

    static func crops(of image: CGImage) -> [CGImage] {
        let W = CGFloat(image.width), H = CGFloat(image.height)
        return personBoxes(in: image).compactMap { b in
            let pad: CGFloat = 0.08
            var r = CGRect(x: b.minX * W, y: (1 - b.maxY) * H, width: b.width * W, height: b.height * H)
                .insetBy(dx: -b.width * W * pad, dy: -b.height * H * pad)
                .intersection(CGRect(x: 0, y: 0, width: W, height: H))
            r = r.integral
            guard r.width > 16, r.height > 16, let c = image.cropping(to: r) else { return nil }
            return scaled(c, maxSide: cropMaxPixel)
        }
    }

    static func scaled(_ image: CGImage, maxSide: Int) -> CGImage? {
        let s = min(1, CGFloat(maxSide) / CGFloat(max(image.width, image.height)))
        if s >= 1 { return image }
        let w = Int(CGFloat(image.width) * s), h = Int(CGFloat(image.height) * s)
        guard let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return nil }
        ctx.interpolationQuality = .high
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        return ctx.makeImage()
    }
}

extension CGRect {
    var area: CGFloat { isNull ? 0 : width * height }
}
