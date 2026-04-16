import SwiftUI
import SceneKit

/// SceneKit-based 3D viewer. Handles SCN, OBJ, DAE, USDZ. STL/PLY are also
/// loaded best-effort via SCNSceneSource — if SceneKit can't open them we show
/// a friendly hint instead of crashing.
///
/// Hardened: previously, a corrupt model would fall through to `SCNScene()`
/// (empty) and then `rootNode.childNodes.first` returned nil BUT the optional
/// binding could succeed on a node whose childNodes were empty, causing the
/// boundingBox call to crash. We now validate both the scene load AND that
/// the root node has geometry before framing it.
struct Model3DPreviewPane: View {
    let url: URL

    @State private var scene: SCNScene?
    @State private var loadFailed: Bool = false

    var body: some View {
        Group {
            if loadFailed {
                errorState
            } else if let scene {
                SceneKitRepresented(scene: scene)
            } else {
                ProgressView()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .task(id: url) {
            await loadScene()
        }
    }

    private func loadScene() async {
        scene = nil
        loadFailed = false
        let loaded: SCNScene? = await Task.detached(priority: .userInitiated) {
            try? SCNScene(url: url, options: nil)
        }.value
        guard let loaded else {
            loadFailed = true
            return
        }
        // Reject scenes with no geometry — framing them crashes SceneKit.
        let hasGeometry = loaded.rootNode.childNodes.contains { node in
            node.geometry != nil || !node.childNodes.isEmpty
        }
        guard hasGeometry else {
            loadFailed = true
            return
        }
        frameCamera(in: loaded)
        scene = loaded
    }

    private func frameCamera(in scene: SCNScene) {
        guard let root = scene.rootNode.childNodes.first else { return }
        let (minVec, maxVec) = root.boundingBox
        // Guard against degenerate bounding boxes (zero-size scenes).
        let dx = maxVec.x - minVec.x
        let dy = maxVec.y - minVec.y
        let dz = maxVec.z - minVec.z
        let size = max(dx, max(dy, dz))
        guard size > 0 else { return }

        let center = SCNVector3(
            (minVec.x + maxVec.x) / 2,
            (minVec.y + maxVec.y) / 2,
            (minVec.z + maxVec.z) / 2
        )
        let camera = SCNCamera()
        let cameraNode = SCNNode()
        cameraNode.camera = camera
        cameraNode.position = SCNVector3(center.x, center.y, center.z + CGFloat(size) * 2.5)
        cameraNode.look(at: center)
        scene.rootNode.addChildNode(cameraNode)
    }

    private var errorState: some View {
        VStack(spacing: 10) {
            Image(systemName: "cube.transparent")
                .font(.system(size: 36))
                .foregroundColor(.secondary.opacity(0.5))
            Text("Could not open 3D model")
                .font(.system(size: 13, weight: .medium))
            Text(url.lastPathComponent)
                .font(.caption)
                .foregroundColor(.secondary)
                .lineLimit(1)
                .truncationMode(.middle)
                .padding(.horizontal, 24)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

/// Isolated NSViewRepresentable so the outer view can own the async scene
/// load. This representable only ever runs with a fully validated, framed
/// scene — no more crash paths hidden inside `makeNSView`.
private struct SceneKitRepresented: NSViewRepresentable {
    let scene: SCNScene

    func makeNSView(context: Context) -> SCNView {
        let view = SCNView()
        view.backgroundColor = .clear
        view.allowsCameraControl = true
        view.autoenablesDefaultLighting = true
        view.antialiasingMode = .multisampling4X
        view.scene = scene
        return view
    }

    func updateNSView(_ nsView: SCNView, context: Context) {
        if nsView.scene !== scene {
            nsView.scene = scene
        }
    }
}
