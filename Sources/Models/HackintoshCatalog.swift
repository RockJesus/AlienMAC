//
//  HackintoshCatalog.swift
//  AlienMAC
//
//  黑苹果机型 EFI 引导目录：机型 → 仓库目录 / EFI 文件；以及推荐的引导 / 补丁工具。
//  机型清单快照自打包进 App 的 Resources/HackintoshCatalog.json，离线可用；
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

/// 引导类型：OpenCore / Clover（已过时）/ 未标注
enum BootKind: Equatable {
    case oc, clover, unknown
}

/// 页内固定推荐工具（GitHub 链接），不随机型快照走
struct HackintoshTool: Identifiable {
    let id: String
    let name: String
    let title: String
    let desc: String
    let url: URL
    let tag: String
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

    /// 推荐引导 / 补丁工具
    let tools: [HackintoshTool]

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

        tools = [
            HackintoshTool(
                id: "oclp",
                name: "OCLP",
                title: "OpenCore Legacy Patcher",
                desc: "旧机型补丁推荐，OpenCore 系补丁工具",
                url: URL(string: "https://github.com/dortania/OpenCore-Legacy-Patcher")!,
                tag: "推荐"
            ),
            HackintoshTool(
                id: "1401",
                name: "1401",
                title: "Windows 制作 macOS 安装盘",
                desc: "在 Windows 上检测硬件、生成 OpenCore EFI 与安装 U 盘",
                url: URL(string: "https://github.com/nullmoth/1401")!,
                tag: "推荐"
            ),
            HackintoshTool(
                id: "opencore",
                name: "OpenCore",
                title: "OpenCorePkg 引导器",
                desc: "OpenCore 官方引导包，新装机优先使用",
                url: URL(string: "https://github.com/acidanthera/OpenCorePkg")!,
                tag: "OC"
            ),
            HackintoshTool(
                id: "nvdrv",
                name: "N 卡驱动",
                title: "NVIDIA Metal 驱动",
                desc: "GeForce 显卡在 macOS Sequoia 的 Metal 驱动，Turing 及以后 N 卡",
                url: URL(string: "https://github.com/nullmoth/nvidia-macos-driver")!,
                tag: "驱动"
            ),
        ]
        NSLog("AlienMAC 黑苹果目录：笔记本 \(laptops.count) / 台式 \(desktops.count) / 工具 \(extra.count) / 推荐工具 \(tools.count)")
    }

    /// 按文件名 / 目录名判断引导类型；Clover 已过时，单独标出
    static func bootKind(name: String, folder: String) -> BootKind {
        let s = (name + " " + folder).lowercased()
        if s.contains("clover") { return .clover }
        let tokens = s.split(whereSeparator: { $0 == "-" || $0 == "_" || $0 == "." || $0 == " " })
        let isOC = tokens.contains { t in
            t == "oc" || t == "opencore" ||
            (t.hasPrefix("oc") && t.dropFirst(2).allSatisfy(\.isNumber)) ||
            (t.hasPrefix("opencore") && t.dropFirst(8).allSatisfy(\.isNumber))
        }
        if isOC { return .oc }
        return .unknown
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
