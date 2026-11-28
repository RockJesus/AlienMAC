import AppKit
import SceneKit
import simd

/// AW558 鼠标模型：官方 130 × 93 × 40 mm、约 120 g、9 键。
/// 造型依据官方样张：前段银色金属按键板（带锐立边、右侧沿长度印 ALIENWARE），
/// 后段黑色软胶掌托，板后两侧内斜青色灯条 + 掌托中线灯条，左侧前进/后退两键，
/// 板面中缝是滚轮与滚轮前的 DPI 键，线缆自鼻端中央出线。
struct AW558Rig {
    let node: SCNNode
    let glow: [SCNMaterial]
}

enum AW558Mouse {
    static let length: CGFloat = 13.0
    static let width: CGFloat = 9.3
    static let height: CGFloat = 4.0

    private static let widthKeys: [(CGFloat, CGFloat)] = [(0, 2.95), (0.10, 3.98), (0.30, 4.52), (0.55, 4.66), (0.78, 4.34), (0.90, 3.52), (1, 1.72)]
    private static let heightKeys: [(CGFloat, CGFloat)] = [(0, 1.30), (0.12, 2.10), (0.30, 2.78), (0.50, 3.34), (0.60, 3.66), (0.70, 3.74), (0.88, 3.24), (0.98, 2.80), (1, 2.58)]

    // 板（按键板）覆盖的纵向范围，以及滚轮 / DPI 键的中点位置
    private static let plateFront: CGFloat = 0.022
    private static let plateBack: CGFloat = 0.445
    private static let wheelT: CGFloat = 0.300
    private static let dpiT: CGFloat = 0.158

    /// 单调三次 Hermite（Catmull-Rom 斜率）：关键帧之间过渡连续，轮廓没有多边形硬拐
    static func profile(_ t: CGFloat, _ keys: [(CGFloat, CGFloat)]) -> CGFloat {
        if t <= keys[0].0 { return keys[0].1 }
        if t >= keys[keys.count - 1].0 { return keys[keys.count - 1].1 }
        var i = 1
        while i < keys.count && t > keys[i].0 { i += 1 }
        func slope(_ k: Int) -> CGFloat {
            let a = keys[max(0, k - 1)], b = keys[min(keys.count - 1, k + 1)]
            return (b.1 - a.1) / max(0.0001, b.0 - a.0)
        }
        let t0 = keys[i - 1].0, v0 = keys[i - 1].1
        let t1 = keys[i].0, v1 = keys[i].1
        let h = max(0.0001, t1 - t0)
        let k = (t - t0) / h
        let m0 = slope(i - 1) * h, m1 = slope(i) * h
        let k2 = k * k, k3 = k2 * k
        return (2 * k3 - 3 * k2 + 1) * v0 + (k3 - 2 * k2 + k) * m0
            + (-2 * k3 + 3 * k2) * v1 + (k3 - k2) * m1
    }

    static func halfWidth(_ t: CGFloat) -> CGFloat { profile(t, widthKeys) }
    static func peakHeight(_ t: CGFloat) -> CGFloat { profile(t, heightKeys) }

    /// 前段被银色按键板盖住，机体只留肩部（略压低），板子贴在上面就是一块平板
    static func cover(_ t: CGFloat) -> CGFloat { 1 - min(1, max(0, (t - 0.44) / 0.12)) }
    static func peak(_ t: CGFloat) -> CGFloat { peakHeight(t) * (1 - 0.10 * cover(t)) }
    static func z(_ t: CGFloat) -> CGFloat { length / 2 - t * length }

    /// 机体上表面高度：与放样截面同一套解析式，保证按键板能严丝合缝贴上去
    static func top(_ t: CGFloat, _ x: CGFloat) -> CGFloat {
        let w = max(0.02, halfWidth(t))
        let s = min(1.0, abs(x) / w)
        let c = pow(s, 1.0 / 0.72)
        let sn = sqrt(max(0.0, 1 - c * c))
        return peak(t) * pow(sn, 0.82)
    }

