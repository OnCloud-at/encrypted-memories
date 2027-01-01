import CoreImage
import MediaDecodingCore
import PhotosCore
import SwiftUI
import os

struct IntroductionPhotos {
    private static let decodeQueue = DispatchQueue(label: "at.oncloud.introduction-photos", qos: .userInitiated)
    var tiles: [String: CGImage] = [:]
    var ground: CGImage?

    static func load(
        _ names: [String], ambient: String? = nil, pixels: Int,
        read: @escaping @Sendable (String) -> Data? = { IntroductionPhotos.photoData($0) }
    ) async -> Self {
        let cancelled = OSAllocatedUnfairLock(initialState: false)
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                decodeQueue.async {
                    var photos = Self()
                    var background: CGImage?
                    for name in names where photos.tiles[name] == nil {
                        guard !cancelled.withLock({ $0 }) else {
                            continuation.resume(returning: Self())
                            return
                        }
                        guard let data = read(name) else { continue }
                        photos.tiles[name] = thumbnail(data, pixels: pixels)
                        if name == ambient, !cancelled.withLock({ $0 }) {
                            background = thumbnail(data, pixels: 64)
                        }
                    }
                    if !cancelled.withLock({ $0 }), let ambient,
                        let image = background ?? read(ambient).flatMap({ thumbnail($0, pixels: 64) })
                    {
                        let input = CIImage(cgImage: image)
                        let soft = input.clampedToExtent().applyingGaussianBlur(sigma: 9).cropped(to: input.extent)
                        photos.ground = CIContext(options: [.useSoftwareRenderer: true])
                            .createCGImage(soft, from: soft.extent)
                    }
                    continuation.resume(returning: photos)
                }
            }
        } onCancel: {
            cancelled.withLock { $0 = true }
        }
    }

    static func photoData(_ name: String) -> Data? {
        guard let url = Bundle.main.url(forResource: name, withExtension: "heic", subdirectory: "IntroductionPhotos")
        else { return nil }
        return try? Data(contentsOf: url)
    }

    private static func thumbnail(_ data: Data, pixels: Int) -> CGImage? {
        ThumbnailImageDecoder.downsample(data, maxPixelSize: CGFloat(pixels))?.image
    }
}

struct IntroductionPhotoTile: View {
    let image: CGImage?

    var body: some View {
        Rectangle().fill(.quaternary).overlay {
            if let image { Image(decorative: image, scale: 1).resizable().scaledToFill() }
        }
        .clipped()
    }
}

struct IntroductionScene {
    struct Caption {
        let title: String
        var detail: String? = nil
        var symbol = ""
    }

    struct Item {
        let photo: String
        let group: Int
    }

    enum Arrangement {
        case scattered, grid
        case covers([Caption])
        case sidebar([Caption])
        case piles([Caption])
        case pairs([Caption], merged: Set<Int>)
    }

    let items: [Item]
    let steps: [Arrangement]
    let ambient: String
    var controls: [Caption] = []
}

struct IntroductionStage: View {
    private struct Placement {
        var frame: CGRect
        var angle = 0.0
        var radius: CGFloat = 10
        var opacity = 1.0
        var depth = 0.0
    }

