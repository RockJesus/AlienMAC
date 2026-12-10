import AppKit
import SceneKit
import simd

/// AW558 鼠标：读 Blender 导出的硬表面模型（真实 130 × 93 × 40 mm）。
/// 模型链路是 Blender → AW558.usdz → scntool 转成 App 内的 AW558.scn；
/// SceneKit 读不了 glb，也读不了 usdz 压缩包，转成 .scn 才进得了 Bundle。
/// 模型只带单色基础材质，双色机身 / 拉丝银板 / 青色灯带在这里按零件名重新套。
enum AW558GLB {
    static let resourceName = "AW558"
    /// Blender 是米，场景是厘米
    static let unitScale: CGFloat = 100

    static func load() -> AW558Rig? {
        guard let url = Bundle.main.url(forResource: resourceName, withExtension: "scn"),
              let scene = try? SCNScene(url: url, options: [.checkConsistency: true]) else { return nil }

        let holder = SCNNode()
        var glow: [SCNMaterial] = []

        let bodyMat = material(NSColor(calibratedRed: 0.200, green: 0.203, blue: 0.210, alpha: 1),
                               metal: 0.06, rough: 0.66)
        let plateMat = material(NSColor(calibratedRed: 0.860, green: 0.865, blue: 0.875, alpha: 1),
                                metal: 0.12, rough: 0.46)
        let wheelMat = material(NSColor(calibratedWhite: 0.035, alpha: 1), metal: 0.45, rough: 0.55)
        let rimMat = material(NSColor(calibratedWhite: 0.72, alpha: 1), metal: 0.9, rough: 0.26)
        let buttonMat = material(NSColor(calibratedWhite: 0.055, alpha: 1), metal: 0.2, rough: 0.62)
        let logoMat = material(NSColor(calibratedWhite: 0.26, alpha: 1), metal: 0.7, rough: 0.38)
        let cableMat = material(NSColor(calibratedWhite: 0.06, alpha: 1), metal: 0.15, rough: 0.75)

        let barMat = SCNMaterial()
        barMat.lightingModel = .constant
        barMat.diffuse.contents = NSColor(calibratedRed: 0.10, green: 0.52, blue: 0.62, alpha: 1)
        barMat.emission.contents = NSColor(calibratedRed: 0.15, green: 0.92, blue: 1.0, alpha: 1)
        barMat.emission.intensity = 1.1
        glow.append(barMat)

        var parts = 0
        scene.rootNode.enumerateChildNodes { node, _ in
            guard let geo = node.geometry else { return }
            let name = node.name ?? ""
            let target: SCNMaterial
            if name.contains("Light") {
                target = barMat
            } else if name.contains("Plate") {
                target = plateMat
            } else if name.contains("WheelRim") {
                target = rimMat
            } else if name.contains("Wheel") {
                target = wheelMat
            } else if name.contains("Logo") {
                target = logoMat
            } else if name.contains("Cable") || name.contains("StrainRelief") {
                target = cableMat
            } else if name.contains("DPI") || name.contains("SideBtn") {
                target = buttonMat
            } else {
                target = bodyMat
            }
            // 模型自带线缆（出线胶头）直接藏起来，鼠标不再拖线
            let isCable = name.contains("Cable") || name.contains("StrainRelief")
            node.isHidden = isCable
            node.castsShadow = name.contains("Body")
            if !isCable {
                geo.materials = [target]
                geo.firstMaterial?.isDoubleSided = true
                parts += 1
            }
        }
        // 零件太少说明模型没读对，退回程序化模型
        guard parts > 6 else { return nil }

        for child in scene.rootNode.childNodes {
            holder.addChildNode(child)
        }

        // Blender 的 (x, y, z) 是 宽 / 长 / 高；场景要的是 (x, 高, 长)。
        // 这个矩阵把 y→z（鼻端朝前）、z→y（朝上），x 取反保持右手系，
        // 正好对上原来程序化模型的朝向；再按米 → 厘米放大。
        let rot = SCNMatrix4(m11: -1, m12: 0, m13: 0, m14: 0,
                             m21: 0, m22: 0, m23: 1, m24: 0,
                             m31: 0, m32: 1, m33: 0, m34: 0,
                             m41: 0, m42: 0, m43: 0, m44: 1)
        let scale = SCNMatrix4MakeScale(unitScale, unitScale, unitScale)
        holder.transform = SCNMatrix4Mult(scale, rot)

        let node = SCNNode()
        node.addChildNode(holder)
        return AW558Rig(node: node, glow: glow)
    }

    private static func material(_ color: NSColor, metal: CGFloat, rough: CGFloat) -> SCNMaterial {
        let m = SCNMaterial()
        m.lightingModel = .physicallyBased
        m.diffuse.contents = color
        m.metalness.contents = metal
        m.roughness.contents = rough
        return m
    }
}
