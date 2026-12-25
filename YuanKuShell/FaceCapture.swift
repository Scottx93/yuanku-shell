import SwiftUI
import UIKit
import Vision

/// Build 70 pause-frame face capture (Scott 2026-12-25):
/// detection and cropping only. This deliberately does not
/// identify a person: the user manually chooses “新建演员”
/// or an existing actor before anything is written back
/// to the library. Build 73 adds a manual side-by-side
/// comparison against saved actor photos for the user's
/// own eyes -- no similarity score, face print, template
/// or identity recommendation is computed anywhere.
/// Build 73 face-quality scoring (Scott 2026-12-25):
/// sharpness 35 + frontal pose 25 + eyes-open 15 +
/// landmark completeness (occlusion proxy) 15 +
/// lighting 10 = 100. Quality only, never identity.
/// Per-face quality breakdown, each 0-100 (build 73).
/// Measures how suitable the frame is as an avatar
/// photo; it is not a face print and is never compared
/// between people.
struct FaceQualityScore {
    var sharpness: Double = 0
    /// Composite quality breakdown (build 73); the
    /// auto-pick ranks by quality.total.
    var quality: FaceQualityScore = .zero
    var frontal: Double = 0
    var eyesOpen: Double = 0
    var completeness: Double = 0
    var lighting: Double = 0
    var total: Double {
        sharpness * 0.35 + frontal * 0.25
            + eyesOpen * 0.15 + completeness * 0.15
            + lighting * 0.10
    }
    static let zero = FaceQualityScore()
}

struct DetectedFaceCrop: Identifiable {
    let id: Int
    /// Face rectangle in the frame, normalised with a
    /// top-left origin for SwiftUI overlay drawing.
    let box: CGRect
    let image: UIImage
    let jpeg: Data
    /// Laplacian-variance sharpness of the face region
    /// (build 72): higher is clearer. A quality score
    /// only; it is not a face print or identity feature.
    var sharpness: Double = 0
    /// Seconds from the paused moment this face's frame
    /// was grabbed at (0 = the paused frame itself).
    var frameOffset: Double = 0
}

/// One candidate frame around the paused moment
/// (build 72): the frame image plus every face found
/// in it, best quality first. Frames with no face are kept
/// so the user can still switch to them manually.
struct FaceFrameCandidate: Identifiable {
    let id: Int
    let offset: Double
    let time: Double
    let image: UIImage
    let faces: [DetectedFaceCrop]
    var bestQuality: Double {
        faces.map(\.quality.total).max() ?? 0
    }
    var offsetLabel: String {
        if abs(offset) < 0.05 { return "暂停帧" }
        return String(format: "%+.1f秒", offset)
    }
}

struct FaceActorCandidate: Decodable, Identifiable {
    let name: String
    let display: String
    let count: Int
    let region: String
    let photo: String?
    var id: String { name }
}

enum FaceCaptureProcessor {
    /// Detect every face in a paused frame and make a
    /// square head/shoulders crop for each one. Vision's
    /// rectangle request returns locations only; no face
    /// print, embedding or identity matching is created.
    static func detectFaces(
        in source: UIImage, frameOffset: Double = 0,
        idBase: Int = 0) async throws
        -> [DetectedFaceCrop] {
        try await Task.detached(priority: .userInitiated) {
            let image = normalized(source)
            guard let cgImage = image.cgImage else { return [] }
            // Landmarks request (build 73) also yields
            // pose angles and eye/nose/mouth regions for
            // quality scoring; still locations only, no
            // face print or identity feature is created.
            let request = VNDetectFaceLandmarksRequest()
            let handler = VNImageRequestHandler(
                cgImage: cgImage, orientation: .up,
                options: [:])
            try handler.perform([request])
            // Score every face for composite quality and
            // return best first (build 73; build 72 ranked
            // by sharpness alone, which could pick a sharp
            // profile or closed-eyes frame). Area only
            // breaks near-ties in ordering.
            let scored = (request.results ?? []).map {
                observation -> (box: CGRect, raw: Double,
                                quality: FaceQualityScore,
                                area: CGFloat) in
                let visionBox = observation.boundingBox
                let box = CGRect(
                    x: visionBox.minX,
                    y: 1 - visionBox.maxY,
                    width: visionBox.width,
                    height: visionBox.height)
                let stats = regionStats(
                    cgImage: cgImage, box: box)
                return (box, stats.variance,
                        qualityScore(
                            observation: observation,
                            box: box, stats: stats),
                        visionBox.width * visionBox.height)
            }.sorted {
                if abs($0.quality.total
                       - $1.quality.total) > 1 {
                    return $0.quality.total
                        > $1.quality.total
                }
                return $0.area > $1.area
            }
            return scored.enumerated().compactMap {
                index, entry in
                guard let crop = squareCrop(
                    image: image, faceBox: entry.box),
                      let jpeg = crop.jpegData(
                        compressionQuality: 0.9)
                else { return nil }
                return DetectedFaceCrop(
                    id: idBase + index, box: entry.box,
                    image: crop, jpeg: jpeg,
                    sharpness: entry.raw,
                    quality: entry.quality,
                    frameOffset: frameOffset)
            }
        }.value
    }

    /// Pixel stats of one face region over the face box
    /// normalised to 128x128 grey: Laplacian variance
    /// (sharpness; normalising the size makes frames
    /// comparable -- a larger, detailed face keeps its
    /// detail when shrunk, a small or motion-blurred
    /// face stays smooth when stretched), mean luma,
    /// luma deviation and clipped-pixel fraction for
    /// the lighting score. Image quality only; no
    /// feature vector is stored or compared.
    private struct RegionStats {
        var variance = 0.0
        var meanLuma = 0.0
        var lumaStdDev = 0.0
        var clippedFraction = 1.0
    }

