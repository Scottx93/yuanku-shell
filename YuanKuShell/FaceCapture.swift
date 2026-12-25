import SwiftUI
import UIKit
import Vision

/// Build 70 pause-frame face capture (Scott 2026-12-25):
/// detection and cropping only. This deliberately does not
/// identify a person or compare faces: the user manually
/// chooses “新建演员” or an existing actor before anything
/// is written back to the library.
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
/// in it, sharpest first. Frames with no face are kept
/// so the user can still switch to them manually.
struct FaceFrameCandidate: Identifiable {
    let id: Int
    let offset: Double
    let time: Double
    let image: UIImage
    let faces: [DetectedFaceCrop]
    var bestSharpness: Double {
        faces.map(\.sharpness).max() ?? 0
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
            let request = VNDetectFaceRectanglesRequest()
            let handler = VNImageRequestHandler(
                cgImage: cgImage, orientation: .up,
                options: [:])
            try handler.perform([request])
            // Score every face for sharpness and return
            // sharpest first (build 72 auto-clearest);
            // area only breaks near-ties in ordering.
            let scored = (request.results ?? []).map {
                observation -> (box: CGRect, score: Double,
                                area: CGFloat) in
                let visionBox = observation.boundingBox
                let box = CGRect(
                    x: visionBox.minX,
                    y: 1 - visionBox.maxY,
                    width: visionBox.width,
                    height: visionBox.height)
                return (box,
                        sharpness(cgImage: cgImage, box: box),
                        visionBox.width * visionBox.height)
            }.sorted {
                if abs($0.score - $1.score)
                    > max($0.score, $1.score) * 0.02 {
                    return $0.score > $1.score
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
                    sharpness: entry.score,
                    frameOffset: frameOffset)
            }
        }.value
    }

    /// Sharpness of one face region: Laplacian variance
    /// over the face box normalised to 128x128 grey.
    /// Normalising the size makes frames comparable --
    /// a larger, detailed face keeps its detail when
    /// shrunk, a small or motion-blurred face stays
    /// smooth when stretched, so it scores lower.
    /// Near-black / blown-out regions are discounted.
    /// This measures image quality only; no feature
    /// vector is stored or compared between people.
    private static func sharpness(
        cgImage: CGImage, box: CGRect) -> Double {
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
        else { return 0 }
        let side = 128
        var pixels = [UInt8](repeating: 0,
                             count: side * side)
        guard let context = CGContext(
            data: &pixels, width: side, height: side,
            bitsPerComponent: 8, bytesPerRow: side,
            space: CGColorSpaceCreateDeviceGray(),
            bitmapInfo: CGImageAlphaInfo.none.rawValue)
        else { return 0 }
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
        guard count > 0 else { return 0 }
        let mean = sum / count
        var variance = max(0, sumSq / count - mean * mean)
        let meanLuma = lumaSum / count
        if meanLuma < 12 || meanLuma > 243 {
            variance *= 0.25
        }
        return variance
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
    /// offset-ascending; the sharpest face overall is
    /// pre-selected (build 72), switching is manual.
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
    @State private var selectedActor = ""
    @State private var addToCast = true
    @FocusState private var nameFocused: Bool
    @FocusState private var searchFocused: Bool

    /// Frame holding the sharpest face overall.
    private var bestFrame: FaceFrameCandidate? {
        frames.filter { !$0.faces.isEmpty }
            .max { $0.bestSharpness < $1.bestSharpness }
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
    private var globalBestSharpness: Double {
        frames.map(\.bestSharpness).max() ?? 0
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
                            Text("正在暂停点附近取多帧，自动选最清晰的人脸…")
                                .foregroundColor(.secondary)
                        }
                        .frame(maxWidth: .infinity,
                               minHeight: 180)
                    } else if let frame {
                        if let best = bestFrame {
                            Label(
                                best.id == currentFrame?.id
                                    ? "已自动选最清晰帧（\(best.offsetLabel)）"
                                    : "最清晰帧在\(best.offsetLabel)，当前为手动选择的帧",
                                systemImage: "sparkles")
                                .font(.footnote.weight(.semibold))
                                .foregroundColor(.secondary)
                        }
                        framePreview(frame)
                        frameChoices
                        faceChoices
                        if let crop = selectedCrop {
                            cropPreview(crop)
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
                        Text("只检测人脸位置、按清晰度选帧并裁切，不做身份识别；保存前由你手动选择演员。")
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
    /// manually; the auto-picked sharpest frame is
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
                                                Text("最清晰")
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
                                "候选帧\(candidate.offsetLabel)\(isBest ? "，最清晰" : "")")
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
                     ? "检测到 1 张人脸（已按清晰度排序）"
                     : "检测到 \(faces.count) 张人脸，点框选择（已按清晰度排序）")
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
                                    if globalBestSharpness > 0 {
                                        Text("清晰 \(Int((face.sharpness / globalBestSharpness * 100).rounded()))")
                                            .font(.caption2)
                                            .foregroundColor(.secondary)
                                    }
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
            }
            Spacer(minLength: 0)
        }
        .padding(12)
        .background(Color.secondary.opacity(0.10),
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
                                Text(String(
                                    candidate.display.prefix(1)))
                                    .font(.caption.weight(.bold))
                                    .foregroundColor(.white)
                                    .frame(width: 36, height: 36)
                                    .background(
                                        Color.secondary.opacity(0.55),
                                        in: Circle())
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
