import SceneKit
import SwiftUI
import TandemCore
import os

/// What one number in the file stands for. STL doesn't say, and nearly every program means millimetres.
enum ModelUnit: String, CaseIterable, Identifiable {
    case mm, cm, m, inch
    var id: String { rawValue }
    var symbol: String { self == .inch ? "in" : rawValue }
    var title: String { switch self { case .mm: "Millimetres"; case .cm: "Centimetres"; case .m: "Metres"; case .inch: "Inches" } }
    var inMM: Double { switch self { case .mm: 1; case .cm: 10; case .m: 1000; case .inch: 25.4 } }
    func length(_ v: Double) -> String { v.formatted(.number.precision(.significantDigits(1...5)).grouping(.never)) + " " + symbol }
    /// The same length in the other system.
    func other(_ v: Double) -> String { self == .inch ? ModelUnit.mm.length(v * 25.4) : ModelUnit.inch.length(v * inMM / 25.4) }
}

struct ModelNumbers: View {
    let mesh: STLMesh
    @AppStorage("modelUnit") private var unit = ModelUnit.mm
    var body: some View {
        let s = mesh.size
        row("Width (X)", s.x); row("Depth (Y)", s.y); row("Height (Z)", s.z)
        if let v = mesh.volume {
            LabeledContent("Volume", value: "\((v * pow(unit.inMM / 10, 3)).formatted(.number.precision(.significantDigits(1...5)))) cm³")
        } else { LabeledContent("Volume", value: "Surface isn't closed") }
        LabeledContent("Surface", value: "\((mesh.area * pow(unit.inMM / 10, 2)).formatted(.number.precision(.significantDigits(1...5)))) cm²")
        LabeledContent("Triangles", value: mesh.triangleCount.formatted())
        Picker("File is in", selection: $unit) { ForEach(ModelUnit.allCases) { Text($0.title).tag($0) } }
    }
    private func row(_ t: String, _ v: Float) -> some View {
        LabeledContent(t) { VStack(alignment: .trailing) { Text(unit.length(Double(v))).monospacedDigit().foregroundStyle(.primary); Text(unit.other(Double(v))).font(.caption).monospacedDigit() } }
    }
}

