import SwiftUI
import AppKit

let forest = Color(red: 0.13, green: 0.40, blue: 0.32)
let mint = Color(red: 0.43, green: 0.95, blue: 0.71)
let amber = Color(red: 1, green: 0.77, blue: 0.36)

@main
struct BookleafApp: App {
    @StateObject private var library = Library()
    var body: some Scene {
        Window("Bookleaf", id: "book") {
            ContentView().environmentObject(library)
                .frame(minWidth: 820, minHeight: 550)
        }
        .defaultSize(width: 1120, height: 740)
        .commands {
            CommandGroup(after: .newItem) {
                Button("Open Book Photos…") { library.choose() }.keyboardShortcut("o").disabled(library.busy != nil)
                Button("Export PDF…") { library.export() }.keyboardShortcut("e").disabled(library.busy != nil || library.shots.isEmpty)
            }
            CommandMenu("Navigate") {
                Button("Previous Photo") { library.select(-1) }.keyboardShortcut("[")
                Button("Next Photo") { library.select(1) }.keyboardShortcut("]")
            }
        }
    }
}

struct ContentView: View {
    @EnvironmentObject var library: Library
    @State private var hovering = false
    var body: some View {
        ZStack {
            if library.shots.isEmpty {
                VStack(spacing: 17) {
                    Image(nsImage: NSApplication.shared.applicationIconImage)
                        .resizable().frame(width: 106, height: 106)
                    Text("A PDF From Your Book Photos")
                        .font(.system(size: 34, weight: .medium, design: .serif))
                    Text("Choose a folder or drop photos here. The oldest photo becomes\nthe cover. Each spread becomes a left page and a right page.")
                        .multilineTextAlignment(.center).foregroundStyle(.secondary).lineSpacing(3)
                    Button("Choose Book Photos…") { library.choose() }
                        .buttonStyle(.borderedProminent).controlSize(.large).tint(forest).padding(.top, 6)
                }.frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                HSplitView {
                    VStack(alignment: .leading, spacing: 0) {
                        VStack(alignment: .leading, spacing: 5) {
                            Text(library.title).font(.system(size: 19, weight: .semibold, design: .serif)).lineLimit(2)
                            Text("\(library.shots.count) photos · \(library.count) PDF pages")
                                .font(.callout).foregroundStyle(.secondary)
                        }.padding(16)
                        Divider()
                        List(selection: $library.selected) {
                            ForEach(Array(library.shots.enumerated()), id: \.element.id) { i, shot in
                                HStack(spacing: 9) {
                                    Image(decorative: shot.thumbnail, scale: 1)
                                        .resizable().scaledToFill().frame(width: 46, height: 44).clipped().cornerRadius(4)
                                    VStack(alignment: .leading, spacing: 3) {
                                        Text(i == 0 ? "Cover" : "Spread \(i)").fontWeight(.medium)
                                        Text(shot.id.lastPathComponent).font(.caption).lineLimit(1).truncationMode(.middle)
                                            .foregroundStyle(.secondary)
                                    }
                                    Spacer(minLength: 2)
                                    if shot.needsReview || shot.checkOrientation {
                                        Image(systemName: "viewfinder").foregroundStyle(.secondary)
                                            .help(shot.checkOrientation ? "Check the photo’s reading direction." : "Check the page edges.")
                                    }
                                }.padding(.vertical, 3).tag(shot.id)
                            }
                        }.listStyle(.sidebar)
                    }.frame(minWidth: 180, idealWidth: 226, maxWidth: 320)
                    if let i = library.index {
                        Editor(shot: $library.shots[i], photoIndex: i).id(library.shots[i].turn).id(library.shots[i].id)
                    } else {
                        Text("Select a photo to review its pages.").frame(maxWidth: .infinity, maxHeight: .infinity)
                    }
                }
            }
            if hovering {
                RoundedRectangle(cornerRadius: 12).strokeBorder(forest, style: StrokeStyle(lineWidth: 4, dash: [9,6]))
                    .padding(8).allowsHitTesting(false)
            }
            if let busy = library.busy {
                Color.black.opacity(0.20).ignoresSafeArea()
                VStack(spacing: 14) {
                    Text(busy).font(.title3.bold())
                    ProgressView(value: library.fraction)
                    Text(library.detail).lineLimit(2).font(.callout).foregroundStyle(.secondary)
                    Button("Cancel") { library.cancel() }
                }.padding(25).frame(width: 355).background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14))
            }
        }
        .onDrop(of: ["public.file-url"], isTargeted: $hovering) { providers in
            guard library.busy == nil else { return false }
            Task { @MainActor in
                var urls: [URL] = []
                for provider in providers {
                    let item: NSSecureCoding? = try? await provider.loadItem(forTypeIdentifier: "public.file-url", options: nil)
                    if let url = item as? URL { urls.append(url) }
                    else if let bytes = item as? Data, let url = URL(dataRepresentation: bytes, relativeTo: nil) { urls.append(url) }
                }
                library.load(urls)
            }
            return true
        }
        .toolbar {
            if !library.shots.isEmpty {
                Button { library.choose() } label: { Label("Open Photos", systemImage: "folder") }.disabled(library.busy != nil)
                Button { library.export() } label: { Label("Export PDF", systemImage: "square.and.arrow.up") }
                    .labelStyle(.titleAndIcon).disabled(library.busy != nil)
            }
        }
        .alert("Bookleaf", isPresented: Binding(get: { library.error != nil }, set: { if !$0 { library.error = nil } })) {
            Button("OK") { library.error = nil }
        } message: { Text(library.error ?? "") }
        .alert("PDF Saved", isPresented: Binding(get: { library.saved != nil }, set: { if !$0 { library.saved = nil } })) {
            if let url = library.saved {
                Button("Open PDF") { NSWorkspace.shared.open(url) }
                Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([url]) }
            }
            Button("Done", role: .cancel) {}
        } message: { Text(library.saved?.lastPathComponent ?? "") }
    }
}