    static func build() -> AW558Rig {
        let holder = SCNNode()
        var glow: [SCNMaterial] = []

        // 底影
        let shadow = SCNNode(geometry: SCNPlane(width: 16.0, height: 19.0))
        shadow.eulerAngles = SCNVector3(-CGFloat.pi / 2, 0, 0)
        shadow.position = SCNVector3(0, 0.012, 0.3)
        if let mat = shadow.geometry?.firstMaterial {
            let size = NSSize(width: 256, height: 256)
            let image = NSImage(size: size)
            image.lockFocus()
            NSGradient(colorsAndLocations:
                (NSColor(calibratedWhite: 0, alpha: 0.80), 0.0),
                (NSColor(calibratedWhite: 0, alpha: 0.35), 0.45),
                (NSColor(calibratedWhite: 0, alpha: 0.0), 1.0))?
                .draw(in: NSRect(origin: .zero, size: size), relativeCenterPosition: .zero)
            image.unlockFocus()
            mat.lightingModel = .constant
            mat.diffuse.contents = image
            mat.blendMode = .multiply
            mat.writesToDepthBuffer = false
        }
        shadow.renderingOrder = -8
        holder.addChildNode(shadow)

        // 黑色软胶机身
        let hull = SCNNode(geometry: buildHull())
        holder.addChildNode(hull)

        // 银色按键板（左右两片，中缝留给滚轮 / DPI 键）
        let plateMat = material(NSColor(calibratedRed: 0.700, green: 0.712, blue: 0.726, alpha: 1), metal: 0.42, rough: 0.56)
        holder.addChildNode(buildPlate(side: -1, material: plateMat, wallMat: plateMat))
        holder.addChildNode(buildPlate(side: 1, material: plateMat, wallMat: plateMat))

        // 滚轮：黑色滚轮 + 两侧银色轮圈
        let wheelMat = material(NSColor(calibratedWhite: 0.035, alpha: 1), metal: 0.45, rough: 0.55)
        let wheelPlateY = peak(wheelT) + 0.035
        let wheel = SCNCylinder(radius: 0.80, height: 0.88)
        wheel.radialSegmentCount = 60
        wheel.materials = [wheelMat]
        let wheelNode = SCNNode(geometry: wheel)
        wheelNode.eulerAngles = SCNVector3(0, 0, CGFloat.pi / 2)
        wheelNode.position = SCNVector3(0, wheelPlateY + 0.40 - 0.80, z(wheelT))
        holder.addChildNode(wheelNode)
        let rimMat = material(NSColor(calibratedWhite: 0.72, alpha: 1), metal: 0.9, rough: 0.26)
        for sideX in [CGFloat(-1), CGFloat(1)] {
            let rim = SCNCylinder(radius: 0.76, height: 0.07)
            rim.radialSegmentCount = 48
            rim.materials = [rimMat]
            let node = SCNNode(geometry: rim)
            node.eulerAngles = SCNVector3(0, 0, CGFloat.pi / 2)
            node.position = SCNVector3(sideX * 0.45, wheelNode.position.y, z(wheelT))
            holder.addChildNode(node)
        }

        // 滚轮前方的 DPI 键（官方是一枚带三角箭头的深灰短键）
        let dpiY = top(dpiT, 0) + 0.035
        let dpiBox = SCNBox(width: 0.92, height: 0.20, length: 0.55, chamferRadius: 0.08)
        dpiBox.materials = [material(NSColor(calibratedWhite: 0.16, alpha: 1), metal: 0.55, rough: 0.40)]
        let dpiNode = SCNNode(geometry: dpiBox)
        dpiNode.position = SCNVector3(0, dpiY + 0.07, z(dpiT))
        dpiNode.eulerAngles = SCNVector3(-0.12, 0, 0)
        holder.addChildNode(dpiNode)

        // 左侧两枚侧键（前进 / 后退）
        let sideBtnMat = material(NSColor(calibratedWhite: 0.055, alpha: 1), metal: 0.2, rough: 0.62)
        for (i, t) in [CGFloat(0.46), CGFloat(0.61)].enumerated() {
            let w = halfWidth(t)
            let y = peak(t) * 0.40
            let box = SCNBox(width: 0.20, height: CGFloat(0.52), length: 1.28, chamferRadius: 0.10)
            box.materials = [sideBtnMat]
            let node = SCNNode(geometry: box)
            node.position = SCNVector3(-w * 0.962, y, z(t) - 0.1)
            node.eulerAngles = SCNVector3(0, 0.10, -0.16 + CGFloat(i) * 0.02)
            holder.addChildNode(node)
        }

        // 灯带：贴着机体表面的发光条（板后两条内斜灯 + 掌托中线）
        let barMat = SCNMaterial()
        barMat.lightingModel = .constant
        barMat.diffuse.contents = NSColor(calibratedRed: 0.10, green: 0.52, blue: 0.62, alpha: 1)
        barMat.emission.contents = NSColor(calibratedRed: 0.15, green: 0.92, blue: 1.0, alpha: 1)
        barMat.emission.intensity = 1.1
        glow.append(barMat)

        func surfaceBar(_ t1: CGFloat, _ x1: CGFloat, _ t2: CGFloat, _ x2: CGFloat,
                        width: CGFloat, thick: CGFloat) {
            let steps = 10
            for k in 0..<steps {
                let a = CGFloat(k) / CGFloat(steps), b = CGFloat(k + 1) / CGFloat(steps)
                let ta = t1 + (t2 - t1) * a, tb = t1 + (t2 - t1) * b
                let xa = x1 + (x2 - x1) * a, xb = x1 + (x2 - x1) * b
                let pa = SIMD3<Float>(Float(xa), Float(top(ta, xa) + 0.035), Float(z(ta)))
                let pb = SIMD3<Float>(Float(xb), Float(top(tb, xb) + 0.035), Float(z(tb)))
                let d = pb - pa
                guard simd_length(d) > 0.02 else { continue }
                let box = SCNBox(width: width, height: thick, length: CGFloat(simd_length(d)) * 1.04, chamferRadius: 0.02)
                box.materials = [barMat]
                let node = SCNNode(geometry: box)
                node.simdOrientation = simd_quatf(from: SIMD3<Float>(0, 0, 1), to: simd_normalize(d))
                node.simdPosition = (pa + pb) / 2
                holder.addChildNode(node)
            }
        }
        surfaceBar(0.392, -4.22, 0.470, -1.85, width: 0.34, thick: 0.10)
        surfaceBar(0.392, 4.22, 0.470, 1.85, width: 0.34, thick: 0.10)
        surfaceBar(0.448, 0, 0.640, 0, width: 0.36, thick: 0.10)

        // 右侧板立边上印 ALIENWARE（官方沿长度方向排字）
        if let img = wordmark("ALIENWARE", kern: 6, color: NSColor(calibratedWhite: 0.24, alpha: 1)) {
            let w: CGFloat = 2.30
            let h: CGFloat = w * img.size.height / max(1, img.size.width)
            let plane = SCNPlane(width: w, height: h)
            let m = SCNMaterial()
            m.lightingModel = .constant
            m.diffuse.contents = img
            m.transparent.contents = img
            m.transparencyMode = .aOne
            m.isDoubleSided = true
            m.writesToDepthBuffer = false
            plane.materials = [m]
            let node = SCNNode(geometry: plane)
            let edgeT: CGFloat = 0.300
            let edgeX = halfWidth(edgeT) * 0.985
            node.position = SCNVector3(edgeX + 0.012, top(edgeT, edgeX) - 0.26, z(0.335))
            node.eulerAngles = SCNVector3(0, CGFloat.pi / 2, 0)
            holder.addChildNode(node)
        }

        // 线缆：自鼻端出线，向前再折向右侧摊在桌面
        let cableMat = material(NSColor(calibratedWhite: 0.06, alpha: 1), metal: 0.15, rough: 0.75)
        let relief = SCNCone(topRadius: 0.20, bottomRadius: 0.36, height: 1.10)
        relief.materials = [cableMat]
        let reliefNode = SCNNode(geometry: relief)
        reliefNode.eulerAngles = SCNVector3(CGFloat.pi / 2, 0, 0)
        reliefNode.position = SCNVector3(0, 0.66, 7.05)
        holder.addChildNode(reliefNode)

        func cable(_ a: SIMD3<Float>, _ b: SIMD3<Float>, _ r: CGFloat) {
            let d = b - a
            let len = simd_length(d)
            guard len > 0.01 else { return }
            let cyl = SCNCylinder(radius: r, height: CGFloat(len))
            cyl.radialSegmentCount = 20
            cyl.materials = [cableMat]
            let node = SCNNode(geometry: cyl)
            node.simdOrientation = simd_quatf(from: SIMD3<Float>(0, 1, 0), to: simd_normalize(d))
            let mid = (a + b) / 2
            node.position = SCNVector3(mid.x, mid.y, mid.z)
            holder.addChildNode(node)
        }
        cable(SIMD3<Float>(0, 0.66, 7.55), SIMD3<Float>(0.25, 0.22, 10.4), 0.17)
        cable(SIMD3<Float>(0.25, 0.22, 10.4), SIMD3<Float>(1.95, 0.18, 12.0), 0.17)
        cable(SIMD3<Float>(1.95, 0.18, 12.0), SIMD3<Float>(6.4, 0.18, 12.7), 0.17)

        return AW558Rig(node: holder, glow: glow)
    }

