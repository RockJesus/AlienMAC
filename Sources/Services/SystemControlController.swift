//
//  SystemControlController.swift
//  AlienMAC
//
//  用户态系统音量 / 内屏亮度主动控制（不经过 Fn 物理键）。
//
//  硬约束（对齐音频历史结论）：
//  · 音量只读写「系统当前默认输出设备」的主通道标量，绝不切换、不锁定输出设备；
//    数字光纤 / Loopback 这类不支持软件音量的设备，探测到不可写就隐藏音量控件。
//  · 亮度只读内屏 AppleBacklightDisplay 的背光归一化值；写通路在黑苹果上按探测结果开放，
//    探测不到背光节点时不展示亮度控件。
//

import Foundation
import AudioToolbox
import AppKit
import IOKit

final class SystemControlController: ObservableObject {

    static let shared = SystemControlController()

    // MARK: - 对外状态

    /// 音量 0...1（线性标量，非感知响度）
    @Published private(set) var volume: Double = 0
    @Published private(set) var muted: Bool = false
    /// 默认输出设备是否支持软件音量
    @Published private(set) var volumeSupported: Bool = false
    @Published private(set) var volumeDeviceName: String?

    /// 内屏亮度 0...1（按 bklt 量程归一化）
    @Published private(set) var brightness: Double = 0
    /// 是否探测到可读取的内屏背光节点
    @Published private(set) var brightnessSupported: Bool = false

    private let step: Double = 0.05

    /// kAudioHardwareServiceDeviceProperty_VirtualMainVolume('vmvc')：系统主音量标量。
    /// 黑苹果内置输出在设备通道级（kAudioDevicePropertyVolumeScalar）不暴露音量，
    /// 实测主通道虚拟主音量可读可写；该属性挂在当前默认输出设备上，跟随系统输出切换。
    private let virtualMainVolume: UInt32 = 0x766D7663

    private init() {
        refresh()
    }

    // MARK: - 刷新

    func refresh() {
        readVolume()
        readBrightness()
    }

    // MARK: - 音量（跟随系统默认输出，不切设备）

    /// 当前系统默认输出设备；0 = 取不到。
    private var defaultOutputDevice: AudioDeviceID {
        var devID = AudioDeviceID(0)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        let rc = AudioObjectGetPropertyData(AudioObjectID(UInt32(kAudioObjectSystemObject)),
                                             &addr, 0, nil, &size, &devID)
        return rc == noErr ? devID : AudioDeviceID(0)
    }

    private func readVolume() {
        let devID = defaultOutputDevice
        guard devID != 0 else {
            volumeSupported = false
            volumeDeviceName = nil
            return
        }

        var nameAddr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyDeviceNameCFString,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        var nameSize = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        var cfName: Unmanaged<CFString>?
        if AudioObjectGetPropertyData(devID, &nameAddr, 0, nil, &nameSize, &cfName) == noErr,
           let cfName {
            volumeDeviceName = cfName.takeUnretainedValue() as String
        } else {
            volumeDeviceName = nil
        }

        var volAddr = AudioObjectPropertyAddress(
            mSelector: virtualMainVolume,
            mScope: kAudioObjectPropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain)
        var volSize = UInt32(MemoryLayout<Float32>.size)
        var scalar = Float32(0)
        let volRC = AudioObjectGetPropertyData(devID, &volAddr, 0, nil, &volSize, &scalar)

        var muteAddr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyMute,
            mScope: kAudioObjectPropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain)
        var muteSize = UInt32(MemoryLayout<UInt32>.size)
        var mute: UInt32 = 0
        let muteRC = AudioObjectGetPropertyData(devID, &muteAddr, 0, nil, &muteSize, &mute)

        // 主音量标量取不到（纯数字输出 / 无音量通道）即判为不支持软件音量
        guard volRC == noErr else {
            volumeSupported = false
            return
        }
        volumeSupported = true
        volume = Double(scalar)
        muted = muteRC == noErr ? mute != 0 : false
    }

    private func writeVolume(_ scalar: Double) {
        let devID = defaultOutputDevice
        guard devID != 0 else { return }
        let clamped = Float32(min(1, max(0, scalar)))
        var volAddr = AudioObjectPropertyAddress(
            mSelector: virtualMainVolume,
            mScope: kAudioObjectPropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain)
        var value = clamped
        AudioObjectSetPropertyData(devID, &volAddr, 0, nil,
                                   UInt32(MemoryLayout<Float32>.size), &value)
        refresh()
    }

    func setVolume(_ value: Double) { writeVolume(value) }

    func increaseVolume() { writeVolume(volume + step) }
    func decreaseVolume() { writeVolume(volume - step) }

    func toggleMute() {
        let devID = defaultOutputDevice
        guard devID != 0 else { return }
        var muteAddr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyMute,
            mScope: kAudioObjectPropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain)
        let next: UInt32 = muted ? 0 : 1
        var value = next
        AudioObjectSetPropertyData(devID, &muteAddr, 0, nil,
                                   UInt32(MemoryLayout<UInt32>.size), &value)
        refresh()
    }

    // MARK: - 亮度（读内屏背光；写通路按探测结果开放）

    private func readBrightness() {
        var iterator: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault,
                                            IOServiceMatching("AppleBacklightDisplay"),
                                            &iterator) == KERN_SUCCESS else {
            brightnessSupported = false
            return
        }
        defer { IOObjectRelease(iterator) }

        let service = IOIteratorNext(iterator)
        guard service != 0 else {
            brightnessSupported = false
            return
        }
        defer { IOObjectRelease(service) }

        guard let params = IORegistryEntryCreateCFProperty(service, "IODisplayParameters" as CFString,
                                                            kCFAllocatorDefault, 0)?
                .takeRetainedValue() as? [String: Any],
              let backlight = params["bklt"] as? [String: Any],
              let value = backlight["value"] as? Double,
              let maxV = backlight["max"] as? Double, maxV > 0 else {
            brightnessSupported = false
            return
        }
        brightnessSupported = true
        brightness = min(1, max(0, value / maxV))
    }
}
