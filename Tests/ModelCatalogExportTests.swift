//
//  ModelCatalogExportTests.swift
//  AlienMAC
//  v2.7.6：逐键 LED 体检 / 机型导出 / 协议别名对照
//

import XCTest

final class ModelCatalogExportTests: XCTestCase {

    private lazy var catalog: ModelCatalog = {
        let bundle = Bundle(for: ModelCatalogExportTests.self)
        guard let url = bundle.url(forResource: "ModelCatalog", withExtension: "json"),
              let data = try? Data(contentsOf: url),
              let file = try? JSONDecoder().decode(ModelCatalogFile.self, from: data) else {
            fatalError("测试包里没有 ModelCatalog.json")
        }
        return ModelCatalog(file: file)
    }()

    /// 带逐键映射的机型（名字随 AWCC 补库会变，测试不写死）
    private var perKeyModel: ModelEntry {
        guard let m = catalog.models.max(by: { $0.perKeyCount < $1.perKeyCount }), m.hasPerKey else {
            fatalError("机型库里没有带逐键映射的机型")
        }
        return m
    }

    private func model(_ name: String) -> ModelEntry {
        guard let m = catalog.model(named: name) else {
            fatalError("机型库缺少 \(name)")
        }
        return m
    }

    // MARK: - 逐键 LED 体检

    func testPerKeyAuditIsSelfConsistent() {
        // 机型名会随 AWCC 补库变化，这里挑一款确有逐键映射的机器，
        // 校验体检结果自洽：引用数 ≥ 去重数，跨度 = 上界 − 下界 + 1，空洞数 = 跨度 − 去重数
        guard let m = catalog.models.first(where: { $0.hasPerKey }) else {
            return XCTFail("机型库里应当至少有一款带逐键映射的键盘")
        }
        let a = m.ledAudit
        XCTAssertGreaterThan(a.referenced, 0)
        XCTAssertGreaterThan(a.unique, 0)
        XCTAssertGreaterThanOrEqual(a.referenced, a.unique)
        XCTAssertEqual(a.span, a.maxIndex - a.minIndex + 1)
        XCTAssertEqual(a.gaps.count, a.span - a.unique)
        XCTAssertFalse(a.summary.isEmpty)
    }

    func testM18R2Audit() {
        let m = model("Alienware m18R2")
        let a = m.ledAudit
        XCTAssertEqual(a.unique, 119)
        XCTAssertEqual(a.maxIndex, 119)
        XCTAssertEqual(a.gaps.count, 1, "0–119 共 120 个位置，占用 119")
        XCTAssertTrue(a.summary.contains("索引 0–119"))
    }

    func testModelWithoutPerKeyHasEmptyAudit() {
        let m = model("Alienware 13")
        XCTAssertFalse(m.hasPerKey)
        XCTAssertTrue(m.ledAudit.isEmpty)
        XCTAssertEqual(m.ledAudit.unique, 0)
        XCTAssertTrue(m.ledAudit.summary.contains("没有逐键"))
    }

    // MARK: - 协议别名对照

    func testProtocolCoverageAfterAlias() {
        XCTAssertGreaterThan(catalog.withProtocolCount, 0, "应当有机型从 12 表拿到协议行")
        XCTAssertGreaterThan(catalog.protocolAliases.count, 0, "写法差异登记表不能为空")
        XCTAssertGreaterThanOrEqual(catalog.unmatchedProtocols.count, 0)
        XCTAssertLessThanOrEqual(catalog.withProtocolCount, catalog.models.count)
    }

    func testAliasedProtocolKeepsSourceAndBasis() {
        let m = model("Alienware x15/17R2")
        guard let p = m.protocolRule else { return XCTFail("x15/17R2 应有协议行") }
        XCTAssertEqual(p.tron, "APIv4")
        XCTAssertEqual(p.keyboard, "APIv5")
        XCTAssertNotNil(p.source)
        XCTAssertTrue(p.source == "Alienware x15R2" || p.source == "Alienware x17R2")
        XCTAssertTrue(p.basis?.contains("x15R2") ?? false, "依据必须写清是 11 表的合并行")
    }

    func testModelWithoutProtocolStaysEmpty() {
        let m = model("Dell G5 5515")
        XCTAssertNil(m.protocolRule)
        XCTAssertTrue(m.protocolText.contains("没有"))
    }

    // MARK: - 导出

    func testTSVShape() throws {
        let m = perKeyModel
        let tsv = ModelExport.tsv(m)
        let lines = tsv.components(separatedBy: "\n")
        XCTAssertTrue(lines.contains("索引\t灯区名\tLED数\t控制器"), "第一条表头")
        XCTAssertTrue(lines.contains("键ID\t键名\tLED索引"), "逐键表头")
        // 行数随灯区/逐键条数走，只锁结构：至少覆盖表头 + 每个灯区一行
        XCTAssertGreaterThanOrEqual(lines.count, 3 + m.zoneCount)
        XCTAssertEqual(lines.filter { $0.hasPrefix("键ID\t") }.count, 1, "逐键表头只能出现一次")
        XCTAssertTrue(lines.contains { $0.hasPrefix("0\t") }, "第一个灯区索引从 0 开始")
    }