    // MARK: - 几何

    /// 顶壳放样：前段平缓（按键板区）、后段隆起成掌托，截面为扁圆软糖形，底平
    static func buildHull() -> SCNGeometry {
        let stations = 64
        let ring = 72
        var verts: [SCNVector3] = []
        var idx: [Int32] = []
        for i in 0..<stations {
            let t = CGFloat(i) / CGFloat(stations - 1)
            let zz = z(t)
            let w = halfWidth(t)
            let h = peak(t)
            for j in 0..<ring {
                let a = CGFloat(j) / CGFloat(ring) * 2 * .pi
                let cx = cos(a), sy = sin(a)
                let px = (cx < 0 ? -1 : 1) * w * pow(abs(cx), 0.72)
                let py = sy > 0 ? h * pow(sy, 0.82) : 0.0
                verts.append(SCNVector3(Float(px), Float(py), Float(zz)))
            }
        }
        for i in 0..<(stations - 1) {
            for j in 0..<ring {
                let a = Int32(i * ring + j)
                let b = Int32(i * ring + (j + 1) % ring)
                let c = Int32((i + 1) * ring + (j + 1) % ring)
                let d = Int32((i + 1) * ring + j)
                idx.append(contentsOf: [a, b, c, a, c, d])
            }
        }
        // 前后封口
        let frontCenter = Int32(verts.count)
        verts.append(SCNVector3(0, Float(profile(0, heightKeys) * 0.5), Float(length / 2)))
        let backCenter = Int32(verts.count)
        verts.append(SCNVector3(0, Float(profile(1, heightKeys) * 0.5), Float(-length / 2)))
        for j in 0..<ring {
            let p0 = Int32(j), p1 = Int32((j + 1) % ring)
            idx.append(contentsOf: [frontCenter, p1, p0])
            let q0 = Int32((stations - 1) * ring + j), q1 = Int32((stations - 1) * ring + (j + 1) % ring)
            idx.append(contentsOf: [backCenter, q0, q1])
        }
        let mat = material(NSColor(calibratedRed: 0.052, green: 0.055, blue: 0.062, alpha: 1), metal: 0.30, rough: 0.52)
        mat.isDoubleSided = true
        return geometry(verts, idx, mat)
    }

