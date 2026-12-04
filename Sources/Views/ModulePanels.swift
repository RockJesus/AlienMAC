//
//  ModulePanels.swift
//  AlienMAC
//
//  TactX（宏键）面板。AlienFusion / AlienAdrenaline 两个面板已移除，
//  灯效页二级 tab 现为 AlienFX + 预设。
//

import AppKit
import SwiftUI

// MARK: - TactX

struct TactXPanel: View {
    @EnvironmentObject var viewModel: LightingViewModel

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("宏键槽位（TactX）")
                    .font(.system(size: 13.5 * AppTheme.fontScale, weight: .semibold))
                Spacer()
                Text("\(boundCount) / \(viewModel.macroBindingList.count) 已绑定")
                    .font(.system(size: 12 * AppTheme.fontScale))
                    .foregroundColor(.secondary)
            }

            Text("17 R4 左侧 Δ1–Δ5 与顶部宏键。这里定义每个键做什么，改完即时保存。")
                .font(.system(size: 12 * AppTheme.fontScale))
                .foregroundColor(Color.secondary.opacity(0.7))
                .fixedSize(horizontal: false, vertical: true)

            ForEach(viewModel.macroBindingList) { binding in
                macroRow(binding)
            }

            Text("物理按键在工具栏「外设」里抓取后绑定，绑好即按即生效；这里只负责定义每个槽位做什么，也可以用「测试」单独验证动作。")
                .font(.system(size: 11.5 * AppTheme.fontScale))
                .foregroundColor(Color.secondary.opacity(0.55))
                .fixedSize(horizontal: false, vertical: true)

        }
    }

    private var boundCount: Int {
        viewModel.macroBindingList.filter { $0.action != .none }.count
    }

    private func macroRow(_ binding: MacroBinding) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(MacroBinding.slotTitle(binding.slot))
                    .font(.system(size: 12.5 * AppTheme.fontScale, weight: .medium))
                if binding.hasPhysicalKey {
                    Text(binding.keyText)
                        .font(.system(size: 10.5 * AppTheme.fontScale, design: .monospaced))
                        .padding(.horizontal, 6).padding(.vertical, 2)
                        .background(Color.cyan.opacity(0.15), in: Capsule())
                        .foregroundColor(.cyan)
                }
                Spacer()
                Button("测试") { viewModel.testMacroBinding(binding) }
                    .buttonStyle(.plain)
                    .font(.system(size: 11.5 * AppTheme.fontScale))
                    .foregroundColor(.cyan)
                    .disabled(binding.action == .none)
            }

            HStack(spacing: 8) {
                Picker("", selection: Binding(
                    get: { binding.action },
                    set: { newValue in
                        viewModel.updateMacroBinding(slot: binding.slot, action: newValue,
                                                     target: binding.target,
                                                     systemCode: binding.systemAction)
                    }
                )) {
                    ForEach(MacroAction.allCases) { action in
                        Text(action.title).tag(action)
                    }
                }
                .labelsHidden()
                .frame(maxWidth: 130)

                switch binding.action {
                case .launchApp:
                    TextField("应用名或 Bundle ID", text: targetBinding(binding))
                        .textFieldStyle(.roundedBorder)
                case .openURL:
                    TextField("https://… 或文件路径", text: targetBinding(binding))
                        .textFieldStyle(.roundedBorder)
                case .runScript:
                    TextField("脚本路径", text: targetBinding(binding))
                        .textFieldStyle(.roundedBorder)
                case .system:
                    Picker("", selection: Binding(
                        get: { binding.systemAction },
                        set: { viewModel.updateMacroBinding(slot: binding.slot, action: .system,
                                                           target: binding.target, systemCode: $0) }
                    )) {
                        ForEach(MacroSystemAction.allCases) { action in
                            Text(action.title).tag(action)
                        }
                    }
                    .labelsHidden()
                case .none:
                    Text("选择动作后填写目标")
                        .font(.system(size: 11.5 * AppTheme.fontScale))
                        .foregroundColor(Color.secondary.opacity(0.5))
                }
            }
        }
        .padding(10)
        .background(Color.white.opacity(0.05), in: RoundedRectangle(cornerRadius: 8))
    }

    private func targetBinding(_ binding: MacroBinding) -> Binding<String> {
        Binding(
            get: { viewModel.macroBindings[binding.slot]?.target ?? "" },
            set: { viewModel.updateMacroBinding(slot: binding.slot, action: binding.action, target: $0,
                                               systemCode: binding.systemAction) }
        )
    }
}