    private static func regionStats(
        cgImage: CGImage, box: CGRect) -> RegionStats {
        let width = CGFloat(cgImage.width)
        let height = CGFloat(cgImage.height)
        let rect = CGRect(
            x: box.minX * width, y: box.minY * height,
            width: box.width * width,
            height: box.height * height)
            .integral
            .intersection(CGRect(x: 0, y: 0,
                                 width: width, height: height))
        guard rect.width >= 8, rect.height >= 8,
              let faceImage = cgImage.cropping(to: rect)
        else { return RegionStats() }
        let side = 128
        var pixels = [UInt8](repeating: 0,
                             count: side * side)
        guard let context = CGContext(
            data: &pixels, width: side, height: side,
            bitsPerComponent: 8, bytesPerRow: side,
            space: CGColorSpaceCreateDeviceGray(),
            bitmapInfo: CGImageAlphaInfo.none.rawValue)
        else { return RegionStats() }
        context.interpolationQuality = .high
        context.draw(faceImage,
                     in: CGRect(x: 0, y: 0,
                                width: side, height: side))
        var sum = 0.0
        var sumSq = 0.0
        var lumaSum = 0.0
        var count = 0.0
        for y in 1..<(side - 1) {
            for x in 1..<(side - 1) {
                let i = y * side + x
                let lap = 4.0 * Double(pixels[i])
                    - Double(pixels[i - 1])
                    - Double(pixels[i + 1])
                    - Double(pixels[i - side])
                    - Double(pixels[i + side])
                sum += lap
                sumSq += lap * lap
                lumaSum += Double(pixels[i])
                count += 1
            }
        }
        guard count > 0 else { return RegionStats() }
        let mean = sum / count
        var variance = max(0, sumSq / count - mean * mean)
        let meanLuma = lumaSum / count
        if meanLuma < 12 || meanLuma > 243 {
            variance *= 0.25
        }
        var lumaSq = 0.0
        var clipped = 0.0
        for value in pixels {
            let v = Double(value)
            lumaSq += (v - meanLuma) * (v - meanLuma)
            if v < 8 || v > 247 { clipped += 1 }
        }
        return RegionStats(
            variance: variance, meanLuma: meanLuma,
            lumaStdDev: (lumaSq / Double(pixels.count))
                .squareRoot(),
            clippedFraction: clipped
                / Double(pixels.count))
    }

    private static func clamp100(_ value: Double)
        -> Double {
        min(100, max(0, value))
    }

    /// Composite quality for one detected face.
    /// Weights: sharpness 35, frontal 25, eyes 15,
    /// completeness 15, lighting 10 (see total).
    private static func qualityScore(
        observation: VNFaceObservation, box: CGRect,
        stats: RegionStats) -> FaceQualityScore {
        // Sharpness: log scale, variance 100 -> 0,
        // 1k -> 33, 10k -> 67, 100k -> 100 (synthetic
        // check build 72: clear 83k, blurred 1.6k).
        let sharp = clamp100(
            (log10(stats.variance + 1) - 2) / 3 * 100)
        // Frontal pose from Vision yaw/pitch/roll
        // (radians); missing angles fall back to nose
        // symmetry, then neutral 50.
        var frontal = 50.0
        if let yaw = observation.yaw?.doubleValue,
           let pitch = observation.pitch?.doubleValue {
            let yawDeg = abs(yaw) * 180 / .pi
            let pitchDeg = abs(pitch) * 180 / .pi
            let rollDeg = abs(
                observation.roll?.doubleValue ?? 0)
                * 180 / .pi
            frontal = clamp100(100
                * exp(-pow(yawDeg / 38, 2)
                      - pow(pitchDeg / 34, 2)
                      - 0.4 * pow(rollDeg / 30, 2)))
        } else if let landmarks = observation.landmarks,
                  let nose = landmarks.nose,
                  !nose.normalizedPoints.isEmpty {
            let noseX = nose.normalizedPoints
                .map(\.x).reduce(0, +)
                / CGFloat(nose.normalizedPoints.count)
            frontal = clamp100(
                100 - abs(Double(noseX) - 0.5) * 260)
        }
        // Eyes-open: eye landmark cloud height/width;
        // open ~0.28+, closed <0.08.
        func eyeScore(
            _ region: VNFaceLandmarkRegion2D?)
            -> Double? {
            guard let points = region?.normalizedPoints,
                  points.count >= 4 else { return nil }
            let xs = points.map(\.x)
            let ys = points.map(\.y)
            let w = Double((xs.max() ?? 0)
                           - (xs.min() ?? 0))
            let h = Double((ys.max() ?? 0)
                           - (ys.min() ?? 0))
            guard w > 0.01 else { return nil }
            return clamp100((h / w - 0.08) / 0.20 * 100)
        }
        let landmarks = observation.landmarks
        let leftEye = eyeScore(landmarks?.leftEye)
        let rightEye = eyeScore(landmarks?.rightEye)
        let eyes: Double
        switch (leftEye, rightEye) {
        case let (l?, r?): eyes = (l + r) / 2
        case let (l?, nil): eyes = l * 0.7
        case let (nil, r?): eyes = r * 0.7
        case (nil, nil): eyes = 20
        }
        // Completeness (occlusion proxy): weighted
        // landmark regions present with enough points;
        // a face clipped by the frame edge is docked.
        var completeness = 0.0
        if let landmarks {
            let regions: [(VNFaceLandmarkRegion2D?,
                           Double, Int)] = [
                (landmarks.leftEye, 15, 4),
                (landmarks.rightEye, 15, 4),
                (landmarks.nose, 15, 3),
                (landmarks.outerLips, 15, 4),
                (landmarks.leftEyebrow, 10, 3),
                (landmarks.rightEyebrow, 10, 3),
                (landmarks.faceContour, 10, 5),
                (landmarks.medianLine, 10, 3),
            ]
            for (region, weight, minPoints) in regions
            where (region?.pointCount ?? 0) >= minPoints {
                completeness += weight
            }
        } else {
            completeness = 30
        }
        if box.minX < 0.01 || box.minY < 0.01
            || box.maxX > 0.99 || box.maxY > 0.99 {
            completeness *= 0.85
        }
        // Lighting: mean luma near 130, healthy
        // contrast, few clipped black/white pixels.
        let meanScore = 100 * exp(
            -pow((stats.meanLuma - 130) / 62, 2))
        let contrastScore = clamp100(
            stats.lumaStdDev / 45 * 100)
        let clipScore = clamp100(
            100 - stats.clippedFraction * 160)
        let lighting = clamp100(meanScore * 0.45
            + contrastScore * 0.35 + clipScore * 0.20)
        return FaceQualityScore(
            sharpness: sharp, frontal: frontal,
            eyesOpen: eyes,
            completeness: clamp100(completeness),
            lighting: lighting)
    }

