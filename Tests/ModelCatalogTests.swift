//
//  ModelCatalogTests.swift
//  AlienMACTests
//
//  v2.7.5：机型库数据与查询的纯逻辑测试（不碰 IOKit、不碰界面）。
//

import XCTest

final class ModelCatalogTests: XCTestCase {

    private func loadFile() throws -> ModelCatalogFile {
        let bundle = Bundle(for: ModelCatalogTests.self)
        let url = try XCTUnwrap(bundle.url(forResource: "ModelCatalog", withExtension: "json"),
                               "测试包里没有 ModelCatalog.json")
        let data = try Data(contentsOf: url)
        return try JSONDecoder().decode(ModelCatalogFile.self, from: data)
    }

    func testCatalogDecodes() throws {
        let file = try loadFile()
        XCTAssertEqual(file.schema, "alienmac.models/3")
        // 机型库会随 AWCC 数据补强持续增长，锁下限而不是锁死数字
        XCTAssertGreaterThan(file.models.count, 100, "机型表已补到百款以上")
        XCTAssertGreaterThan(file.models.reduce(0) { $0 + $1.zoneCount }, 1000, "灯区条数过少说明解析退化")
        XCTAssertGreaterThan(file.models.reduce(0) { $0 + $1.perKeyCount }, 100, "逐键条数过少说明解析退化")
    }

    func testAW510kPerKeyData() throws {
        let file = try loadFile()
        // 逐键数据要落在某款确实有逐键映射的键盘上，名字随补库会变，所以按能力挑
        let m = try XCTUnwrap(file.models.first { $0.hasPerKey && $0.keyLedTotal > 0 })
        XCTAssertGreaterThan(m.perKeyCount, 0)
        XCTAssertGreaterThan(m.zoneCount, 0)
        XCTAssertGreaterThan(m.keyLedTotal, 0)
        XCTAssertFalse(m.controllers.isEmpty, "有逐键映射就该有控制器记录")
    }

    func testModelWithoutPerKeyStaysEmpty() throws {
        let file = try loadFile()
        let m = try XCTUnwrap(file.models.first { $0.name == "Alienware 13" })
        XCTAssertFalse(m.hasPerKey, "没有逐键映射的机型不能造键位")
        XCTAssertEqual(m.perKeyCount, 0)
        XCTAssertEqual(m.ledIndexCeiling, 0)
    }

    func testLookupByController() throws {
        let file = try loadFile()
        let models = file.models
        let hits = models.filter { m in
            m.controllers.contains { ModelCatalog.normalizeHex($0.vid) == "187C" && ModelCatalog.normalizeHex($0.pid) == "0550" }
        }
        XCTAssertGreaterThan(hits.count, 4, "187C:0550 是多个机型的整机控制器")
    }

    func testUncoveredControllerIsHonest() throws {
        let file = try loadFile()
        // 本机 AW1517 是 187C:0530，v3 表里没有这条
        let note = ModelCatalog.coverageNote(in: file.models, vid: 0x187C, pid: 0x0530)
        XCTAssertTrue(note.contains("没有"), "表里没有就必须直说，不能拿相近 PID 顶上：\(note)")
        XCTAssertTrue(note.contains("同 VID"), "同 VID 不同 PID 要明确警告：\(note)")
        let none = ModelCatalog.coverageNote(in: file.models, vid: 0x1234, pid: 0x5678)
        XCTAssertTrue(none.contains("没有 1234:5678"))
    }

    func testHexNormalization() {
        XCTAssertEqual(ModelCatalog.normalizeHex("0x187c"), "187C")
        XCTAssertEqual(ModelCatalog.normalizeHex("04f2:"), "04F2")
        XCTAssertEqual(ModelCatalog.normalizeHex(" 0527 "), "0527")
        XCTAssertEqual(ModelCatalog.normalizeHex(""), "")
    }

    func testProtocolOnlyWhenTableMatches() throws {
        let file = try loadFile()
        // 协议规则只在 AWCC 12 表里确有该机型时才写，表里没有就留空
        let withRule = file.models.filter { $0.protocolRule != nil }
        let withoutRule = file.models.filter { $0.protocolRule == nil }
        XCTAssertFalse(withRule.isEmpty, "应当至少有一款机型的协议来自 12 表")
        XCTAssertFalse(withoutRule.isEmpty, "表里没有的机型不能凭空编协议")
        for m in withRule {
            XCTAssertFalse((m.protocolRule?.category ?? "").isEmpty, "\(m.name) 有协议规则就该有分类")
        }
        for m in withoutRule {
            XCTAssertNil(m.protocolRule?.keyboard, "\(m.name) 没有 12 表记录，不该有键盘协议")
        }
    }

    func testMissingFieldsFallback() throws {
        let json = """
        {"schema":"alienmac.models/3","source":"","provenance":"","generatedAt":"2026-11-28",
         "models":[{"name":"Test Model","typeCode":3,"controllers":[],"zones":[],"keys":[]}]}
        """
        let data = try XCTUnwrap(json.data(using: .utf8))
        let file = try JSONDecoder().decode(ModelCatalogFile.self, from: data)
        let m = try XCTUnwrap(file.models.first)
        XCTAssertEqual(m.zoneCount, 0)
        XCTAssertEqual(m.perKeyCount, 0)
        XCTAssertNil(m.protocolRule)
        XCTAssertFalse(m.hasPerKey)
    }
}
