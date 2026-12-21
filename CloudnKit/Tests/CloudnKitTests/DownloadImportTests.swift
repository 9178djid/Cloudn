import XCTest
@testable import CloudnKit

/// 本地文件登记为已完成下载（网页录制保存用），不需要网络
final class DownloadImportTests: XCTestCase {
    var base: URL!

    override func setUpWithError() throws {
        base = FileManager.default.temporaryDirectory.appendingPathComponent("cloudn-import-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
    }

    override func tearDown() {
        if let base { try? FileManager.default.removeItem(at: base) }
    }

    func makeEngine() -> DownloadEngine {
        DownloadEngine(baseDirectory: base.appendingPathComponent("state"), downloadsDirectory: base.appendingPathComponent("dl")) {
            DownloadSettings(maxConcurrentTasks: 3, connectionsPerTask: 4, retryCount: 1)
        }
    }

    func testImportFinishedFileMovesIntoDownloads() async throws {
        let engine = makeEngine()
        let payload = Data("hello".utf8)
        let source = base.appendingPathComponent("rec.mp4")
        try payload.write(to: source)
        let item = try await engine.importFinishedFile(source, request: DownloadRequest(url: "https://example.com/page", fileName: "录制.mp4", source: "网页录制"))
        XCTAssertEqual(item.status, .completed)
        XCTAssertEqual(item.outputPath, "录制.mp4")
        XCTAssertEqual(item.totalBytes, Int64(payload.count))
        XCTAssertFalse(FileManager.default.fileExists(atPath: source.path))
        let saved = try XCTUnwrap(engine.fileURL(for: item))
        XCTAssertEqual(try Data(contentsOf: saved), payload)

        // 重名自动编号
        try payload.write(to: source)
        let second = try await engine.importFinishedFile(source, request: DownloadRequest(url: "", fileName: "录制.mp4"))
        XCTAssertEqual(second.outputPath, "录制 (1).mp4")
        let all = await engine.snapshot()
        XCTAssertEqual(all.count, 2)
    }

    func testImportMissingFileThrowsAndLeavesNoItem() async throws {
        let engine = makeEngine()
        let missing = base.appendingPathComponent("nope.mp4")
        do {
            _ = try await engine.importFinishedFile(missing, request: DownloadRequest(url: "", fileName: "x.mp4"))
            XCTFail("应当抛错")
        } catch {}
        let all = await engine.snapshot()
        XCTAssertTrue(all.isEmpty)
    }
}

/// 外部喂入任务（Telegram 文件）：登记进行中 → 进度 → 合并完成/失败/取消
extension DownloadImportTests {
    func testExternalLifecycleMergesIntoOneItem() async throws {
        let engine = makeEngine()
        let id = await engine.beginExternal(request: DownloadRequest(
            url: "https://t.me/example/1", fileName: "X.ipa", expectedSize: 100, source: "Telegram"))
        var items = await engine.snapshot()
        XCTAssertEqual(items.count, 1)
        XCTAssertEqual(items[0].status, .running)
        XCTAssertTrue(items[0].isExternal)
        await engine.updateExternal(id, received: 40, total: 100)
        await engine.updateExternal(id, received: 30, total: 100) // 只涨不退
        items = await engine.snapshot()
        XCTAssertEqual(items[0].receivedBytes, 40)
        // 暂停/继续对外部任务无效，不会被调度器当直链下载
        await engine.pause(id)
        await engine.resume(id)
        items = await engine.snapshot()
        XCTAssertEqual(items[0].status, .running)
        let source = base.appendingPathComponent("X.ipa")
        try Data(repeating: 7, count: 100).write(to: source)
        let done = try await engine.finishExternal(id, output: source, fileName: "X.ipa")
        XCTAssertEqual(done.status, .completed)
        XCTAssertEqual(done.outputPath, "X.ipa")
        items = await engine.snapshot()
        XCTAssertEqual(items.count, 1, "拉完合并进已登记的那条，不另建一条")
    }

    func testExternalFailAndCancel() async throws {
        let engine = makeEngine()
        let failedID = await engine.beginExternal(request: DownloadRequest(
            url: "", fileName: "a.ipa", expectedSize: 10, source: "Telegram"))
        await engine.failExternal(failedID, message: "下载已中断，请重新下载")
        var items = await engine.snapshot()
        XCTAssertEqual(items.first { $0.id == failedID }?.status, .failed)
        XCTAssertEqual(items.first { $0.id == failedID }?.errorMessage, "下载已中断，请重新下载")
        let cancelID = await engine.beginExternal(request: DownloadRequest(
            url: "", fileName: "b.ipa", expectedSize: 10, source: "Telegram"))
        await engine.removeExternal(cancelID)
        items = await engine.snapshot()
        XCTAssertNil(items.first { $0.id == cancelID })
        XCTAssertEqual(items.count, 1)
    }