    /// Manual fallback when Vision finds no face (profile,
    /// occlusion or a very small face): a centre square
    /// the user can still bind manually. It is labelled as
    /// a centre crop in the panel, never as a detection.
    static func centerCrop(in source: UIImage)
        -> DetectedFaceCrop? {
        let image = normalized(source)
        let side = min(image.size.width, image.size.height)
        guard side > 0,
              let crop = crop(
                image: image,
                rect: CGRect(
                    x: (image.size.width - side) / 2,
                    y: (image.size.height - side) / 2,
                    width: side, height: side)),
              let jpeg = crop.jpegData(
                compressionQuality: 0.9)
        else { return nil }
        return DetectedFaceCrop(
            id: -1,
            box: CGRect(x: 0.35, y: 0.2,
                        width: 0.3, height: 0.3),
            image: crop, jpeg: jpeg)
    }

    private static func normalized(_ image: UIImage)
        -> UIImage {
        guard image.imageOrientation != .up else { return image }
        let format = UIGraphicsImageRendererFormat()
        format.scale = image.scale
        format.opaque = true
        return UIGraphicsImageRenderer(
            size: image.size, format: format).image { _ in
                image.draw(in: CGRect(origin: .zero,
                                      size: image.size))
            }
    }

    private static func squareCrop(
        image: UIImage, faceBox: CGRect) -> UIImage? {
        let width = image.size.width
        let height = image.size.height
        let face = CGRect(
            x: faceBox.minX * width,
            y: faceBox.minY * height,
            width: faceBox.width * width,
            height: faceBox.height * height)
        // About 2.6 face widths: whole face, neck and a
        // little shoulder, matching the library's round
        // avatar framing without cutting the chin/forehead.
        let side = min(
            min(width, height),
            max(face.width, face.height) * 2.6)
        guard side > 0 else { return nil }
        let centerX = face.midX
        // Shift the square slightly down from the face
        // centre so the face sits in the upper-middle of
        // the circle instead of dead centre.
        let centerY = face.midY + side * 0.08
        let originX = min(
            max(0, centerX - side / 2), width - side)
        let originY = min(
            max(0, centerY - side / 2), height - side)
        return crop(
            image: image,
            rect: CGRect(x: originX, y: originY,
                         width: side, height: side))
    }

    private static func crop(
        image: UIImage, rect: CGRect) -> UIImage? {
        guard let cgImage = image.cgImage else { return nil }
        let scale = image.scale
        let pixelRect = CGRect(
            x: rect.minX * scale,
            y: rect.minY * scale,
            width: rect.width * scale,
            height: rect.height * scale).integral
        guard let cropped = cgImage.cropping(to: pixelRect)
        else { return nil }
        let result = UIImage(
            cgImage: cropped, scale: scale,
            orientation: .up)
        // Avatars do not need a multi-megapixel upload;
        // cap at 800px while keeping the crop square.
        let maxSide: CGFloat = 800
        guard result.size.width > maxSide else { return result }
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        return UIGraphicsImageRenderer(
            size: CGSize(width: maxSide, height: maxSide),
            format: format).image { _ in
                result.draw(in: CGRect(
                    x: 0, y: 0,
                    width: maxSide, height: maxSide))
            }
    }
}

/// Pause-frame binding panel. The user picks a detected
/// face first, then explicitly chooses a new actor or an
/// existing actor; nothing is auto-identified or saved
/// before the final button.
struct FaceCapturePanel: View {
    /// Candidate frames around the paused moment,
    /// offset-ascending; the best-quality face overall
    /// is pre-selected (build 73), switching is manual.
    let frames: [FaceFrameCandidate]
    let candidates: [FaceActorCandidate]
    let currentActors: [String]
    let defaultRegion: String
    let loading: Bool
    let saving: Bool
    let message: String
    let onSave: (_ name: String, _ region: String,
                 _ isNew: Bool, _ addToCast: Bool,
                 _ crop: DetectedFaceCrop) -> Void
    let onClose: () -> Void

    @State private var selectedFrameID: Int? = nil
    @State private var selectedFaceID: Int? = nil
    @State private var useCenterCrop = false
    @State private var mode = "new"
    @State private var newName = ""
    @State private var region = "asia"
    @State private var search = ""
    @State private var compareSearch = ""
    @State private var selectedActor = ""
    @State private var addToCast = true
    @FocusState private var nameFocused: Bool
    @FocusState private var searchFocused: Bool
    @FocusState private var compareFocused: Bool

