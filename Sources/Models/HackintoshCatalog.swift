//
//  HackintoshCatalog.swift
//  AlienMAC
//
//  黑苹果机型 EFI 引导目录：机型 → 仓库目录 / EFI 文件。
//  数据源为打包进 App 的 Resources/HackintoshCatalog.json（快照自
//  RockJesus/Alienware-Hackintosh-Apple-MacOS 仓库），离线可用；
//  下载链接在运行时按仓库常规 URL 拼装。
//

import Foundation
import Combine

struct HackintoshFile: Codable, Identifiable {
    let name: String
    let path: String
    var id: String { path }
}

struct HackintoshModel: Codable, Identifiable {
    let name: String
    let folder: String
    let files: [HackintoshFile]
    var id: String { folder }
}

private struct HackintoshCatalogFile: Codable {
    let repo: String
    let branch: String
    let laptops: [HackintoshModel]
    let desktops: [HackintoshModel]
    let extra: [HackintoshModel]
}

final class HackintoshCatalog: ObservableObject {
    static let shared = HackintoshCatalog()

    let repo: String
    let branch: String
    let laptops: [HackintoshModel]
    let desktops: [HackintoshModel]
    let extra: [HackintoshModel]

    private var base: String { "https://github.com/\(repo)" }

    private init() {
        var parsed: HackintoshCatalogFile?
        if let url = Bundle.main.url(forResource: "HackintoshCatalog", withExtension: "json"),
           let data = try? Data(contentsOf: url) {
            parsed = try? JSONDecoder().decode(HackintoshCatalogFile.self, from: data)
        } else {
            NSLog("AlienMAC 黑苹果目录未找到 HackintoshCatalog.json")
        }
        let file = parsed
        repo = file?.repo ?? "RockJesus/Alienware-Hackintosh-Apple-MacOS"
        branch = file?.branch ?? "master"
        laptops = file?.laptops ?? []
        desktops = file?.desktops ?? []
        extra = file?.extra ?? []
        NSLog("AlienMAC 黑苹果目录：笔记本 \(laptops.count) / 台式 \(desktops.count) / 工具 \(extra.count)")
    }

    private func encode(_ value: String) -> String {
        value.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? value
    }

    var repoURL: URL? { URL(string: base) }

    func folderURL(_ model: HackintoshModel) -> URL? {
        URL(string: "\(base)/tree/\(branch)/\(encode(model.folder))")
    }

    func fileURL(_ file: HackintoshFile) -> URL? {
        URL(string: "\(base)/raw/\(branch)/\(encode(file.path))")
    }
}
