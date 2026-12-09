//
//  ScrollBarStyle.swift
//  AlienMAC
//
//  强制面板内滚动条常驻可见：SwiftUI 的 ScrollView 跟随系统自动隐藏，
//  这里递归到底层 NSScrollView 把垂直滚动条固定为 legacy 常显样式，横向仍保持隐藏。
//

import AppKit

enum ScrollBarStyle {

    /// 递归遍历视图层级，调整每个 NSScrollView 的滚动条显隐与样式。
    static func applyPersistent(to view: NSView) {
        for sub in view.subviews {
            if let scrollView = sub as? NSScrollView {
                // 垂直常驻：legacy 固定轨道，静止时滑块与轨道都不收起
                scrollView.hasVerticalScroller = true
                scrollView.verticalScroller?.controlSize = .small
                // 横向保持隐藏（内容多为横向胶囊/标签，不需要条）
                scrollView.hasHorizontalScroller = false
                scrollView.scrollerStyle = .legacy
            }
            applyPersistent(to: sub)
        }
    }

    /// 对指定窗口的内容视图整体套用。
    static func applyPersistent(to window: NSWindow?) {
        guard let content = window?.contentView else { return }
        applyPersistent(to: content)
    }

    /// 对当前所有窗口套用，兜底覆盖后懒加载出来的滚动区。
    static func applyPersistentToAllWindows() {
        for window in NSApp.windows {
            applyPersistent(to: window)
        }
    }
}
