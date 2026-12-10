//
//  PlayerWebView.swift
//  AlienMAC
//
//  左下角迷你播放器：WKWebView 加载本地静态服务上的博客播放器页面。
//  外壳透明，只透出播放器自绘的唱片 / 玻璃卡，不显示网页背景与滚动条。
//

import SwiftUI
import WebKit

struct PlayerWebView: NSViewRepresentable {

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        config.preferences.javaScriptCanOpenWindowsAutomatically = false
        let web = WKWebView(frame: .zero, configuration: config)
        // 透明背景：透出 App 主界面背景
        web.setValue(false, forKey: "drawsBackground")
        web.allowsBackForwardNavigationGestures = false
        web.navigationDelegate = context.coordinator
        context.coordinator.webView = web
        context.coordinator.scheduleLoad(on: web)
        return web
    }

    func updateNSView(_ nsView: WKWebView, context: Context) {}

    final class Coordinator: NSObject, WKNavigationDelegate {
        weak var webView: WKWebView?
        private var retryCount = 0

        /// 本地服务端口就绪是异步的：入口 URL 没出来就稍等重试，直到加载成功或超限。
        func scheduleLoad(on web: WKWebView) {
            guard let url = PlayerStaticServer.shared.entryURL else {
                guard retryCount < 20 else { return }
                retryCount += 1
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [weak self, weak web] in
                    guard let web = web else { return }
                    self?.scheduleLoad(on: web)
                }
                return
            }
            web.load(URLRequest(url: url))
        }

        func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
            NSLog("[player-web] didFail %@", error.localizedDescription)
        }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            NSLog("[player-web] didFinish %@", webView.url?.absoluteString ?? "?")
            // 初始化是异步拉歌单，延迟后回读一次 DOM 状态到系统日志，便于自检定位
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                webView.evaluateJavaScript(
                    "(function(){return JSON.stringify({aplayers: document.querySelectorAll('.aplayer').length, tracks: (window.APlayer&&'ap-ok')||'no-ap'})})()"
                ) { result, err in
                    if let s = result as? String { NSLog("[player-web] 状态 %@", s) }
                    else if let e = err { NSLog("[player-web] 回读失败 %@", e.localizedDescription) }
                }
            }
        }
    }
}