    /// 银色按键板：贴合机体上表面的一片壳，外缘一道立边（官方是带锐边的高光金属板）
    static func buildPlate(side: CGFloat, material mat: SCNMaterial, wallMat: SCNMaterial) -> SCNNode {
        let stations = 56
        let ring = 40
        let lift: CGFloat = 0.035

        func smooth(_ v: CGFloat) -> CGFloat {
            let x = min(1, max(0, v))
            return x * x * (3 - 2 * x)
        }
        // 中缝半宽：滚轮槽与 DPI 键处放宽
        func gapHalf(_ t: CGFloat) -> CGFloat {
            let wheel = smooth((t - 0.212) / 0.028) * (1 - smooth((t - 0.392) / 0.028))
            let dpi = smooth((t - 0.122) / 0.020) * (1 - smooth((t - 0.208) / 0.020))
            return 0.10 + wheel * 0.86 + dpi * 0.34
        }
        func outerHalf(_ t: CGFloat) -> CGFloat { halfWidth(t) * 0.985 }
        // 板侧墙：板后缘最高（ALIENWARE 印在墙上），往鼻端收成一条细边
        func wallHeight(_ t: CGFloat) -> CGFloat {
            let k = min(1, max(0, (t - plateFront) / max(0.01, 0.40 - plateFront)))
            return 0.10 + 0.78 * (k * k * (3 - 2 * k))
        }
        // 板后缘带一个浅 V：中间比两侧更靠后（官方正视图的板缘是内凹的）
        func backT(_ u: CGFloat) -> CGFloat { 0.376 + 0.092 * pow(1 - u, 1.25) }

        var verts: [SCNVector3] = []
        var idx: [Int32] = []
        for i in 0..<stations {
            let v = CGFloat(i) / CGFloat(stations - 1)
            for j in 0..<ring {
                let u = CGFloat(j) / CGFloat(ring - 1)
                let t = plateFront + (backT(u) - plateFront) * v
                let g = gapHalf(t), o = outerHalf(t)
                let x = g + (o - g) * u
                // 贴着机体上表面的薄壳，只比机体高出 3.5mm
                let y = top(t, x) + lift
                verts.append(SCNVector3(Float(side * x), Float(y), Float(z(t))))
            }
        }
        for i in 0..<(stations - 1) {
            for j in 0..<(ring - 1) {
                let a = Int32(i * ring + j)
                let b = a + 1
                let c = Int32((i + 1) * ring + j + 1)
                let d = a + Int32(ring)
                // x 被镜像时三角形绕向要跟着翻，否则半块板会被背面剔除掉
                if side > 0 {
                    idx.append(contentsOf: [a, b, c, a, c, d])
                } else {
                    idx.append(contentsOf: [a, c, b, a, d, c])
                }
            }
        }

        // 侧墙：从板外缘竖直落一段，形成官方侧视里那道银色立墙
        var wv: [SCNVector3] = []
        var wi: [Int32] = []
        for i in 0..<stations {
            for r in 0..<2 {
                let v = CGFloat(i) / CGFloat(stations - 1)
                let t = plateFront + (backT(1) - plateFront) * v
                let o = outerHalf(t)
                let yTop = top(t, o) + lift
                let bottom = max(0.06, yTop - wallHeight(t))
                let x = r == 0 ? o : o * 0.965
                let y = r == 0 ? yTop : bottom
                wv.append(SCNVector3(Float(side * x), Float(y), Float(z(t))))
            }
        }
        for i in 0..<(stations - 1) {
            let a = Int32(i * 2), b = a + 1, c = Int32((i + 1) * 2 + 1), d = a + 2
            if side > 0 { wi.append(contentsOf: [a, b, c, a, c, d]) } else { wi.append(contentsOf: [a, c, b, a, d, c]) }
        }
        let wall = SCNNode(geometry: geometry(wv, wi, wallMat))
        wall.castsShadow = false

        let node = SCNNode(geometry: geometry(verts, idx, mat))
        node.castsShadow = false
        let root = SCNNode()
        root.addChildNode(wall)
        root.addChildNode(node)
        return root
    }