    /// v1.4.22 双登记竞态：同一文件重复登记只一条；误标失败后文件
    /// 真到要复活合并；落盘合并中迟到的 fail 不许覆盖；没带 id 的
    /// 落盘按同名合并外部任务，不另建一条完成。
    func testExternalDuplicateBeginAndFailFinishRace() async throws {
        let engine = makeEngine()
        let request = DownloadRequest(url: "https://t.me/example/1", fileName: "X.ipa",
                                      expectedSize: 100, source: "Telegram")
        let id = await engine.beginExternal(request: request)
        let again = await engine.beginExternal(request: request)
        XCTAssertEqual(again, id, "同一文件只登记一条")
        var items = await engine.snapshot()
        XCTAssertEqual(items.count, 1)
        // 首报即满格是缓存旧状态：已下量保持 0、不进保存中（v1.4.23
        // 实测刚开始就 288/288 保存中）；真实进度后拉满也只算进度，
        // 保存中要等明确信号 markExternalSaving
        await engine.updateExternal(id, received: 100, total: 100)
        items = await engine.snapshot()
        XCTAssertEqual(items[0].receivedBytes, 0, "首报满格按未知忽略")
        XCTAssertEqual(items[0].status, .running)
        await engine.updateExternal(id, received: 40, total: 100)
        await engine.updateExternal(id, received: 100, total: 100)
        items = await engine.snapshot()
        XCTAssertEqual(items[0].receivedBytes, 100)
        XCTAssertEqual(items[0].status, .running, "进度拉满不推断保存中")
        await engine.markExternalSaving(id)
        items = await engine.snapshot()
        XCTAssertEqual(items[0].status, .merging)
        // 观察结束误标失败，随后文件真到：复活成完成
        await engine.failExternal(id, message: "下载已中断")
        let source = base.appendingPathComponent("X.ipa")
        try Data(repeating: 7, count: 100).write(to: source)
        let done = try await engine.finishExternal(id, output: source, fileName: "X.ipa")
        XCTAssertEqual(done.status, .completed)
        XCTAssertNil(done.errorMessage)
        items = await engine.snapshot()
        XCTAssertEqual(items.count, 1, "不留失败残留、不另建完成")
        // 已完成后再迟到 fail / 重复 finish 都不许改状态、不另建
        await engine.failExternal(id, message: "下载已中断")
        let dup = base.appendingPathComponent("X-dup.ipa")
        try Data(repeating: 7, count: 100).write(to: dup)
        _ = try await engine.finishExternal(id, output: dup, fileName: "X.ipa")
        items = await engine.snapshot()
        XCTAssertEqual(items.count, 1)
        XCTAssertEqual(items[0].status, .completed)
        XCTAssertFalse(FileManager.default.fileExists(atPath: dup.path), "重复临时文件删掉")
    }

    func testImportMergesSameNameExternalWithoutID() async throws {
        let engine = makeEngine()
        let id = await engine.beginExternal(request: DownloadRequest(
            url: "https://t.me/example/2", fileName: "Y.ipa", expectedSize: 50, source: "Telegram"))
        await engine.updateExternal(id, received: 50, total: 50)
        await engine.failExternal(id, message: "下载已中断")
        let source = base.appendingPathComponent("Y.ipa")
        try Data(repeating: 3, count: 50).write(to: source)
        let done = try await engine.importFinishedFile(source, request: DownloadRequest(
            url: "https://t.me/example/2", fileName: "Y.ipa", kind: .file, source: "Telegram"))
        XCTAssertEqual(done.id, id, "同名外部任务合并，不另建")
        XCTAssertEqual(done.status, .completed)
        let items = await engine.snapshot()
        XCTAssertEqual(items.count, 1)
    }

    func testBeginExternalClearsStaleFailedSameName() async throws {
        let engine = makeEngine()
        let request = DownloadRequest(url: "", fileName: "Z.ipa", expectedSize: 10, source: "Telegram")
        let first = await engine.beginExternal(request: request)
        await engine.failExternal(first, message: "下载已中断")
        let retry = await engine.beginExternal(request: request)
        XCTAssertNotEqual(retry, first)
        let items = await engine.snapshot()
        XCTAssertEqual(items.count, 1, "重试清掉失败残留")
        XCTAssertEqual(items[0].status, .running)
        XCTAssertEqual(items[0].receivedBytes, 0, "刚开始已下量为 0，不填满")
    }
}