    /// Frame holding the best-quality face overall.
    private var bestFrame: FaceFrameCandidate? {
        frames.filter { !$0.faces.isEmpty }
            .max { $0.bestQuality < $1.bestQuality }
    }
    private var currentFrame: FaceFrameCandidate? {
        if let selectedFrameID,
           let hit = frames.first(where: {
               $0.id == selectedFrameID }) {
            return hit
        }
        return bestFrame ?? frames.first
    }
    private var frame: UIImage? { currentFrame?.image }
    private var faces: [DetectedFaceCrop] {
        currentFrame?.faces ?? []
    }
    private var centerCrop: DetectedFaceCrop? {
        frame.flatMap { FaceCaptureProcessor.centerCrop(in: $0) }
    }
    private var selectedCrop: DetectedFaceCrop? {
        if useCenterCrop { return centerCrop }
        if let selectedFaceID,
           let hit = faces.first(where: {
               $0.id == selectedFaceID }) {
            return hit
        }
        return faces.first
    }
    private var existingNames: Set<String> {
        Set(candidates.map { $0.name.lowercased() })
    }
    private var trimmedName: String {
        newName.trimmingCharacters(in: .whitespacesAndNewlines)
    }
    private var newNameExists: Bool {
        existingNames.contains(trimmedName.lowercased())
    }
    private var filteredCandidates: [FaceActorCandidate] {
        let keyword = search
            .trimmingCharacters(in: .whitespaces)
            .lowercased()
        var byName: [String: FaceActorCandidate] = [:]
        for candidate in candidates {
            byName[candidate.name] = candidate
        }
        // Current cast first (the usual “update this
        // actor's photo” case), then the rest by count.
        var ordered: [FaceActorCandidate] = []
        for name in currentActors {
            ordered.append(byName[name] ?? FaceActorCandidate(
                name: name, display: name, count: 0,
                region: defaultRegion, photo: nil))
        }
        ordered += candidates
            .filter { !currentActors.contains($0.name) }
            .sorted {
                if $0.count != $1.count {
                    return $0.count > $1.count
                }
                return $0.name.localizedCompare($1.name)
                    == .orderedAscending
            }
        return Array(ordered.filter {
            keyword.isEmpty
                || $0.name.lowercased().contains(keyword)
                || $0.display.lowercased().contains(keyword)
        }.prefix(40))
    }
    /// Actors who already have a saved photo, for the
    /// manual side-by-side comparison (build 73).
    /// Ordering is only current-cast first, then library
    /// video count -- never any resemblance to the
    /// grabbed face, which is not measured at all.
    private var savedPhotoCandidates: [FaceActorCandidate] {
        let keyword = compareSearch
            .trimmingCharacters(in: .whitespaces)
            .lowercased()
        let withPhoto = candidates.filter {
            !($0.photo ?? "").isEmpty
        }
        var byName: [String: FaceActorCandidate] = [:]
        for candidate in withPhoto {
            byName[candidate.name] = candidate
        }
        var ordered: [FaceActorCandidate] = []
        for name in currentActors {
            if let hit = byName[name] { ordered.append(hit) }
        }
        ordered += withPhoto
            .filter { !currentActors.contains($0.name) }
            .sorted {
                if $0.count != $1.count {
                    return $0.count > $1.count
                }
                return $0.name.localizedCompare($1.name)
                    == .orderedAscending
            }
        return Array(ordered.filter {
            keyword.isEmpty
                || $0.name.lowercased().contains(keyword)
                || $0.display.lowercased().contains(keyword)
        }.prefix(60))
    }
    private var savedPhotoTotal: Int {
        candidates.filter { !($0.photo ?? "").isEmpty }.count
    }
    private var selectedCandidate: FaceActorCandidate? {
        filteredCandidates.first { $0.name == selectedActor }
            ?? candidates.first { $0.name == selectedActor }
    }
    private var canSave: Bool {
        guard selectedCrop != nil, !loading, !saving
        else { return false }
        if mode == "new" {
            return !trimmedName.isEmpty && !newNameExists
        }
        return !selectedActor.isEmpty
    }

