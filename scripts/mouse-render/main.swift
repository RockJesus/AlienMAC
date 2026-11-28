import AppKit
import SceneKit
import Metal

let outDir = CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : "/tmp/aw558"

func makeScene() -> (SCNScene, SCNNode) {
    let scene = SCNScene()
    scene.background.contents = NSColor(calibratedRed: 0.07, green: 0.078, blue: 0.092, alpha: 1)
    let rig = AW558Mouse.build()
    scene.rootNode.addChildNode(rig.node)

    let key = SCNLight()
    key.type = .directional
    key.intensity = 1500
    key.temperature = 6800
    key.castsShadow = true
    key.shadowRadius = 3
    key.shadowSampleCount = 16
    let keyNode = SCNNode()
    keyNode.light = key
    keyNode.position = SCNVector3(-7, 11, 9)
    keyNode.look(at: SCNVector3(0, 1.0, 0), up: SCNVector3(0, 1, 0), localFront: SCNVector3(0, 0, -1))
    scene.rootNode.addChildNode(keyNode)

    let rim = SCNLight()
    rim.type = .directional
    rim.intensity = 900
    rim.temperature = 9000
    let rimNode = SCNNode()
    rimNode.light = rim
    rimNode.position = SCNVector3(9, 6, -10)
    rimNode.look(at: SCNVector3(0, 1.4, 0), up: SCNVector3(0, 1, 0), localFront: SCNVector3(0, 0, -1))
    scene.rootNode.addChildNode(rimNode)

    let amb = SCNLight()
    amb.type = .ambient
    amb.intensity = 420
    amb.temperature = 6400
    let ambNode = SCNNode()
    ambNode.light = amb
    scene.rootNode.addChildNode(ambNode)

    let camera = SCNCamera()
    camera.fieldOfView = 30
    camera.projectionDirection = .vertical
    camera.wantsHDR = false
    camera.wantsExposureAdaptation = false
    let camNode = SCNNode()
    camNode.camera = camera
    scene.rootNode.addChildNode(camNode)
    return (scene, camNode)
}

func shoot(_ scene: SCNScene, _ cam: SCNNode, eye: SCNVector3, focus: SCNVector3, up: SCNVector3,
           ortho: CGFloat?, path: String) {
    cam.position = eye
    cam.look(at: focus, up: up, localFront: SCNVector3(0, 0, -1))
    if let scale = ortho, let camera = cam.camera {
        camera.usesOrthographicProjection = true
        camera.orthographicScale = scale
    } else if let camera = cam.camera {
        camera.usesOrthographicProjection = false
    }
    let renderer = SCNRenderer(device: MTLCreateSystemDefaultDevice(), options: nil)
    renderer.scene = scene
    renderer.pointOfView = cam
    let image = renderer.snapshot(atTime: 0, with: CGSize(width: 1200, height: 900),
                                  antialiasingMode: .multisampling4X)
    guard let tiff = image.tiffRepresentation,
          let rep = NSBitmapImageRep(data: tiff),
          let png = rep.representation(using: .png, properties: [:]) else {
        print("render failed: \(path)")
        return
    }
    try? png.write(to: URL(fileURLWithPath: path))
    print("wrote \(path)")
}

let (scene, cam) = makeScene()
try? FileManager.default.createDirectory(atPath: outDir, withIntermediateDirectories: true)
shoot(scene, cam, eye: SCNVector3(0, 30, 0), focus: SCNVector3Zero,
      up: SCNVector3(0, 0, -1), ortho: 16.0, path: outDir + "/aw558-plan.png")
shoot(scene, cam, eye: SCNVector3(30, 0, 0), focus: SCNVector3Zero,
      up: SCNVector3(0, 1, 0), ortho: 16.0, path: outDir + "/aw558-side.png")
shoot(scene, cam, eye: SCNVector3(9, 13, 17), focus: SCNVector3(0, 1.2, -0.5),
      up: SCNVector3(0, 1, 0), ortho: nil, path: outDir + "/aw558-top.png")
shoot(scene, cam, eye: SCNVector3(-13, 5.5, 12), focus: SCNVector3(0, 1.4, 1.0),
      up: SCNVector3(0, 1, 0), ortho: nil, path: outDir + "/aw558-side34.png")