enum ModelScene {
    /// Loading needs several times the size of the file, and iOS closes apps that take too much.
    static func load(_ u: URL) throws -> STLMesh {
        if let i = FileInfo(u, followLinks: true), i.size * 4 > Int64(os_proc_available_memory()) { throw TandemError("This model is too large for the memory iOS gives an app.") }
        return try STLMesh(url: u)
    }
    /// The model centred on zero. STL files have Z pointing up, SceneKit has Y.
    static func node(_ m: STLMesh, color: UIColor = .systemTeal) -> SCNNode {
        let p = m.points, c = m.low + m.size / 2, n = p.count / 3
        var where_ = [Float](repeating: 0, count: p.count), normals = [Float](repeating: 0, count: p.count)
        for i in stride(from: 0, to: p.count, by: 9) {
            let a = SIMD3(p[i], p[i + 1], p[i + 2]) - c, b = SIMD3(p[i + 3], p[i + 4], p[i + 5]) - c, d = SIMD3(p[i + 6], p[i + 7], p[i + 8]) - c
            let u = b - a, v = d - a
            var q = SIMD3(u.y * v.z - u.z * v.y, u.z * v.x - u.x * v.z, u.x * v.y - u.y * v.x)
            let l = (q * q).sum().squareRoot(); q = l > 0 ? q / l : SIMD3(0, 0, 1)
            for (k, x) in [a, b, d].enumerated() { for j in 0..<3 { where_[i + k * 3 + j] = x[j]; normals[i + k * 3 + j] = q[j] } }
        }
        func source(_ f: [Float], _ s: SCNGeometrySource.Semantic) -> SCNGeometrySource {
            SCNGeometrySource(data: f.withUnsafeBytes { Data($0) }, semantic: s, vectorCount: n, usesFloatComponents: true, componentsPerVector: 3, bytesPerComponent: 4, dataOffset: 0, dataStride: 12)
        }
        let index = (0..<UInt32(n)).withContiguousStorageIfAvailable { Data(buffer: $0) } ?? Array(0..<UInt32(n)).withUnsafeBytes { Data($0) }
        let g = SCNGeometry(sources: [source(where_, .vertex), source(normals, .normal)], elements: [SCNGeometryElement(data: index, primitiveType: .triangles, primitiveCount: n / 3, bytesPerIndex: 4)])
        let mat = SCNMaterial(); mat.lightingModel = .blinn; mat.diffuse.contents = color; mat.specular.contents = UIColor(white: 0.25, alpha: 1); mat.isDoubleSided = true
        g.materials = [mat]
        return SCNNode(geometry: g)
    }
    /// The model with lights and a camera. `box` is the frame that shows the outer dimensions.
    static func scene(_ m: STLMesh, labels: [String]?) -> (scene: SCNScene, model: SCNNode, box: SCNNode, camera: SCNNode) {
        let s = SCNScene(), up = SCNNode(), model = node(m), box = SCNNode()
        up.eulerAngles.x = -.pi / 2; s.rootNode.addChildNode(up); up.addChildNode(model); up.addChildNode(box)
        let h = m.size / 2, big = max(m.size.max(), .leastNonzeroMagnitude)
        if let labels {
            var corners: [SCNVector3] = [], lines: [Int32] = []
            for x in [-h.x, h.x] { for y in [-h.y, h.y] { for z in [-h.z, h.z] { corners.append(SCNVector3(x, y, z)) } } }
            for i in 0..<8 { for bit in [1, 2, 4] where i & bit == 0 { lines += [Int32(i), Int32(i | bit)] } }
            let g = SCNGeometry(sources: [SCNGeometrySource(vertices: corners)], elements: [SCNGeometryElement(indices: lines, primitiveType: .line)])
            g.firstMaterial?.lightingModel = .constant; g.firstMaterial?.diffuse.contents = UIColor.systemOrange
            box.addChildNode(SCNNode(geometry: g))
            let gap = big * 0.06, at = [SCNVector3(0, -h.y - gap, -h.z), SCNVector3(h.x + gap, 0, -h.z), SCNVector3(-h.x - gap, -h.y, 0)]
            for (l, p) in zip(labels, at) {
                let t = SCNText(string: l, extrusionDepth: 0); t.font = .systemFont(ofSize: 10, weight: .semibold); t.flatness = 0.2
                t.firstMaterial?.lightingModel = .constant; t.firstMaterial?.diffuse.contents = UIColor.systemOrange; t.firstMaterial?.readsFromDepthBuffer = false; t.firstMaterial?.isDoubleSided = true
                let n = SCNNode(geometry: t), (lo, hi) = t.boundingBox, k = big * 0.006
                n.pivot = SCNMatrix4MakeTranslation((lo.x + hi.x) / 2, (lo.y + hi.y) / 2, 0); n.scale = SCNVector3(k, k, k); n.position = p; n.renderingOrder = 10
                n.constraints = [SCNBillboardConstraint()]; box.addChildNode(n)
            }
        }
        let cam = SCNNode(); cam.camera = SCNCamera(); cam.camera?.fieldOfView = 35; cam.camera?.automaticallyAdjustsZRange = true
        s.rootNode.addChildNode(cam)
        // The light travels with the camera, so no side stays dark.
        let key = SCNNode(); key.light = SCNLight(); key.light?.type = .directional; key.light?.intensity = 850; key.eulerAngles = SCNVector3(-0.5, -0.4, 0); cam.addChildNode(key)
        let soft = SCNNode(); soft.light = SCNLight(); soft.light?.type = .ambient; soft.light?.intensity = 350; s.rootNode.addChildNode(soft)
        aim(cam, m, from: SIMD3(0.8, 0.6, 1.2))
        return (s, model, box, cam)
    }
    static func aim(_ cam: SCNNode, _ m: STLMesh, from d: SIMD3<Float>) {
        let r = max((m.size * m.size).sum().squareRoot() / 2, .leastNonzeroMagnitude), dir = d / (d * d).sum().squareRoot(), far = r / sin(35 / 2 * .pi / 180) * 1.15
        cam.position = SCNVector3(dir.x * far, dir.y * far, dir.z * far)
        // Straight from above, "up" has to be another direction.
        cam.look(at: SCNVector3Zero, up: abs(dir.y) > 0.99 ? SCNVector3(0, 0, -1) : SCNVector3(0, 1, 0), localFront: SCNVector3(0, 0, -1))
    }
    static func picture(_ u: URL, side: CGFloat) -> UIImage? {
        guard let m = try? load(u), let device = MTLCreateSystemDefaultDevice() else { return nil }
        let x = scene(m, labels: nil), r = SCNRenderer(device: device); r.scene = x.scene; r.pointOfView = x.camera
        x.scene.background.contents = UIColor.secondarySystemBackground
        return r.snapshot(atTime: 0, with: CGSize(width: side, height: side), antialiasingMode: .multisampling4X)
    }
}

/// Draws thumbnails one after another, because each needs the whole model in memory.
actor ModelPainter {
    static let shared = ModelPainter()
    func picture(_ u: URL, side: CGFloat) -> UIImage? { Task.isCancelled ? nil : autoreleasepool { ModelScene.picture(u, side: side) } }
}