    var body: some View {
        FloatingPanel(
            title: "识别人脸",
            maxWidth: 460, widthFraction: 0.94,
            maxHeightFraction: 0.86,
            bottomPadding: 24,
            trailingAnchored: true, topAnchored: true,
            preferredContentHeight: 720,
            onClose: onClose) {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    if loading {
                        HStack(spacing: 10) {
                            ProgressView()
                            Text("正在暂停点附近取多帧，自动选质量最高的人脸…")
                                .foregroundColor(.secondary)
                        }
                        .frame(maxWidth: .infinity,
                               minHeight: 180)
                    } else if let frame {
                        if let best = bestFrame {
                            Label(
                                best.id == currentFrame?.id
                                    ? "已自动选质量最高帧（\(best.offsetLabel)）"
                                    : "质量最高帧在\(best.offsetLabel)，当前为手动选择的帧",
                                systemImage: "sparkles")
                                .font(.footnote.weight(.semibold))
                                .foregroundColor(.secondary)
                        }
                        framePreview(frame)
                        frameChoices
                        faceChoices
                        if let crop = selectedCrop {
                            cropPreview(crop)
                            savedPhotoComparison(crop)
                        }
                        modePicker
                        if mode == "new" {
                            newActorForm
                        } else {
                            existingActorForm
                        }
                        if !message.isEmpty {
                            Text(message)
                                .font(.footnote)
                                .foregroundColor(.secondary)
                                .fixedSize(horizontal: false,
                                           vertical: true)
                        }
                        saveButton
                        Text("只检测人脸位置、按质量评分（清晰度/正脸/睁眼/完整度/光线）选帧并裁切；已保存照片对照只供你肉眼比对，不计算相似度、不做身份识别，保存前由你手动选择演员。")
                            .font(.caption)
                            .foregroundColor(.secondary)
                    } else {
                        Text(message.isEmpty
                             ? "当前帧取不到，请换一个暂停位置再试。"
                             : message)
                            .foregroundColor(.secondary)
                            .frame(maxWidth: .infinity,
                                   minHeight: 160)
                    }
                }
                .padding(.horizontal, 20)
                .padding(.bottom, 18)
            }
            .scrollDismissesKeyboard(.interactively)
        }
        .onAppear {
            region = defaultRegion == "west" ? "west" : "asia"
            selectedFrameID = currentFrame?.id
            selectedFaceID = faces.first?.id
            if currentActors.count == 1 {
                mode = "existing"
                selectedActor = currentActors[0]
                addToCast = false
            }
        }
        .onChange(of: frames.map(\.id)) { _, _ in
            selectedFrameID = currentFrame?.id
            selectedFaceID = faces.first?.id
            if !faces.isEmpty { useCenterCrop = false }
        }
    }

    @ViewBuilder
    private func framePreview(_ frame: UIImage) -> some View {
        GeometryReader { geo in
            let imageAspect = frame.size.width
                / max(frame.size.height, 1)
            let boxAspect = geo.size.width / geo.size.height
            let fitted = imageAspect > boxAspect
                ? CGSize(width: geo.size.width,
                         height: geo.size.width / imageAspect)
                : CGSize(width: geo.size.height * imageAspect,
                         height: geo.size.height)
            let origin = CGPoint(
                x: (geo.size.width - fitted.width) / 2,
                y: (geo.size.height - fitted.height) / 2)
            ZStack(alignment: .topLeading) {
                Image(uiImage: frame)
                    .resizable()
                    .scaledToFit()
                    .frame(width: geo.size.width,
                           height: geo.size.height)
                ForEach(Array(faces.enumerated()),
                        id: \.element.id) { index, face in
                    let selected = !useCenterCrop
                        && selectedCrop?.id == face.id
                    Button {
                        selectedFaceID = face.id
                        useCenterCrop = false
                    } label: {
                        RoundedRectangle(cornerRadius: 8)
                            .stroke(
                                selected
                                    ? Color(
                                        red: 0.96,
                                        green: 0.71,
                                        blue: 0.01)
                                    : Color.white.opacity(0.85),
                                lineWidth: selected ? 3 : 2)
                            .background(
                                Color.black.opacity(0.08),
                                in: RoundedRectangle(
                                    cornerRadius: 8))
                            .overlay(alignment: .topLeading) {
                                Text("\(index + 1)")
                                    .font(.caption2.weight(.bold))
                                    .foregroundColor(.black)
                                    .padding(.horizontal, 6)
                                    .padding(.vertical, 2)
                                    .background(
                                        Color(
                                            red: 0.96,
                                            green: 0.71,
                                            blue: 0.01),
                                        in: Capsule())
                                    .padding(4)
                            }
                    }
                    .buttonStyle(.plain)
                    .frame(
                        width: max(28, face.box.width
                                   * fitted.width),
                        height: max(28, face.box.height
                                    * fitted.height))
                    .offset(
                        x: origin.x + face.box.minX
                            * fitted.width,
                        y: origin.y + face.box.minY
                            * fitted.height)
                    .accessibilityLabel(
                        "选择第 \(index + 1) 张人脸")
                }
            }
        }
        .frame(height: 220)
        .background(Color.black.opacity(0.85),
                    in: RoundedRectangle(cornerRadius: 14))
        .clipShape(RoundedRectangle(cornerRadius: 14))
    }

    /// Candidate-frame strip: tap to switch frame
    /// manually; the auto-picked best-quality frame is
    /// badged. No-face frames stay switchable so the
    /// centre-crop fallback remains reachable.
    @ViewBuilder
    private var frameChoices: some View {
        if frames.count > 1 {
            VStack(alignment: .leading, spacing: 8) {
                Text("候选帧（暂停点 ±3 秒）")
                    .font(.headline)
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 10) {
                        ForEach(frames) { candidate in
                            let isCurrent =
                                candidate.id == currentFrame?.id
                            let isBest =
                                candidate.id == bestFrame?.id
                            Button {
                                selectedFrameID = candidate.id
                                selectedFaceID =
                                    candidate.faces.first?.id
                                useCenterCrop =
                                    candidate.faces.isEmpty
                                    && useCenterCrop
                            } label: {
                                VStack(spacing: 4) {
                                    Image(uiImage: candidate.image)
                                        .resizable()
                                        .scaledToFill()
                                        .frame(width: 84, height: 48)
                                        .clipShape(
                                            RoundedRectangle(
                                                cornerRadius: 8))
                                        .overlay(
                                            RoundedRectangle(
                                                cornerRadius: 8)
                                                .stroke(
                                                    isCurrent
                                                        ? Color(
                                                            red: 0.96,
                                                            green: 0.71,
                                                            blue: 0.01)
                                                        : Color.secondary
                                                            .opacity(0.35),
                                                    lineWidth: 3))
                                        .overlay(alignment: .topLeading) {
                                            if isBest {
                                                Text("最佳")
                                                    .font(.caption2
                                                        .weight(.bold))
                                                    .foregroundColor(.black)
                                                    .padding(.horizontal, 6)
                                                    .padding(.vertical, 2)
                                                    .background(
                                                        Color(
                                                            red: 0.96,
                                                            green: 0.71,
                                                            blue: 0.01),
                                                        in: Capsule())
                                                    .padding(4)
                                            }
                                        }
                                    Text(candidate.faces.isEmpty
                                         ? "\(candidate.offsetLabel) · 无脸"
                                         : candidate.offsetLabel)
                                        .font(.caption)
                                        .foregroundColor(
                                            isCurrent
                                                ? .primary
                                                : .secondary)
                                }
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel(
                                "候选帧\(candidate.offsetLabel)\(isBest ? "，质量最佳" : "")")
                        }
                    }
                    .padding(.vertical, 2)
                }
            }
        }
    }

    @ViewBuilder
    private var faceChoices: some View {
        if faces.isEmpty {
            VStack(alignment: .leading, spacing: 8) {
                Text(frames.count > 1 && bestFrame == nil
                     ? "候选帧里都没有检测到人脸"
                     : "这一帧没有检测到人脸")
                    .font(.headline)
                Text("可以换一个正脸更清楚的位置暂停再试，或切换候选帧使用画面中心裁切后手动绑定。")
                    .font(.footnote)
                    .foregroundColor(.secondary)
                Button(useCenterCrop
                       ? "已使用画面中心裁切"
                       : "使用画面中心裁切") {
                    useCenterCrop = true
                }
                .buttonStyle(.bordered)
            }
        } else {
            VStack(alignment: .leading, spacing: 8) {
                Text(faces.count == 1
                     ? "检测到 1 张人脸（已按质量排序）"
                     : "检测到 \(faces.count) 张人脸，点框选择（已按质量排序）")
                    .font(.headline)
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 10) {
                        ForEach(Array(faces.enumerated()),
                                id: \.element.id) { index, face in
                            Button {
                                selectedFaceID = face.id
                                useCenterCrop = false
                            } label: {
                                VStack(spacing: 5) {
                                    Image(uiImage: face.image)
                                        .resizable()
                                        .scaledToFill()
                                        .frame(width: 64, height: 64)
                                        .clipShape(Circle())
                                        .overlay(Circle().stroke(
                                            !useCenterCrop
                                                && selectedCrop?.id
                                                    == face.id
                                                ? Color(
                                                    red: 0.96,
                                                    green: 0.71,
                                                    blue: 0.01)
                                                : Color.secondary
                                                    .opacity(0.35),
                                            lineWidth: 3))
                                    Text("人脸 \(index + 1)")
                                        .font(.caption)
                                    Text("质量 \(Int(face.quality.total.rounded()))")
                                        .font(.caption2.weight(.semibold))
                                        .foregroundColor(.secondary)
                                }
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel(
                                "选择人脸 \(index + 1)")
                        }
                    }
                    .padding(.vertical, 2)
                }
            }
        }
    }

    private func cropPreview(
        _ crop: DetectedFaceCrop) -> some View {
        HStack(spacing: 14) {
            Image(uiImage: crop.image)
                .resizable()
                .scaledToFill()
                .frame(width: 92, height: 92)
                .clipShape(Circle())
                .overlay(Circle().stroke(
                    Color.secondary.opacity(0.35)))
            VStack(alignment: .leading, spacing: 5) {
                Text(useCenterCrop
                     ? "画面中心裁切预览"
                     : "演员照片预览")
                    .font(.headline)
                Text("保存为方形照片，演员列表里以圆形头像显示。")
                    .font(.footnote)
                    .foregroundColor(.secondary)
                if !useCenterCrop {
                    qualityBreakdown(crop.quality)
                }
            }
            Spacer(minLength: 0)
        }
        .padding(12)
        .background(Color.secondary.opacity(0.10),
                    in: RoundedRectangle(cornerRadius: 14))
    }

    /// Quality total + sub-scores for the selected
    /// face (build 73). Weights: 清晰 35 / 正脸 25 /
    /// 睁眼 15 / 完整 15 / 光线 10.
    private func qualityBreakdown(
        _ quality: FaceQualityScore) -> some View {
        let items: [(String, Double)] = [
            ("清晰", quality.sharpness),
            ("正脸", quality.frontal),
            ("睁眼", quality.eyesOpen),
            ("完整", quality.completeness),
            ("光线", quality.lighting),
        ]
        return VStack(alignment: .leading, spacing: 3) {
            Text("质量总分 \(Int(quality.total.rounded()))")
                .font(.footnote.weight(.bold))
            Text(items.map {
                "\($0.0) \(Int($0.1.rounded()))"
            }.joined(separator: " · "))
                .font(.caption)
                .foregroundColor(.secondary)
        }
    }

    /// Manual comparison against saved actor photos
    /// (build 73, Scott「识别人脸能和我已经保存的演员
    /// 照片比对吗」): the grabbed crop sits beside the
    /// tapped actor's saved photo for the user's own
    /// eyes. Tapping a photo only selects that actor in
    /// the existing update-photo flow below; nothing is
    /// scored, ranked or matched by the app.
    @ViewBuilder
    private func savedPhotoComparison(
        _ crop: DetectedFaceCrop) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("已保存演员照片对照")
                .font(.headline)
            Text("左边是抓取的人脸，点下方任意已保存照片放到右边，自己肉眼比对；App 不计算相似度、不会判断是谁。点选后即按该演员走「更新已有演员照片」。")
                .font(.footnote)
                .foregroundColor(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            HStack(alignment: .top, spacing: 16) {
                VStack(spacing: 5) {
                    Image(uiImage: crop.image)
                        .resizable()
                        .scaledToFill()
                        .frame(width: 92, height: 92)
                        .clipShape(Circle())
                        .overlay(Circle().stroke(
                            Color(
                                red: 0.96, green: 0.71,
                                blue: 0.01),
                            lineWidth: 3))
                    Text(useCenterCrop
                         ? "抓取（中心裁切）"
                         : "抓取的人脸")
                        .font(.caption.weight(.semibold))
                }
                Text("对照")
                    .font(.caption.weight(.bold))
                    .foregroundColor(.secondary)
                    .padding(.top, 38)
                VStack(spacing: 5) {
                    if let candidate = selectedCandidate,
                       !(candidate.photo ?? "").isEmpty {
                        SavedActorPhotoView(
                            candidate: candidate, size: 92)
                            .overlay(Circle().stroke(
                                Color.secondary.opacity(0.35)))
                        Text(candidate.display)
                            .font(.caption.weight(.semibold))
                            .lineLimit(1)
                    } else {
                        Circle()
                            .fill(Color.secondary.opacity(0.12))
                            .frame(width: 92, height: 92)
                            .overlay(
                                Image(systemName: "person.crop.circle")
                                    .font(.system(size: 34, weight: .semibold))
                                    .foregroundColor(.secondary))
                        Text("点下方照片选择")
                            .font(.caption)
                            .foregroundColor(.secondary)
                    }
                }
                Spacer(minLength: 0)
            }
            if savedPhotoTotal == 0 {
                Text("还没有已保存照片的演员，先新建演员或给演员保存照片后，这里就能对照。")
                    .font(.footnote)
                    .foregroundColor(.secondary)
            } else {
                TextField(
                    "搜索已保存照片的演员（共 \(savedPhotoTotal) 位）",
                    text: $compareSearch)
                    .padding(12)
                    .background(
                        Color.secondary.opacity(0.12),
                        in: RoundedRectangle(cornerRadius: 10))
                    .submitLabel(.search)
                    .focused($compareFocused)
                if savedPhotoCandidates.isEmpty {
                    Text("没有符合的已保存照片演员")
                        .font(.footnote)
                        .foregroundColor(.secondary)
                        .frame(maxWidth: .infinity, minHeight: 44)
                } else {
                    LazyVGrid(
                        columns: [GridItem(
                            .adaptive(minimum: 68),
                            spacing: 12)],
                        spacing: 14) {
                        ForEach(savedPhotoCandidates) { candidate in
                            let isSelected =
                                mode == "existing"
                                && selectedActor == candidate.name
                            Button {
                                mode = "existing"
                                selectedActor = candidate.name
                                addToCast = !currentActors
                                    .contains(candidate.name)
                                // Bring the pick to the top
                                // of the update list below.
                                search = candidate.display
                                compareFocused = false
                            } label: {
                                VStack(spacing: 5) {
                                    SavedActorPhotoView(
                                        candidate: candidate,
                                        size: 64)
                                        .overlay(Circle().stroke(
                                            isSelected
                                                ? Color(
                                                    red: 0.96,
                                                    green: 0.71,
                                                    blue: 0.01)
                                                : Color.secondary
                                                    .opacity(0.30),
                                            lineWidth: isSelected
                                                ? 3 : 1))
                                        .overlay(
                                            alignment: .topTrailing) {
                                            if currentActors.contains(
                                                candidate.name) {
                                                Text("本片")
                                                    .font(.caption2
                                                        .weight(.bold))
                                                    .foregroundColor(
                                                        .black)
                                                    .padding(
                                                        .horizontal, 5)
                                                    .padding(
                                                        .vertical, 1)
                                                    .background(
                                                        Color(
                                                            red: 0.96,
                                                            green: 0.71,
                                                            blue: 0.01),
                                                        in: Capsule())
                                                    .offset(x: 6, y: -4)
                                            }
                                        }
                                    Text(candidate.display)
                                        .font(.caption)
                                        .foregroundColor(
                                            isSelected
                                                ? .primary
                                                : .secondary)
                                        .lineLimit(1)
                                }
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel(
                                "对照并选择\(candidate.display)的已保存照片")
                        }
                    }
                    if savedPhotoCandidates.count >= 60,
                       compareSearch.isEmpty {
                        Text("只显示前 60 位（本片演员优先），其余用上方搜索找。")
                            .font(.caption)
                            .foregroundColor(.secondary)
                    }
                }
            }
        }
        .padding(12)
        .background(Color.secondary.opacity(0.08),
                    in: RoundedRectangle(cornerRadius: 14))
    }

    private var modePicker: some View {
        Picker("绑定方式", selection: $mode) {
            Text("新建演员").tag("new")
            Text("更新已有演员照片").tag("existing")
        }
        .pickerStyle(.segmented)
        .accessibilityLabel("绑定方式")
    }

    @ViewBuilder
    private var newActorForm: some View {
        VStack(alignment: .leading, spacing: 10) {
            TextField("新演员名字", text: $newName)
                .padding(12)
                .background(Color.secondary.opacity(0.12),
                            in: RoundedRectangle(cornerRadius: 10))
                .submitLabel(.done)
                .focused($nameFocused)
                .onChange(of: newName) { _, value in
                    if value.count > 80 {
                        newName = String(value.prefix(80))
                    }
                }
            if newNameExists {
                Text("已有同名演员，请切到“更新已有演员照片”。")
                    .font(.footnote)
                    .foregroundColor(.red)
            }
            Picker("地区", selection: $region) {
                Text("亚洲").tag("asia")
                Text("欧美").tag("west")
            }
            .pickerStyle(.segmented)
            Text("新建后会把该演员加入当前影片参演名单，并用这张裁切图作头像。")
                .font(.footnote)
                .foregroundColor(.secondary)
        }
    }

    @ViewBuilder
    private var existingActorForm: some View {
        VStack(alignment: .leading, spacing: 10) {
            TextField("搜索已有演员", text: $search)
                .padding(12)
                .background(Color.secondary.opacity(0.12),
                            in: RoundedRectangle(cornerRadius: 10))
                .submitLabel(.search)
                .focused($searchFocused)
            ScrollView {
                LazyVStack(spacing: 0) {
                    ForEach(filteredCandidates) { candidate in
                        Button {
                            selectedActor = candidate.name
                            addToCast = !currentActors
                                .contains(candidate.name)
                        } label: {
                            HStack(spacing: 10) {
                                SavedActorPhotoView(
                                    candidate: candidate, size: 36)
                                VStack(alignment: .leading,
                                       spacing: 2) {
                                    Text(candidate.display)
                                        .foregroundColor(.primary)
                                        .lineLimit(1)
                                    Text(currentActors.contains(
                                            candidate.name)
                                         ? "当前影片演员 · \(candidate.count) 部"
                                         : "\(candidate.region == "west" ? "欧美" : "亚洲") · \(candidate.count) 部")
                                        .font(.caption)
                                        .foregroundColor(.secondary)
                                }
                                Spacer()
                                if selectedActor == candidate.name {
                                    Image(systemName: "checkmark")
                                        .font(.body.weight(.semibold))
                                        .foregroundColor(Color(
                                            red: 0.96,
                                            green: 0.71,
                                            blue: 0.01))
                                }
                            }
                            .padding(.horizontal, 12)
                            .frame(minHeight: 52)
                            .contentShape(Rectangle())
                            .background(
                                selectedActor == candidate.name
                                    ? Color.secondary.opacity(0.14)
                                    : Color.clear)
                        }
                        .buttonStyle(.plain)
                        Divider().padding(.leading, 58)
                    }
                    if filteredCandidates.isEmpty {
                        Text("没有符合的演员")
                            .foregroundColor(.secondary)
                            .frame(maxWidth: .infinity,
                                   minHeight: 52)
                    }
                }
            }
            .frame(height: 208)
            .background(Color.secondary.opacity(0.08),
                        in: RoundedRectangle(cornerRadius: 12))
            if !selectedActor.isEmpty {
                if currentActors.contains(selectedActor) {
                    Label("已在当前影片参演名单中",
                          systemImage: "checkmark.circle")
                        .font(.footnote)
                        .foregroundColor(.secondary)
                } else {
                    Toggle("同时加入当前影片参演名单",
                           isOn: $addToCast)
                }
            }
        }
    }

    private var saveButton: some View {
        Button {
            guard let crop = selectedCrop else { return }
            nameFocused = false
            searchFocused = false
            compareFocused = false
            if mode == "new" {
                onSave(trimmedName, region, true, true, crop)
            } else if let candidate = selectedCandidate {
                onSave(candidate.name, candidate.region,
                       false,
                       addToCast
                           && !currentActors.contains(
                               candidate.name),
                       crop)
            }
        } label: {
            HStack {
                if saving { ProgressView() }
                Text(saving
                     ? "保存中…"
                     : mode == "new"
                        ? "新建演员并保存照片"
                        : "更新演员照片")
                    .font(.headline)
            }
            .frame(maxWidth: .infinity, minHeight: 50)
        }
        .buttonStyle(.borderedProminent)
        .disabled(!canSave)
    }
}