    let scene: IntroductionScene
    let selected: Bool
    var showsBackupMarks = false
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.scenePhase) private var phase
    @Environment(\.appearsActive) private var windowActive
    @State private var photos = IntroductionPhotos()
    @State private var step = 0

    private static let sidebarAlbumRowHeight: CGFloat = 32

    private var active: Bool { selected && phase == .active && windowActive }
    private var shown: Int { reduceMotion ? scene.steps.count - 1 : step }

    var body: some View {
        GeometryReader { proxy in
            let size = proxy.size
            let arrangement = scene.steps[shown]
            ZStack(alignment: .topLeading) {
                IntroductionPhotoTile(image: photos.ground)
                    .overlay { Rectangle().fill(.background.opacity(0.13)) }
                captions(arrangement, in: size)
                    .animation(reduceMotion ? nil : .easeInOut(duration: 0.4).delay(0.35), value: shown)
                ForEach(scene.items.indices, id: \.self) { index in
                    let item = scene.items[index]
                    let group = scene.items.indices.filter { scene.items[$0].group == item.group }
                    let place = placement(arrangement, at: index, rank: group.firstIndex(of: index) ?? 0, in: size)
                    IntroductionPhotoTile(image: photos.tiles[item.photo])
                        .overlay(alignment: .bottomTrailing) {
                            if showsBackupMarks {
                                Image(systemName: "checkmark.circle.fill")
                                    .symbolRenderingMode(.palette)
                                    .foregroundStyle(.white, .green)
                                    .padding(4)
                                    .transition(.scale.combined(with: .opacity))
                            }
                        }
                        .animation(
                            reduceMotion ? nil : .easeInOut(duration: 0.2).delay(Double(index) * 0.04),
                            value: showsBackupMarks
                        )
                        .frame(width: place.frame.width, height: place.frame.height)
                        .clipShape(.rect(cornerRadius: place.radius))
                        .shadow(color: .black.opacity(0.22), radius: 5, y: 3)
                        .rotationEffect(.degrees(place.angle))
                        .opacity(place.opacity)
                        .position(x: place.frame.midX, y: place.frame.midY)
                        .zIndex(place.depth)
                        .animation(
                            reduceMotion ? nil : .spring(duration: 0.85, bounce: 0.18).delay(Double(index % 9) * 0.03),
                            value: shown)
                }
            }
        }
        .clipShape(.rect(cornerRadius: 22))
        .accessibilityHidden(true)
        .allowsHitTesting(false)
        .task(id: selected) {
            guard selected else {
                photos = IntroductionPhotos()
                return
            }
            let loaded = await IntroductionPhotos.load(scene.items.map(\.photo), ambient: scene.ambient, pixels: 640)
            if !Task.isCancelled { photos = loaded }
        }
        .task(id: active && !reduceMotion && !photos.tiles.isEmpty) {
            guard active, !reduceMotion, !photos.tiles.isEmpty else { return }
            for next in scene.steps.indices.dropFirst() where next > step {
                do { try await Task.sleep(for: .seconds(next == 1 ? 0.9 : 1.5)) } catch { return }
                guard !Task.isCancelled else { return }
                step = next
            }
        }
    }

    private func placement(
        _ arrangement: IntroductionScene.Arrangement, at index: Int, rank: Int, in size: CGSize
    ) -> Placement {
        let group = scene.items[index].group
        switch arrangement {
        case .scattered, .grid:
            let scattered: Bool
            if case .scattered = arrangement { scattered = true } else { scattered = false }
            let columns = size.width > size.height ? 6 : (scattered ? 4 : 3)
            let rows = (scene.items.count + columns - 1) / columns
            let cell = CGSize(width: size.width / CGFloat(columns), height: size.height / CGFloat(rows))
            let wave = scattered ? Double((index * 37) % 17) / 17 - 0.5 : 0
            let side = min(cell.width, cell.height) * (scattered ? 1.22 : 0.96)
            return Placement(
                frame: square(
                    side, x: (CGFloat(index % columns) + 0.5) * cell.width + wave * 26,
                    y: (CGFloat(index / columns) + 0.5) * cell.height - wave * 18),
                angle: wave * 22, depth: scattered ? Double(index % 7) : 0)
        case .covers(let titles):
            let (columns, rows, side, top) = coverLayout(titles.count, in: size)
            let slot = group % (columns * rows)
            return Placement(
                frame: coverFrame(slot, columns: columns, side: side, top: top, width: size.width),
                radius: 13, opacity: rank == 0 && slot == group ? 1 : 0, depth: Double(12 - rank))
        case .sidebar(let titles):
            if rank == 0 {
                return Placement(
                    frame: square(23, x: 41, y: 40 + (CGFloat(group) + 0.5) * Self.sidebarAlbumRowHeight),
                    radius: 5, depth: 2)
            }
            let columns = 4
            let rows = max(1, (scene.items.count - titles.count + columns - 1) / columns)
            let side = min((size.width - 188) / CGFloat(columns), (size.height - 16) / CGFloat(rows))
            let index = index - Set(scene.items.prefix(index).map(\.group)).count
            return Placement(
                frame: square(
                    side - 4, x: 174 + (CGFloat(index % columns) + 0.5) * side,
                    y: 12 + (CGFloat(index / columns) + 0.5) * side),
                radius: 5, depth: 1)
        case .piles(let titles):
            guard titles.indices.contains(group) else {
                return Placement(frame: square(60, x: size.width / 2, y: size.height / 2), opacity: 0)
            }
            let frame = groupFrame(group, count: titles.count, pairs: false, in: size)
            let turns = [0.0, -9, 8, -15, 14]
            let turn = turns[min(rank, turns.count - 1)]
            return Placement(
                frame: frame.offsetBy(dx: turn * 2.8, dy: abs(turn) * 0.4), angle: turn,
                radius: 14, opacity: rank < turns.count ? 1 : 0, depth: Double(20 - rank))
        case .pairs(let titles, let merged):
            let frame = groupFrame(group, count: titles.count, pairs: true, in: size)
            let joins = merged.contains(group)
            let offset = joins ? CGFloat(rank) * 7 : (CGFloat(rank) - 0.5) * (frame.width + 12)
            return Placement(
                frame: frame.offsetBy(dx: offset, dy: 0), angle: joins && rank > 0 ? 7 : 0,
                radius: 13, depth: Double(12 - rank))
        }
    }

    private func square(_ side: CGFloat, x: CGFloat, y: CGFloat) -> CGRect {
        let side = max(0, side)
        return CGRect(x: x - side / 2, y: y - side / 2, width: side, height: side)
    }

    private func coverLayout(_ count: Int, in size: CGSize) -> (Int, Int, CGFloat, CGFloat) {
        let wide = size.width > size.height * 1.3
        let columns = min(wide ? 4 : 2, count)
        let controlsHeight: CGFloat = wide ? 52 : 86
        let room = size.height - (scene.controls.isEmpty ? 0 : controlsHeight) - 38
        let allRows = (count + columns - 1) / columns
        let rows = room / CGFloat(allRows) - 34 < 68 ? 1 : allRows
        let side = max(0, min((size.width - 48) / CGFloat(columns) - 10, room / CGFloat(rows) - 34))
        return (columns, rows, side, 14 + max(0, room - CGFloat(rows) * (side + 34)) / 2)
    }

    private func coverFrame(_ slot: Int, columns: Int, side: CGFloat, top: CGFloat, width: CGFloat) -> CGRect {
        let stride = side + 10
        return square(
            side, x: width / 2 + (CGFloat(slot % columns) - CGFloat(columns - 1) / 2) * stride,
            y: top + side / 2 + CGFloat(slot / columns) * (side + 34))
    }

    private func groupFrame(_ slot: Int, count: Int, pairs: Bool, in size: CGSize) -> CGRect {
        let wide = size.width > size.height * (pairs ? 1.5 : 1.15)
        let split = !wide && count == 3 && slot > 0
        let columns = wide ? count : (split ? 2 : 1)
        let column = wide ? slot : (split ? slot - 1 : 0)
        let rows = wide ? 1 : min(count, 2)
        let row = wide || slot == 0 ? 0 : 1
        let cell = CGSize(width: size.width / CGFloat(columns), height: size.height / CGFloat(rows))
        let side = min(cell.height - 60, pairs ? (cell.width - 38) / 2 : cell.width * 0.64, 190)
        return square(
            side, x: (CGFloat(column) + 0.5) * cell.width,
            y: (CGFloat(row) + 0.5) * cell.height - (pairs ? 12 : 19))
    }

    @ViewBuilder
    private func captions(_ arrangement: IntroductionScene.Arrangement, in size: CGSize) -> some View {
        switch arrangement {
        case .covers(let titles):
            let (columns, rows, side, top) = coverLayout(titles.count, in: size)
            let last = min(titles.count, columns * rows) - 1
            let firstFrame = coverFrame(0, columns: columns, side: side, top: top, width: size.width)
            let bottom = coverFrame(last, columns: columns, side: side, top: top, width: size.width).maxY
            let panelWidth = max(0, size.width - 2 * firstFrame.minX + 24)
            RoundedRectangle(cornerRadius: 19).fill(.background)
                .frame(width: panelWidth, height: bottom - top + 44)
                .position(x: size.width / 2, y: (bottom + top + 20) / 2)
            ForEach(0...last, id: \.self) { slot in
                let frame = coverFrame(slot, columns: columns, side: side, top: top, width: size.width)
                album(titles[slot]).frame(width: frame.width, alignment: .leading)
                    .position(x: frame.midX, y: frame.maxY + 16)
            }
            let controlColumns = columns > 2 ? 4 : 2
            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 6), count: controlColumns), spacing: 6) {
                ForEach(scene.controls.indices, id: \.self) { slot in
                    control(scene.controls[slot]).padding(.horizontal, 7).frame(height: 32)
                        .background(.background, in: .rect(cornerRadius: 10))
                }
            }
            .frame(width: panelWidth).offset(x: (size.width - panelWidth) / 2, y: bottom + 40)
        case .sidebar(let titles):
            HStack(spacing: 0) {
                VStack(alignment: .leading, spacing: 0) {
                    Text(L10n.string("infopanel.albums")).font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(.secondary).padding(.leading, 14).frame(height: 28)
                    ForEach(titles.indices, id: \.self) { slot in
                        album(titles[slot]).padding(.leading, 43).frame(height: Self.sidebarAlbumRowHeight)
                    }
                    Divider().padding(.horizontal, 10)
                    ForEach(scene.controls.indices, id: \.self) { slot in
                        control(scene.controls[slot]).padding(.leading, 14).frame(height: 21)
                    }
                }
                .padding(.bottom, 8)
                .frame(width: 149, alignment: .leading).background(.background)
                Spacer(minLength: 0)
            }
            .frame(height: size.height - 12, alignment: .topLeading)
            .background(.regularMaterial, in: .rect(cornerRadius: 14))
            .clipShape(.rect(cornerRadius: 14)).padding(.horizontal, 12).offset(y: 12)
        case .piles(let titles):
            ForEach(titles.indices, id: \.self) { slot in
                let frame = groupFrame(slot, count: titles.count, pairs: false, in: size)
                pill(
                    titles[slot], symbol: titles[slot].symbol,
                    at: CGPoint(x: frame.midX, y: frame.maxY + 25 + frame.height * 0.12), compact: titles.count > 2)
            }
        case .pairs(let titles, let merged):
            ForEach(titles.indices, id: \.self) { slot in
                let frame = groupFrame(slot, count: titles.count, pairs: true, in: size)
                pill(
                    titles[slot], symbol: merged.contains(slot) ? "checkmark.circle.fill" : titles[slot].symbol,
                    at: CGPoint(x: frame.midX, y: frame.maxY + 23), compact: false)
            }
        case .scattered, .grid:
            EmptyView()
        }
    }

    private func album(_ caption: IntroductionScene.Caption) -> some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(caption.title).font(.system(size: 12, weight: .medium))
            if let detail = caption.detail { Text(detail).font(.system(size: 10)).foregroundStyle(.secondary) }
        }
        .lineLimit(1)
    }

    private func control(_ caption: IntroductionScene.Caption) -> some View {
        Label(caption.title, systemImage: caption.symbol).labelStyle(.titleAndIcon)
            .font(.system(size: 11, weight: .medium)).lineLimit(1).minimumScaleFactor(0.8).frame(
                maxWidth: .infinity, alignment: .leading)
    }

    private func pill(
        _ caption: IntroductionScene.Caption, symbol: String, at position: CGPoint, compact: Bool
    ) -> some View {
        let ink = colorScheme == .dark ? Color.white : .black
        let ground = colorScheme == .dark ? Color.black : .white
        return Label {
            Text(caption.title).foregroundStyle(ink)
        } icon: {
            Image(systemName: symbol).symbolRenderingMode(.monochrome).foregroundStyle(ink)
        }
        .labelStyle(.titleAndIcon)
        .font(.system(size: compact ? 11 : 13, weight: .semibold)).lineLimit(1).fixedSize()
        .padding(.horizontal, 9).padding(.vertical, 6)
        .background(ground.opacity(0.78), in: .capsule)
        .glassEffect(.regular, in: .capsule)
        .position(position).zIndex(40)
    }
}