private struct PreviewKey: Equatable {
    var page: Int
    var corners: Quad
    var finish: Finish
    var sharpen: Bool
    var cleaned: Bool
}

struct Editor: View {
    @EnvironmentObject var library: Library
    @Binding var shot: Shot
    let photoIndex: Int
    @State private var clean = false
    @State private var side = 0
    @State private var source: CGImage?
    @State private var preview: CGImage?
    @State private var failure: String?

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                VStack(alignment: .leading, spacing: 4) {
                    Text(photoIndex == 0 ? "Cover" : "Spread \(photoIndex)")
                        .font(.system(size: 24, weight: .medium, design: .serif))
                    Text(photoIndex == 0 ? "PDF page 1" : "PDF pages \(photoIndex*2)–\(photoIndex*2+1)")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                Picker("View", selection: $clean) {
                    Text("Crop").tag(false)
                    Text("Page Preview").tag(true)
                }.pickerStyle(.segmented).labelsHidden().frame(width: 180)
            }.padding(.horizontal,20).padding(.vertical,12)
            Divider()
            ZStack {
                Color(red: 0.13, green: 0.15, blue: 0.15)
                if let failure {
                    Text(failure).foregroundStyle(.white).padding()
                } else if clean, let preview {
                    Image(decorative: preview, scale: 1).resizable().scaledToFit().padding(20)
                } else if !clean, let source {
                    CropCanvas(image: source, quads: $shot.corners).padding(20)
                } else { ProgressView().controlSize(.small).colorScheme(.dark) }
            }.frame(maxWidth: .infinity, maxHeight: .infinity)
            Divider()
            HStack {
                ControlGroup {
                    Button { library.rotate(by: -1) } label: { Label("Rotate Left", systemImage: "rotate.left") }
                        .help("Rotate left and detect the page corners again")
                    Button { library.rotate(by: 1) } label: { Label("Rotate Right", systemImage: "rotate.right") }
                        .help("Rotate right and detect the page corners again")
                }.labelStyle(.iconOnly).fixedSize()
                if clean && shot.corners.count == 2 {
                    Picker("Page", selection: $side) { Text("Left").tag(0); Text("Right").tag(1) }
                        .pickerStyle(.segmented).labelsHidden().frame(width: 110)
                } else if !clean {
                    Button("Reset Corners") { shot.corners = shot.resetCrop }.disabled(shot.corners == shot.resetCrop)
                }
                Spacer()
                Picker("Finish", selection: $shot.finish) {
                    ForEach(Finish.allCases) { Text($0.rawValue).tag($0) }
                }.fixedSize()
            }.padding(.horizontal, 18).padding(.vertical,10)
            Divider()
            HStack {
                Toggle("Sharpen", isOn: $shot.sharpen)
                    .toggleStyle(.checkbox)
                    .help("Sharpen details in this photo’s page preview and PDF pages")
                Spacer()
                if shot.corners.count == 2 {
                    Button("Apply to All Spreads") { library.applySharpeningToSpreads(shot.sharpen) }
                        .disabled(!library.shots.dropFirst().contains { $0.sharpen != shot.sharpen })
                        .accessibilityLabel("Apply Sharpening to All Spreads")
                        .help("Copy this spread’s sharpening setting to every spread")
                }
            }.padding(.horizontal,18).padding(.vertical,7)
            Divider()
            if shot.corners.count == 2 {
                HStack {
                    Toggle("Include Rounded Tops and Bottoms", isOn: Binding(
                        get: { shot.includesRoundedEdges }, set: { shot.setRoundedEdges($0) }))
                        .toggleStyle(.checkbox)
                    Spacer()
                    Button("Apply to All Spreads") { library.applyRoundedEdgesToBook(shot.includesRoundedEdges) }
                        .disabled(!library.shots.dropFirst().contains { $0.includesRoundedEdges != shot.includesRoundedEdges })
                }.padding(.horizontal,18).padding(.vertical,7)
                Divider()
            }
            HStack(spacing: 6) {
                Image(systemName: clean ? "doc" : "viewfinder")
                Text(shot.checkOrientation ? "Check the reading direction. Use the rotation arrows if needed." : (clean ? "Preview of the exported page" : "Drag the corner handles to fit the page edges."))
                Spacer()
                Text(shot.info.dateSource).help(shot.info.date.formatted(date: .long, time: .standard))
            }.font(.caption).foregroundStyle(.secondary).padding(.horizontal, 18).padding(.vertical,8)
        }
        .task {
            do {
                let url = shot.id, turn = shot.turn
                let image = try await Task.detached { try Photos.image(url, limit: 1600, turn: turn) }.value
                try Task.checkCancellation()
                source = image
            } catch is CancellationError {} catch { failure = error.localizedDescription }
        }
        .task(id: PreviewKey(page: side, corners: shot.corners[min(side, shot.corners.count - 1)], finish: shot.finish, sharpen: shot.sharpen, cleaned: clean && source != nil)) {
            preview = nil
            guard clean, let source else { return }
            failure = nil
            let quad = shot.corners[min(side, shot.corners.count - 1)], finish = shot.finish
            let sharpen = shot.sharpen
            let worker = Task.detached { try Processor.render(source, quad: quad, finish: finish, sharpen: sharpen) }
            do {
                let image = try await withTaskCancellationHandler(operation: { try await worker.value }, onCancel: { worker.cancel() })
                try Task.checkCancellation()
                preview = image
            } catch is CancellationError {} catch { failure = error.localizedDescription }
        }
    }
}

