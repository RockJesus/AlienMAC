//
//  PlayerWebView.swift
//  AlienMAC
//
//  左下角迷你播放器：WKWebView 加载本地静态服务上的博客播放器页面。
//  外壳透明，只透出播放器自绘的唱片 / 玻璃卡，不显示网页背景与滚动条。
//  卡片展开 / 折叠高度不一：前端定时测量卡片包围盒并回传，Swift 侧据此
//  调整 WebView 视口高度，避免展开态玻璃卡被上沿裁切。
//

import SwiftUI
import WebKit

struct PlayerWebView: NSViewRepresentable {

    /// 视口高度（含卡片底部 22px 偏移），由前端上报的卡片高度驱动。
    @Binding var height: CGFloat

    func makeCoordinator() -> Coordinator { Coordinator(height: $height) }

    func makeNSView(context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        config.preferences.javaScriptCanOpenWindowsAutomatically = false
        let controller = WKUserContentController()
        controller.add(context.coordinator, name: "rjPlayer")
        config.userContentController = controller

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

    final class Coordinator: NSObject, WKNavigationDelegate, WKScriptMessageHandler {
        weak var webView: WKWebView?
        private var retryCount = 0
        private var height: Binding<CGFloat>

        init(height: Binding<CGFloat>) {
            self.height = height
        }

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
            injectMeasureScript(into: webView)
            // 歌单是异步拉取（线上 288KB，冷回源可能十几秒），分两次回读 DOM 状态到系统日志
            let probe: () -> Void = {
                webView.evaluateJavaScript(
                    "(function(){var ap=document.querySelector('.aplayer');var cur=(ap&&ap.querySelector('.aplayer-title'))?ap.querySelector('.aplayer-title').textContent:'';return JSON.stringify({aplayers:document.querySelectorAll('.aplayer').length, listTitles:document.querySelectorAll('.aplayer-list-title').length, current:cur, ap:window.APlayer?'ok':'no'})})()"
                ) { result, err in
                    if let s = result as? String { NSLog("[player-web] 状态 %@", s) }
                    else if let e = err { NSLog("[player-web] 回读失败 %@", e.localizedDescription) }
                }
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 2.0, execute: probe)
            DispatchQueue.main.asyncAfter(deadline: .now() + 8.0, execute: probe)
        }

        /// 注入定时测量脚本：把卡片（容器 + 列表 + 控制行）的包围盒高度回传原生侧。
        private func injectMeasureScript(into web: WKWebView) {
            let js = """
            (function(){
              function measure(){
                var ap=document.querySelector('.aplayer');
                if(!ap) return null;
                var els=[ap];
                var l=ap.querySelector('.aplayer-list'); if(l)els.push(l);
                var r=ap.querySelector('.rj-pl'); if(r)els.push(r);
                var eq=ap.querySelector('.rj-pl-eq'); if(eq)els.push(eq);
                var d=ap.querySelector('.rj-pl-disc'); if(d)els.push(d);
                var top=1e9,bot=-1e9,left=1e9,right=-1e9,ok=false;
                els.forEach(function(el){var b=el.getBoundingClientRect(); if(b.height>1&&b.width>1){ok=true;top=Math.min(top,b.top);bot=Math.max(bot,b.bottom);left=Math.min(left,b.left);right=Math.max(right,b.right);}});
                if(!ok) return null;
                return {w:Math.ceil(right-left), h:Math.ceil(bot-top)};
              }
              var last=-1;
              window.__rjMeasure=function(){
                var m=measure();
                if(m && (m.h!==last)){ last=m.h; window.webkit.messageHandlers.rjPlayer.postMessage(m); }
              };
              setInterval(window.__rjMeasure, 400);
              window.__rjMeasure();
            })();
            """
            web.evaluateJavaScript(js, completionHandler: nil)
        }

        func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
            guard let body = message.body as? [String: Any],
                  let h = body["h"] as? NSNumber else { return }
            let cardHeight = CGFloat(h.doubleValue)
            guard cardHeight > 20 else { return }
            // 卡片 fixed bottom:22，四周留足余量包住频谱环外溢与发光阴影，避免顶部/侧边被裁
            let viewHeight = cardHeight + 32
            DispatchQueue.main.async {
                if abs(self.height.wrappedValue - viewHeight) > 2 {
                    self.height.wrappedValue = viewHeight
                    NSLog("[player-web] 视口高度 %.0f（卡片 %.0f）", viewHeight, cardHeight)
                }
            }
        }
    }
}
