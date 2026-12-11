//
//  PlayerStaticServer.swift
//  AlienMAC
//
//  本地静态文件服务：把 App 内嵌的播放器资源（Resources/player）经 127.0.0.1
//  暴露给 WKWebView。file:// 页面 fetch 本地 JSON 会被 WebKit 的同源/CORS 策略拦，
//  走本地 http 后运行环境与博客 demo 一致，播放器 JS 零改动。
//

import Foundation
import Network

final class PlayerStaticServer {

    static let shared = PlayerStaticServer()

    private var listener: NWListener?
    private let queue = DispatchQueue(label: "com.alienmac.player-static")
    private(set) var port: UInt16 = 0

    private init() {}

    /// 启动监听；重复调用安全。
    func start() {
        guard listener == nil else { return }
        do {
            let params = NWParameters.tcp
            params.allowLocalEndpointReuse = true
            let listener = try NWListener(using: params, on: .any)
            listener.stateUpdateHandler = { [weak self] state in
                guard let self = self else { return }
                if case .ready = state {
                    self.listener = listener
                    self.port = listener.port?.rawValue ?? 0
                }
            }
            listener.newConnectionHandler = { [weak self] conn in
                self?.handle(conn)
            }
            listener.start(queue: queue)
            self.listener = listener
        } catch {
            // 端口拿不到不影响主程序，播放器只是开不出来
        }
    }

    /// WebView 要加载的入口页地址。
    var entryURL: URL? {
        guard port != 0 else { return nil }
        return URL(string: "http://127.0.0.1:\(port)/index.html")
    }

    // MARK: - 连接处理

    private final class Conn {
        let nw: NWConnection
        var buffer = Data()
        init(nw: NWConnection) { self.nw = nw }
    }

    private func handle(_ nw: NWConnection) {
        let conn = Conn(nw: nw)
        nw.start(queue: queue)
        receive(conn)
    }

    private func receive(_ conn: Conn) {
        conn.nw.receive(minimumIncompleteLength: 1, maximumLength: 64 * 1024) { [weak self] data, _, _, error in
            guard let self = self else { return }
            if let data = data { conn.buffer.append(data) }
            if error != nil { conn.nw.cancel(); return }
            // 等请求头到 "\r\n\r\n"
            guard let headerEnd = conn.buffer.firstRange(of: Data("\r\n\r\n".utf8)) else {
                self.receive(conn); return
            }
            let head = String(data: conn.buffer.prefix(headerEnd.lowerBound), encoding: .utf8) ?? ""
            self.serve(conn, head: head)
        }
    }

    private func serve(_ conn: Conn, head: String) {
        let lines = head.components(separatedBy: "\r\n")
        guard let requestLine = lines.first else { return close(conn) }
        let parts = requestLine.components(separatedBy: " ")
        guard parts.count >= 2, parts[0] == "GET" else { return notFound(conn) }
        let rawPath = parts[1].components(separatedBy: "?").first ?? "/"
        serveFile(conn, path: rawPath)
    }

    /// 资源根目录候选：优先保留 `player/` 层级的布局；打包若把资源拍平到
    /// Resources 根，则回退根目录按文件名查找。两种布局都能命中。
    private var resourceRoots: [URL] {
        guard let res = Bundle.main.resourceURL else { return [] }
        return [res.appendingPathComponent("player"), res]
    }

    private func serveFile(_ conn: Conn, path: String) {
        let name = path == "/" ? "index.html" : String(path.dropFirst())
        // 禁止目录穿越：拆分量再拼回，去掉任何 ../ 段
        let segments = name.components(separatedBy: "/").filter { $0 != "" && $0 != "." && $0 != ".." }
        guard let baseName = segments.last, !segments.isEmpty else { return notFound(conn) }

        var fileURL: URL?
        for root in resourceRoots {
            // 1) 保留层级：按完整相对路径拼接
            let full = segments.reduce(root) { $0.appendingPathComponent($1) }
            if (try? Data(contentsOf: full)) != nil { fileURL = full; break }
            // 2) 扁平布局：子目录被拍平到根，按文件名回退查找
            let flat = root.appendingPathComponent(baseName)
            if (try? Data(contentsOf: flat)) != nil { fileURL = flat; break }
        }
        guard let fileURL = fileURL,
              let data = try? Data(contentsOf: fileURL) else { return notFound(conn) }
        let type = Self.mime(of: fileURL.pathExtension)
        var head = "HTTP/1.1 200 OK\r\n"
        head += "Content-Type: \(type)\r\n"
        head += "Content-Length: \(data.count)\r\n"
        head += "Cache-Control: no-cache\r\n"
        head += "Access-Control-Allow-Origin: *\r\n"
        head += "Connection: close\r\n\r\n"
        var packet = Data(head.utf8)
        packet.append(data)
        conn.nw.send(content: packet, completion: .contentProcessed { [weak self] _ in
            self?.close(conn)
        })
    }

    private func notFound(_ conn: Conn) {
        let body = Data("not found".utf8)
        var head = "HTTP/1.1 404 Not Found\r\n"
        head += "Content-Type: text/plain\r\n"
        head += "Content-Length: \(body.count)\r\n"
        head += "Connection: close\r\n\r\n"
        var packet = Data(head.utf8)
        packet.append(body)
        conn.nw.send(content: packet, completion: .contentProcessed { [weak self] _ in
            self?.close(conn)
        })
    }

    private func close(_ conn: Conn) {
        conn.nw.cancel()
    }

    private static func mime(of ext: String) -> String {
        switch ext.lowercased() {
        case "html": return "text/html; charset=utf-8"
        case "css":  return "text/css; charset=utf-8"
        case "js":   return "application/javascript; charset=utf-8"
        case "json": return "application/json; charset=utf-8"
        case "webp": return "image/webp"
        case "png":  return "image/png"
        case "svg":  return "image/svg+xml"
        case "mp3":  return "audio/mpeg"
        case "ico":  return "image/x-icon"
        default:     return "application/octet-stream"
        }
    }
}