    func testJSONRoundTrip() throws {
        let m = perKeyModel
        let data = try ModelExport.jsonData(m)
        let back = try JSONDecoder().decode(ModelEntry.self, from: data)
        XCTAssertEqual(back.name, m.name)
        XCTAssertEqual(back.zoneCount, m.zoneCount)
        XCTAssertEqual(back.keys.count, m.keys.count)
        XCTAssertEqual(back.zoneLedTotal, m.zoneLedTotal)
        XCTAssertEqual(back.ledAudit.unique, m.ledAudit.unique)
    }

    func testJSONAllModels() throws {
        let data = try ModelExport.jsonData(models: catalog.models, generatedAt: catalog.generatedAt)
        let doc = try JSONDecoder().decode(ModelCatalogExportFile.self, from: data)
        XCTAssertEqual(doc.schema, "alienmac.models.export/1")
        XCTAssertGreaterThan(doc.models.count, 100)
        XCTAssertGreaterThan(doc.models.reduce(0) { $0 + $1.zoneCount }, 1000)
    }

    func testExportFileNameIsPathSafe() {
        // 带斜杠、括号、空格的机型名必须被压成安全的文件名
        let tricky = catalog.models.filter { m in
            m.name.contains("/") || m.name.contains("(") || m.name.contains(" ")
        }
        XCTAssertFalse(tricky.isEmpty, "机型库里应当有名字带斜杠/括号的机器")
        for m in tricky.prefix(20) {
            let f = ModelExport.fileName(for: m)
            XCTAssertTrue(f.hasPrefix("AlienMAC-机型-"), "\(f)")
            XCTAssertFalse(f.contains("/"), "\(f) 不能带路径分隔符")
            XCTAssertFalse(f.contains("(") || f.contains(")"), "\(f) 不能带括号")
            XCTAssertFalse(f.contains(" "), "\(f) 不能带空格")
        }
    }

    // MARK: - 选区清单（v2.7.7）

    func testKeySelectionUnion() throws {
        let m = perKeyModel
        let first = m.keys[0]
        let data = try ModelExport.keySelection(m, keyIDs: [first.id], generatedAt: "2026-11-28")
        let doc = try JSONDecoder().decode(KeyLedSelectionFile.self, from: data)
        XCTAssertEqual(doc.schema, "alienmac.keyleds/1")
        XCTAssertEqual(doc.model, perKeyModel.name)
        XCTAssertEqual(doc.selected.count, 1)
        XCTAssertEqual(doc.ledIndices, first.leds.sorted())
        XCTAssertTrue(doc.sharedIndices.isEmpty)
        XCTAssertTrue(doc.note.contains("不是帧"), "导出物不能自称帧")
    }

    func testKeySelectionReportsSharedIndices() throws {
        let m = perKeyModel
        let k1 = m.keys[0], k2 = m.keys[1]
        let data = try ModelExport.keySelection(m, keyIDs: [k1.id, k2.id], generatedAt: "2026-11-28")
        let doc = try JSONDecoder().decode(KeyLedSelectionFile.self, from: data)
        let union = Set(k1.leds).union(Set(k2.leds)).sorted()
        XCTAssertEqual(doc.ledIndices, union)
        let overlap = Set(k1.leds).intersection(Set(k2.leds)).sorted()
        XCTAssertEqual(doc.sharedIndices, overlap)
        XCTAssertEqual(doc.selected.count, 2)
    }

    func testKeySelectionFileName() {
        let n = ModelExport.keySelectionFileName(for: perKeyModel)
        XCTAssertTrue(n.hasSuffix("-选区.json"), n)
    }

    // MARK: - 外部对照（v2.7.7）

    private func aliasRule() -> ExternalAliasRule {
        ExternalAliasRule(source: "Alienware Aurora R14", targets: ["Dell G5 5515"],
                          basis: "外部提交：Aurora R14 与 G5 5515 同为 APIv4 笔记本族",
                          tron: "APIv4", keyboard: "No", fan: "AMW1", note: nil)
    }

    func testExternalAliasOnlyFillsMissing() throws {
        let cat = catalog
        let before = cat.withProtocolCount
        XCTAssertEqual(cat.applyExternalAliases([aliasRule()]), 1)
        XCTAssertEqual(cat.withProtocolCount, before + 1)
        let m = try XCTUnwrap(cat.model(named: "Dell G5 5515"))
        XCTAssertEqual(m.protocolRule?.category, "外部对照")
        XCTAssertEqual(m.protocolRule?.tron, "APIv4")
        XCTAssertTrue((m.protocolRule?.basis ?? "").contains("未验证"))
        XCTAssertEqual(cat.builtInProtocolCount, before, "内置计数不能被外部对照算进去")
        // 再来一次不重复补
        XCTAssertEqual(cat.applyExternalAliases([aliasRule()]), 0)
        XCTAssertEqual(cat.externalAliases.count, 1)
    }