struct CropCanvas: View {
    let image: CGImage
    @Binding var quads: [Quad]
    var body: some View {
        GeometryReader { proxy in
            let factor = min(proxy.size.width / CGFloat(image.width), proxy.size.height / CGFloat(image.height))
            let size = CGSize(width: CGFloat(image.width)*factor, height: CGFloat(image.height)*factor)
            ZStack(alignment: .topLeading) {
                Image(decorative: image, scale: 1).resizable().frame(width: size.width, height: size.height)
                ForEach(quads.indices, id: \.self) { page in
                    let q = quads[page], color = page == 0 ? mint : amber
                    let pts = q.points.map { CGPoint(x: $0.x*size.width, y: $0.y*size.height) }
                    let path = Path { p in
                        p.move(to: pts[0]); for pt in pts.dropFirst() { p.addLine(to: pt) }; p.closeSubpath()
                    }
                    path.fill(color.opacity(0.09)).allowsHitTesting(false)
                    path.stroke(color, lineWidth: 2).allowsHitTesting(false)
                    if quads.count == 2 {
                        Text(page == 0 ? "Left" : "Right").font(.caption.bold())
                            .foregroundStyle(.black).padding(.horizontal, 7).padding(.vertical, 3)
                            .background(color, in: Capsule()).position(x: (pts[0].x+pts[1].x)/2, y: (pts[0].y+pts[1].y)/2 + 15)
                            .allowsHitTesting(false)
                    }
                    ForEach(0..<4, id: \.self) { corner in
                        let inner = quads.count == 2 && (page == 0 ? [1,2].contains(corner) : [0,3].contains(corner))
                        if !inner || page == 1 {
                            let point = pts[corner]
                            Circle().fill(inner ? Color.white : color)
                                .overlay(Circle().stroke(.black.opacity(0.7), lineWidth: 1.5))
                                .frame(width: inner ? 15 : 13, height: inner ? 15 : 13)
                                .frame(width: 28, height: 28).contentShape(Rectangle())
                                .position(x: point.x, y: point.y)
                                .gesture(DragGesture(minimumDistance: 0, coordinateSpace: .named("crop")).onChanged { drag in
                                    let target = CGPoint(x: max(0,min(1,drag.location.x/size.width)),
                                                         y: max(0,min(1,drag.location.y/size.height)))
                                    quads = Quad.movingCorner(in: quads, page: page, corner: corner, to: target)
                                })
                                .accessibilityLabel(inner ? (corner == 0 ? "Top of spine" : "Bottom of spine") : "Page \(page+1), corner \(corner+1)")
                        }
                    }
                }
            }.frame(width: size.width, height: size.height).coordinateSpace(name: "crop")
                .position(x: proxy.size.width/2, y: proxy.size.height/2)
        }
    }
}