/// One saved actor photo as a round avatar (build 73
/// manual comparison): persistent image cache first,
/// on-demand fetch on a miss, initials disc when the
/// actor has no photo or the fetch fails. Display
/// only -- the image is never analysed or compared
/// by the app.
struct SavedActorPhotoView: View {
    let candidate: FaceActorCandidate
    let size: CGFloat
    @State private var image: UIImage? = nil

    var body: some View {
        Group {
            if let image {
                Image(uiImage: image)
                    .resizable()
                    .scaledToFill()
            } else {
                Text(initials)
                    .font(.caption.weight(.bold))
                    .foregroundColor(.white)
                    .frame(maxWidth: .infinity,
                           maxHeight: .infinity)
                    .background(avatarColor)
            }
        }
        .frame(width: size, height: size)
        .clipShape(Circle())
        .task(id: candidate.photo ?? "") {
            await load()
        }
    }

    private func load() async {
        image = nil
        guard let photo = candidate.photo,
              !photo.isEmpty else { return }
        if let file = PersistentImageCache
                .cachedPhotoFileURL(file: photo),
           let cached = UIImage(contentsOfFile: file.path) {
            image = cached
            return
        }
        if let url = await PersistentImageCache.shared
                .ensurePhotoCached(file: photo),
           !Task.isCancelled,
           let fetched = UIImage(contentsOfFile: url.path) {
            image = fetched
        }
    }

    private var initials: String {
        let base = candidate.display
            .components(separatedBy: CharacterSet(
                charactersIn: "（(")).first
            ?? candidate.display
        let trimmed = base.trimmingCharacters(
            in: .whitespaces)
        if trimmed.unicodeScalars.contains(where: {
            (0x3040...0x30FF).contains($0.value)
                || (0x4E00...0x9FFF).contains($0.value)
                || (0xAC00...0xD7AF).contains($0.value)
        }) {
            return String(trimmed.prefix(2))
        }
        return trimmed.split(separator: " ").prefix(2)
            .compactMap { $0.first }
            .map { String($0).uppercased() }.joined()
    }

    private var avatarColor: Color {
        var hash = 0
        for unit in candidate.name.utf16 {
            hash = (hash * 31 + Int(unit)) % 360
        }
        return Color(hue: Double(hash) / 360,
                     saturation: 0.45, brightness: 0.55)
    }
}