    func testExternalAliasFillsEmptyButNeverOverwritesBuiltIn() throws {
        let cat = catalog
        // 内置表里没有协议行的机型，外部对照可以补，但必须带「未验证」
        let blank = try XCTUnwrap(cat.models.first { $0.protocolRule == nil })
        let rule = ExternalAliasRule(source: "外部提交-空表机型", targets: [blank.name],
                                     basis: "外部提交", tron: "APIv4", keyboard: "APIv8", fan: "No", note: nil)
        XCTAssertEqual(cat.applyExternalAliases([rule]), 1)
        let filled = try XCTUnwrap(cat.model(named: blank.name)?.protocolRule)
        XCTAssertEqual(filled.category, "外部对照")
        XCTAssertTrue((filled.basis ?? "").contains("未验证"))
        // 已经有内置协议行的机型不能被外部改掉
        let builtIn = try XCTUnwrap(cat.models.first { $0.protocolRule?.category != "外部对照" && $0.protocolRule != nil })
        let before = builtIn.protocolRule
        let overwrite = ExternalAliasRule(source: "外部提交-覆盖测试", targets: [builtIn.name],
                                          basis: "覆盖测试", tron: "APIv0", keyboard: "No", fan: "WMI2", note: nil)
        XCTAssertEqual(cat.applyExternalAliases([overwrite]), 0)
        XCTAssertEqual(cat.model(named: builtIn.name)?.protocolRule, before)
    }

    // MARK: - v4 选灯试排（v2.7.8）

    func testSelectFrameChunking() {
        let m = perKeyModel
        let all = Array(Set(m.keys.flatMap { $0.leds })).sorted()
        XCTAssertGreaterThan(all.count, 28, "需要至少跨两帧的索引数才谈得上分包")
        let p = ModelExport.selectFramePreview(indices: all)
        let expectedFrames = (all.count + 27) / 28
        XCTAssertEqual(p.frames.count, expectedFrames, "\(all.count) 个索引按每帧 28 拆成 \(expectedFrames) 帧")
        XCTAssertEqual(p.frames[0].ids.count, min(28, all.count))
        XCTAssertEqual(p.frames.last?.ids.count, all.count - 28 * (expectedFrames - 1))
        XCTAssertFalse(p.oversized)
        XCTAssertTrue(p.note.contains("未在真机验证"))
        // 帧头：03 23 00 <count hi> <count lo>
        let b = p.frames[0].bytes
        XCTAssertEqual(b[0], 0x03)
        XCTAssertEqual(b[1], 0x23)
        XCTAssertEqual(b[2], 0x00)
        XCTAssertEqual(b[3], 0x00)
        XCTAssertEqual(b[4], 28)
        XCTAssertEqual(b[5], p.frames[0].ids[0])
        XCTAssertEqual(b.count, FXv4Codec.payloadLength, "v4 载荷固定 33 字节（5 字节头 + 28 个 LightID）")
    }

    func testSelectFrameSingleKey() {
        let m = perKeyModel
        let k = m.keys[0]
        let p = ModelExport.selectFramePreview(indices: k.leds)
        XCTAssertEqual(p.frames.count, 1)
        XCTAssertEqual(Int(p.frames[0].bytes[4]), k.leds.count)
        XCTAssertTrue(p.frames[0].hex.hasPrefix("03 23 00 00"))
    }

    func testSelectFrameEmptySelection() {
        let p = ModelExport.selectFramePreview(indices: [])
        XCTAssertTrue(p.frames.isEmpty)
        XCTAssertTrue(p.note.contains("没有选中"))
    }

    // MARK: - 对照模板（v2.7.8）

    func testAliasTemplateHasAllUnmatchedRowsAndEmptyTargets() throws {
        let data = try ModelExport.aliasTemplate(unmatched: catalog.unmatchedProtocols)
        let doc = try JSONDecoder().decode(ExternalAliasFile.self, from: data)
        XCTAssertEqual(doc.schema, "alienmac.aliases/1")
        XCTAssertEqual(doc.aliases.count, catalog.unmatchedProtocols.count)
        XCTAssertTrue(doc.aliases.allSatisfy { $0.targets.isEmpty }, "模板不能替用户猜机型")
        XCTAssertTrue((doc.note ?? "").contains("targets"))
        // 值要原样带出来，方便用户只填 targets
        let m17r1 = try XCTUnwrap(doc.aliases.first { $0.source == "Alienware m17R1" })
        XCTAssertEqual(m17r1.tron, "APIv4")
        XCTAssertEqual(m17r1.keyboard, "APIv4")
        XCTAssertEqual(m17r1.fan, "AMW1")
        // 未填 targets 的模板导入后什么都不改
        let cat = catalog
        XCTAssertEqual(cat.applyExternalAliases(doc.aliases), 0)
    }
}