/// The camera's angle applies to the shorter side, so the model fits in portrait and landscape.
final class ModelSceneView: SCNView {
    func fit() { let c = pointOfView?.camera; if bounds.width > 0 { c?.projectionDirection = bounds.width < bounds.height ? .horizontal : .vertical } }
    override func layoutSubviews() { super.layoutSubviews(); fit() }
}

/// Shows an STL file with its dimensions. Two taps on the model measure between them.
struct ModelView: View {
    let url: URL
    @StateObject private var state = ModelState()
    @AppStorage("modelUnit") private var unit = ModelUnit.mm
    @State private var details = false
    @Environment(\.dismiss) private var dismiss
    var body: some View {
        NavigationStack {
            Group {
                if let p = state.problem { ContentUnavailableView("Can't Show This Model", systemImage: "cube.transparent", description: Text(p)) }
                else if let m = state.mesh {
                    ModelCanvas(state: state).ignoresSafeArea(edges: .horizontal)
                        .accessibilityElement().accessibilityLabel("3D model, \(size(m))")
                        .safeAreaInset(edge: .bottom) { panel(m) }
                } else { ProgressView("Loading model…").frame(maxWidth: .infinity, maxHeight: .infinity) }
            }
            .navigationTitle(url.lastPathComponent).navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Close") { dismiss() } }
                if state.mesh != nil {
                    ToolbarItemGroup(placement: .primaryAction) {
                        Button { state.measuring.toggle() } label: { Image(systemName: state.measuring ? "ruler.fill" : "ruler") }.accessibilityLabel(state.measuring ? "Stop measuring" : "Measure between two points")
                        Menu {
                            Section("Look from") { ForEach(ModelState.Side.allCases) { s in Button(s.rawValue) { state.look(s) } } }
                            Toggle("Dimension Box", isOn: $state.showBox); Toggle("Show Triangles", isOn: $state.wires)
                            Picker("File is in", selection: $unit) { ForEach(ModelUnit.allCases) { Text($0.title).tag($0) } }.pickerStyle(.menu)
                        } label: { Image(systemName: "ellipsis.circle") }.accessibilityLabel("View options")
                    }
                }
            }
        }
        .task { await state.load(url, unit) }
        .onChange(of: unit) { state.build(unit) }
        .sheet(isPresented: $details) {
            NavigationStack { Form { if let m = state.mesh { ModelNumbers(mesh: m) } }.navigationTitle("Dimensions").navigationBarTitleDisplayMode(.inline).toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { details = false } } } }.presentationDetents([.medium, .large])
        }
    }
    private func size(_ m: STLMesh) -> String { [m.size.x, m.size.y, m.size.z].map { unit.length(Double($0)) }.joined(separator: " × ") }
    private func panel(_ m: STLMesh) -> some View {
        VStack(spacing: 6) {
            if state.measuring {
                if let d = state.distance {
                    Text(unit.length(Double((d * d).sum().squareRoot()))).font(.title3.weight(.semibold)).monospacedDigit()
                    Text("X \(unit.length(Double(abs(d.x))))   Y \(unit.length(Double(abs(d.y))))   Z \(unit.length(Double(abs(d.z))))").font(.caption).monospacedDigit().foregroundStyle(.secondary)
                } else { Text(state.marks.isEmpty ? "Tap a point on the model" : "Tap the second point").font(.subheadline) }
            } else {
                Button { details = true } label: {
                    VStack(spacing: 3) {
                        Text(size(m)).font(.headline).monospacedDigit().foregroundStyle(.primary).minimumScaleFactor(0.6).lineLimit(1)
                        Label("Width × depth × height. More", systemImage: "info.circle").font(.caption).foregroundStyle(.secondary)
                    }
                }.buttonStyle(.plain)
            }
        }.frame(maxWidth: .infinity).padding(12).background(.bar)
    }
}

@MainActor final class ModelState: ObservableObject {
    enum Side: String, CaseIterable, Identifiable { case corner = "Corner", front = "Front", back = "Back", left = "Left", right = "Right", top = "Top", bottom = "Bottom"; var id: String { rawValue }
        var direction: SIMD3<Float> { switch self { case .corner: SIMD3(0.8, 0.6, 1.2); case .front: SIMD3(0, 0, 1); case .back: SIMD3(0, 0, -1); case .left: SIMD3(-1, 0, 0); case .right: SIMD3(1, 0, 0); case .top: SIMD3(0, 1, 0); case .bottom: SIMD3(0, -1, 0) } }
    }
    @Published private(set) var mesh: STLMesh?
    @Published private(set) var problem: String?
    @Published var showBox = true { didSet { parts?.box.isHidden = !showBox } }
    @Published var wires = false { didSet { parts?.model.geometry?.firstMaterial?.fillMode = wires ? .lines : .fill } }
    @Published var measuring = false { didSet { clear() } }
    @Published private(set) var marks: [SIMD3<Float>] = []
    private var pins: [SCNNode] = []
    let view = ModelSceneView()
    private var parts: (scene: SCNScene, model: SCNNode, box: SCNNode, camera: SCNNode)?
    var distance: SIMD3<Float>? { marks.count == 2 ? marks[1] - marks[0] : nil }

