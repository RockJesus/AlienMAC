//
//  SendspinPanel.swift
//  AlienMAC
//
//  Sendspin 网络扬声器面板：服务器发现、连接/配对状态、配对 token 展示复制、直通标注。
//  内嵌主界面，不弹独立窗口。
//

import SwiftUI
import AppKit
import CoreAudio

struct SendspinPanel: View {

    @ObservedObject private var client = SendspinClient.shared
    @ObservedObject private var discovery = SendspinDiscovery()
    @ObservedObject private var audio = SendspinAudioEngine.shared

    @State private var copiedToken = false
    @State private var manualAddress = ""

    /// 作为视觉页二级 tab 内嵌时不再自套 ScrollView
    var inline: Bool = false

    var body: some View {
        Group {
            if inline {
                contentBody
                    .padding(.horizontal, PanelMetrics.pagePadding)
                    .padding(.top, 4)
                    .padding(.bottom, PanelMetrics.bottomInset)
            } else {
                ScrollView {
                    contentBody.padding(PanelMetrics.pagePadding)
                }
                .panelScrollGutter()
            }
        }
        .onAppear { discovery.start() }
        .onDisappear { discovery.stop() }
    }

    private var contentBody: some View {
        VStack(alignment: .leading, spacing: PanelMetrics.cardSpacing) {
            statusCard
            pairingCard
            serversCard
        }
    }

    // MARK: - 状态

    private var statusCard: some View {
        VStack(alignment: .leading, spacing: PanelMetrics.innerSpacing) {
            HStack {
                Text("网络扬声器").font(.system(size: 13, weight: .semibold))
                Spacer()
                Text(client.statusText)
                    .font(.system(size: 11))
                    .foregroundColor(.secondary)
            }
            infoRow("服务器", client.serverName ?? "—")
            infoRow("链路", audio.bitPerfect ? "bit-perfect 直通" : "非直通（设备格式不匹配）")
            infoRow("格式", audio.activeFormat ?? "—")
            infoRow("时钟样本", "\(client.timeSampleCount)")
            infoRow("角色", client.activeRoles.joined(separator: ", ").isEmpty ? "—" : client.activeRoles.joined(separator: ", "))

            HStack(spacing: 10) {
                Text("输出设备").font(.system(size: 11)).foregroundColor(.secondary).frame(width: 64, alignment: .leading)
                Picker("", selection: $audio.outputDeviceID) {
                    Text("跟随系统默认").tag(AudioDeviceID(0))
                    ForEach(SendspinAudioEngine.listOutputDevices()) { d in
                        Text("\(d.name) · \(Int(d.sampleRate))Hz").tag(d.id)
                    }
                }
                .pickerStyle(.menu)
                .font(.system(size: 11))
                Spacer()
            }
            .onChange(of: audio.outputDeviceID) { newID in
                audio.setOutputDevice(newID)
                audio.rebindIfRunning()
            }

            HStack(spacing: 10) {
                Button {
                    audio.setMuted(!audio.muted)
                } label: {
                    Image(systemName: audio.muted ? "speaker.slash.fill" : "speaker.fill")
                        .font(.system(size: 12))
                }
                .buttonStyle(.plain)
                .foregroundColor(audio.muted ? .secondary : .cyan)
                Slider(value: Binding(
                    get: { Double(audio.volume) },
                    set: { audio.setVolume(Int($0.rounded())) }
                ), in: 0...100)
                Text("\(audio.volume)")
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundColor(.secondary)
                    .frame(width: 28, alignment: .trailing)
            }

            if client.state != .idle && client.state != .closed {
                PanelPillButton(title: "断开", icon: "xmark", kind: .plain) {
                    client.disconnect()
                }
            }
        }
        .panelCard()
    }

    // MARK: - 配对 token

    private var pairingCard: some View {
        VStack(alignment: .leading, spacing: PanelMetrics.innerSpacing) {
            Text("配对 token").font(.system(size: 13, weight: .semibold))
            Text("在 Music Assistant 服务器端录入以下 token，即可把本机与服务器配对。token 即凭据，请勿外泄。")
                .font(.system(size: 11))
                .foregroundColor(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 8) {
                Text(client.pairingToken)
                    .font(.system(size: 11, design: .monospaced))
                    .textSelection(.enabled)
                Spacer()
                Button {
                    let pb = NSPasteboard.general
                    pb.clearContents()
                    pb.setString(client.pairingToken, forType: .string)
                    copiedToken = true
                } label: {
                    Image(systemName: copiedToken ? "checkmark" : "doc.on.doc")
                        .font(.system(size: 11))
                }
                .buttonStyle(.plain)
                .foregroundColor(copiedToken ? .green : .cyan)
            }
        }
        .panelCard()
    }

    // MARK: - 服务器发现

    private var serversCard: some View {
        VStack(alignment: .leading, spacing: PanelMetrics.innerSpacing) {
            HStack {
                Text("发现的服务器").font(.system(size: 13, weight: .semibold))
                Spacer()
                if discovery.isSearching {
                    ProgressView().controlSize(.small)
                }
            }
            // 手动直连：mDNS 发现失败时可直接填地址绕过浏览
            HStack(spacing: 8) {
                TextField("192.168.1.21:8927", text: $manualAddress)
                    .textFieldStyle(.roundedBorder)
                    .font(.system(size: 11, design: .monospaced))
                PanelPillButton(title: "直连", icon: "link", kind: .primary) {
                    connectManual()
                }
            }
            if discovery.endpoints.isEmpty {
                Text("局域网暂无 Sendspin 服务器").font(.system(size: 11)).foregroundColor(.secondary)
            } else {
                ForEach(discovery.endpoints) { endpoint in
                    Button {
                        client.connect(endpoint)
                    } label: {
                        HStack(spacing: 10) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(endpoint.name).font(.system(size: 12, weight: .medium))
                                Text("\(endpoint.host):\(endpoint.port)")
                                    .font(.system(size: 10, design: .monospaced))
                                    .foregroundColor(.secondary)
                            }
                            Spacer()
                            if client.serverID != nil && client.endpointID == endpoint.id {
                                Image(systemName: "checkmark.circle.fill").foregroundColor(.cyan)
                            }
                        }
                        .padding(.vertical, 6)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
            }
        }
        .panelCard()
    }

    // MARK: - 手动直连

    private func connectManual() {
        guard let endpoint = SendspinEndpoint.parse(manualAddress) else { return }
        client.connect(endpoint)
    }


    private func infoRow(_ label: String, _ value: String) -> some View {
        HStack(spacing: 10) {
            Text(label).font(.system(size: 11)).foregroundColor(.secondary).frame(width: 64, alignment: .leading)
            Text(value).font(.system(size: 11))
            Spacer()
        }
    }
}