    // MARK: - 工具

    static func material(_ color: NSColor, metal: CGFloat, rough: CGFloat) -> SCNMaterial {
        let m = SCNMaterial()
        m.lightingModel = .physicallyBased
        m.diffuse.contents = color
        m.metalness.contents = metal
        m.roughness.contents = rough
        return m
    }

    static func geometry(_ verts: [SCNVector3], _ idx: [Int32], _ mat: SCNMaterial) -> SCNGeometry {
        var normals = [SIMD3<Float>](repeating: .zero, count: verts.count)
        var k = 0
        while k < idx.count {
            let ia = Int(idx[k]), ib = Int(idx[k + 1]), ic = Int(idx[k + 2])
            let pa = SIMD3<Float>(Float(verts[ia].x), Float(verts[ia].y), Float(verts[ia].z))
            let pb = SIMD3<Float>(Float(verts[ib].x), Float(verts[ib].y), Float(verts[ib].z))
            let pc = SIMD3<Float>(Float(verts[ic].x), Float(verts[ic].y), Float(verts[ic].z))
            let n = simd_cross(pb - pa, pc - pa)
            if simd_length(n) > 0.0001 { normals[ia] += n; normals[ib] += n; normals[ic] += n }
            k += 3
        }
        for i in normals.indices {
            let l = simd_length(normals[i])
            normals[i] = l > 0.0001 ? normals[i] / l : SIMD3<Float>(0, 1, 0)
        }
        let srcV = SCNGeometrySource(vertices: verts)
        let srcN = SCNGeometrySource(normals: normals.map { SCNVector3($0.x, $0.y, $0.z) })
        let srcT = SCNGeometrySource(textureCoordinates: verts.map { CGPoint(x: CGFloat($0.x) / 10, y: CGFloat($0.z) / 14) })
        let element = SCNGeometryElement(indices: idx, primitiveType: .triangles)
        let geo = SCNGeometry(sources: [srcV, srcN, srcT], elements: [element])
        geo.materials = [mat]
        return geo
    }

    static func wordmark(_ text: String, kern: CGFloat, color: NSColor) -> NSImage? {
        let font = NSFont.systemFont(ofSize: 40, weight: .regular)
        let attrs: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: color, .kern: kern]
        let str = text as NSString
        let ts = str.size(withAttributes: attrs)
        let size = NSSize(width: ceil(ts.width) + 8, height: ceil(ts.height) + 8)
        let image = NSImage(size: size)
        image.lockFocus()
        NSColor.clear.setFill()
        NSRect(origin: .zero, size: size).fill()
        str.draw(at: NSPoint(x: 4, y: 4), withAttributes: attrs)
        image.unlockFocus()
        return image
    }
}