    func load(_ u: URL, _ unit: ModelUnit) async {
        guard mesh == nil else { return }
        do {
            let r = try await Task.detached(priority: .userInitiated) { () -> (STLMesh, (SCNScene, SCNNode, SCNNode, SCNNode)) in let m = try ModelScene.load(u); return (m, ModelScene.scene(m, labels: ModelState.labels(m, unit))) }.value
            show(r.1); mesh = r.0
        } catch { problem = error.localizedDescription }
    }
    nonisolated static func labels(_ m: STLMesh, _ u: ModelUnit) -> [String] { [m.size.x, m.size.y, m.size.z].map { u.length(Double($0)) } }
    func build(_ unit: ModelUnit) {
        guard let m = mesh else { return }
        clear(); show(ModelScene.scene(m, labels: ModelState.labels(m, unit)))
    }
    private func show(_ p: (SCNScene, SCNNode, SCNNode, SCNNode)) {
        parts = p; view.scene = p.0; view.pointOfView = p.3; view.fit()
        p.2.isHidden = !showBox; p.1.geometry?.firstMaterial?.fillMode = wires ? .lines : .fill
    }
    func look(_ s: Side) {
        guard let m = mesh, let c = parts?.camera else { return }
        view.pointOfView = c; view.fit(); ModelScene.aim(c, m, from: s.direction)
    }
    private func clear() { pins.forEach { $0.removeFromParentNode() }; pins = []; marks = [] }

    func tap(_ at: CGPoint) {
        guard measuring, let m = mesh, let model = parts?.model else { return }
        guard let hit = view.hitTest(at, options: [.rootNode: model, .searchMode: SCNHitTestSearchMode.closest.rawValue, .backFaceCulling: false]).first else { return }
        var p = SIMD3<Float>(hit.localCoordinates)
        // Corners are what people want to measure from, so a near one is taken.
        let c = m.low + m.size / 2, i = hit.faceIndex * 9
        if i + 8 < m.points.count {
            var best = CGFloat(22)
            for k in 0..<3 {
                let v = SIMD3(m.points[i + k * 3], m.points[i + k * 3 + 1], m.points[i + k * 3 + 2]) - c
                let s = view.projectPoint(model.convertPosition(SCNVector3(v), to: nil)), d = hypot(CGFloat(s.x) - at.x, CGFloat(s.y) - at.y)
                if d < best { best = d; p = v }
            }
        }
        if marks.count == 2 { clear() }
        marks.append(p)
        let big = CGFloat(max(m.size.max(), .leastNonzeroMagnitude))
        func pin(_ g: SCNGeometry) -> SCNNode { g.firstMaterial?.lightingModel = .constant; g.firstMaterial?.diffuse.contents = UIColor.systemRed; g.firstMaterial?.readsFromDepthBuffer = false; let n = SCNNode(geometry: g); n.renderingOrder = 20; model.addChildNode(n); pins.append(n); return n }
        pin(SCNSphere(radius: big * 0.008)).position = SCNVector3(p)
        if marks.count == 2 { _ = pin(SCNGeometry(sources: [SCNGeometrySource(vertices: marks.map { SCNVector3($0) })], elements: [SCNGeometryElement(indices: [Int32(0), 1], primitiveType: .line)])) }
    }
}

struct ModelCanvas: UIViewRepresentable {
    let state: ModelState
    func makeCoordinator() -> Coordinator { Coordinator(state) }
    func makeUIView(context: Context) -> SCNView {
        let v = state.view
        v.allowsCameraControl = true; v.defaultCameraController.interactionMode = .orbitArcball; v.antialiasingMode = .multisampling4X; v.backgroundColor = .secondarySystemBackground
        v.addGestureRecognizer(UITapGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.tapped)))
        return v
    }
    func updateUIView(_ v: SCNView, context: Context) {}
    final class Coordinator: NSObject {
        let state: ModelState
        init(_ s: ModelState) { state = s }
        @MainActor @objc func tapped(_ g: UITapGestureRecognizer) { state.tap(g.location(in: g.view)) }
    }
}
