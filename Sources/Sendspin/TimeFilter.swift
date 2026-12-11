//
//  TimeFilter.swift
//  AlienMAC
//
//  Sendspin 时钟同步：二维 Kalman 滤波器，跟踪 offset（server - client，µs）与 drift。
//  算法与参数严格按 spec §9.1（参考实现 github.com/Sendspin/time-filter）。
//

import Foundation

struct TimeFilterMeasurement {
    /// 客户端发送时刻（本地时钟，µs）
    let t1: Int64
    /// 服务器收到时刻（服务器时钟，µs）
    let t2: Int64
    /// 服务器发送时刻（服务器时钟，µs）
    let t3: Int64
    /// 客户端收到时刻（本地时钟，µs）
    let t4: Int64
}

final class SendspinTimeFilter {

    // MARK: 参数（spec §9.1.1）
    private let processStdDev: Double = 0.0
    private let driftProcessStdDev: Double = 1e-11
    private let forgetFactor: Double = 2.0
    private let adaptiveCutoff: Double = 3.0
    private let minSamples: Int = 100
    private let driftSignificanceThreshold: Double = 2.0
    private let maxErrorScale: Double = 0.5

    // MARK: 滤波器状态
    private var offset: Double = 0
    private var drift: Double = 0
    private var pOO: Double = .infinity
    private var pOD: Double = 0
    private var pDD: Double = 0
    private var lastUpdate: Int64 = 0
    private var count: Int = 0
    private var useDrift: Bool = false

    /// 已喂入的有效测量条数；player/source 激活后 count≥1 才发首个 client/state。
    var sampleCount: Int { count }
    var offsetEstimate: Double { offset }

    func reset() {
        offset = 0; drift = 0
        pOO = .infinity; pOD = 0; pDD = 0
        lastUpdate = 0; count = 0; useDrift = false
    }

    func update(_ m: TimeFilterMeasurement) {
        let measurement = Int64((m.t2 - m.t1 + m.t3 - m.t4) / 2)   // 整数截断
        let maxError = Int64(((m.t4 - m.t1) - (m.t3 - m.t2)) / 2)
        let timeAdded = m.t4

        // 1. 丢弃非单调 / 非正误差
        guard timeAdded > lastUpdate, maxError > 0 else { return }
        let dt = Double(timeAdded - lastUpdate)
        lastUpdate = timeAdded

        // 2. 测量方差
        let r = (maxErrorScale * Double(maxError)) * (maxErrorScale * Double(maxError))

        // 3. 首条
        if count == 0 {
            offset = Double(measurement)
            pOO = r
            drift = 0
            count = 1
            return
        }

        // 4. 第二条
        if count == 1 {
            drift = (Double(measurement) - offset) / dt
            pDD = (pOO + r) / (dt * dt)
            offset = Double(measurement)
            pOO = r
            count = 2
            return
        }

        // 5. 预测
        let offsetP = offset + drift * dt
        let pOOP = pOO + 2 * pOD * dt + pDD * dt * dt + processStdDev * processStdDev * dt
        let pODP = pOD + pDD * dt
        let pDDP = pDD + driftProcessStdDev * driftProcessStdDev * dt

        // 6. 残差与自适应遗忘
        let y = Double(measurement) - offsetP
        if count < minSamples {
            count += 1
        } else if abs(y) > adaptiveCutoff * Double(maxError) {
            let f = forgetFactor * forgetFactor
            pOO = pOOP * f; pOD = pODP * f; pDD = pDDP * f
        }

        // 7. 校正
        let S = pOOP + r
        let kO = pOOP / S
        let kD = pODP / S
        offset = offsetP + kO * y
        drift = drift + kD * y
        pOO = pOOP - kO * pOOP
        pOD = pODP - kD * pOOP
        pDD = pDDP - kD * pODP

        // 8. drift 显著性
        useDrift = drift * drift > driftSignificanceThreshold * driftSignificanceThreshold * pDD
    }

    // MARK: 时间换算

    /// 本地时钟 → 服务器时钟。
    func computeServerTime(_ tClient: Int64) -> Int64 {
        let d = useDrift ? drift : 0
        let v = offset + d * (Double(tClient) - Double(lastUpdate))
        return Int64((v >= 0 ? floor(v + 0.5) : ceil(v - 0.5))) + tClient
    }

    /// 服务器时钟 → 本地时钟（播放调度用）。
    func computeClientTime(_ tServer: Int64) -> Int64 {
        let d = useDrift ? drift : 0
        let v = (Double(tServer) - offset + d * Double(lastUpdate)) / (1 + d)
        return Int64(v >= 0 ? floor(v + 0.5) : ceil(v - 0.5))
    }
}
