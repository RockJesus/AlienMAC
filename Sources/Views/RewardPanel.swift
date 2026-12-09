//
//  RewardPanel.swift
//  AlienMAC
//
//  右下角「打赏」浮层：并排展示微信与支付宝收款码，不弹独立窗口。
//

import SwiftUI
import AppKit

struct RewardPanel: View {
    @Binding var isOpen: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text("支持作者")
                    .font(.system(size: 13 * AppTheme.fontScale, weight: .semibold))
                Spacer()
                Button {
                    isOpen = false
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 9, weight: .bold))
                        .padding(5)
                        .background(Circle().fill(Color.white.opacity(0.08)))
                }
                .buttonStyle(.plain)
            }

            Text("如果这个 App 帮到你，欢迎请作者喝杯咖啡～")
                .font(.system(size: 10.5 * AppTheme.fontScale))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            HStack(spacing: 18) {
                rewardColumn(title: "微信", imageName: "reward_wx", accent: .green)
                rewardColumn(title: "支付宝", imageName: "reward_zfb", accent: .blue)
            }
            .frame(maxWidth: .infinity)

            Text("扫码付款，二维码长期有效，感谢支持。")
                .font(.system(size: 10 * AppTheme.fontScale))
                .foregroundStyle(.secondary)
        }
        .padding(14)
        .frame(width: 320)
        .background(
            RoundedRectangle(cornerRadius: 16)
                .fill(.ultraThinMaterial)
                .overlay(RoundedRectangle(cornerRadius: 16).stroke(Color.white.opacity(0.1)))
        )
        .shadow(color: .black.opacity(0.35), radius: 18, y: 8)
    }

    private func rewardColumn(title: String, imageName: String, accent: Color) -> some View {
        VStack(spacing: 8) {
            if let image = loadImage(imageName) {
                Image(nsImage: image)
                    .resizable()
                    .interpolation(.high)
                    .frame(width: 124, height: 124)
                    .background(Color.white)
                    .clipShape(RoundedRectangle(cornerRadius: 10))
                    .overlay(RoundedRectangle(cornerRadius: 10).stroke(Color.white.opacity(0.15), lineWidth: 1))
            }
            Text(title)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(accent)
        }
    }

    private func loadImage(_ name: String) -> NSImage? {
        guard let url = Bundle.main.url(forResource: name, withExtension: "png") else { return nil }
        return NSImage(contentsOf: url)
    }
}
