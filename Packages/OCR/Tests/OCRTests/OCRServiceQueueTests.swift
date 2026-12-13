import Core
import CoreGraphics
import Foundation
import ImageIO
@testable import OCR
import Synchronization
import Testing
import UniformTypeIdentifiers

/// Paging fast through a manga: each page's OCR is asked for and dropped as the next comes.
/// Recognitions run one at a time, and one for a page paged past is never run (its full-size
/// picture never decoded and held).
@Suite struct OCRServiceQueueTests {
    final class Runs: Sendable {
        let state = Mutex((running: 0, most: 0, pages: [Int]()))
    }

    static func png() throws -> Data {
        let context = try #require(CGContext(data: nil, width: 8, height: 8, bitsPerComponent: 8, bytesPerRow: 0,
                                             space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        let image = try #require(context.makeImage())
        let data = NSMutableData()
        let destination = try #require(CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(destination, image, nil)
        CGImageDestinationFinalize(destination)
        return data as Data
    }

    @Test func pagingFastRunsOneAtATimeAndSkipsPagesPassed() async throws {
        let service = OCRService(cache: OCRCache(database: try AppDatabase.inMemory(), modelVersion: "test"),
                                 storeDirectory: FileManager.default.temporaryDirectory)
        let runs = Runs()
        await service.useRecognizer { image in
            runs.state.withLock { $0.running += 1; $0.most = max($0.most, $0.running) }
            defer { runs.state.withLock { $0.running -= 1 } }
            try await Task.sleep(for: .milliseconds(60))
            return (OCRPage(imageWidth: image.width, imageHeight: image.height, blocks: []), OCRTimings?.none)
        }
        let data = try Self.png()
        var tasks: [Task<Void, Never>] = []
        for page in 0..<5 {
            tasks.last?.cancel()   // the reader moves on to the next page
            tasks.append(Task {
                if (try? await service.page(chapterId: 1, page: page, imageData: data)) != nil {
                    runs.state.withLock { $0.pages.append(page) }
                }
            })
            try await Task.sleep(for: .milliseconds(5))
        }
        for task in tasks { await task.value }
        let state = runs.state.withLock { $0 }
        #expect(state.most == 1, "one recognition at a time")
        #expect(state.pages.last == 4, "the page reached is read")
        #expect(state.pages.count <= 2, "pages paged past aren't (at most the one already under way): \(state.pages)")
    }

    /// The reader leaves a page the downloader is also waiting for (reading a downloaded
    /// volume's text): the recognition goes on for the one still waiting.
    @Test func anotherCallerWaitingKeepsItGoing() async throws {
        let service = OCRService(cache: OCRCache(database: try AppDatabase.inMemory(), modelVersion: "test"),
                                 storeDirectory: FileManager.default.temporaryDirectory)
        await service.useRecognizer { image in
            try await Task.sleep(for: .milliseconds(60))
            return (OCRPage(imageWidth: image.width, imageHeight: image.height, blocks: []), OCRTimings?.none)
        }
        let data = try Self.png()
        let reader = Task { try await service.page(chapterId: 1, page: 3, imageData: data) }
        let downloader = Task { try await service.page(chapterId: 1, page: 3, imageData: data) }
        try await Task.sleep(for: .milliseconds(10))
        reader.cancel()
        #expect(try await downloader.value.page.imageWidth == 8)
    }

    func service(_ runs: Runs, delay: Duration = .milliseconds(80)) async throws -> OCRService {
        let service = OCRService(cache: OCRCache(database: try AppDatabase.inMemory(), modelVersion: "test"),
                                 storeDirectory: FileManager.default.temporaryDirectory)
        await service.useRecognizer { image in
            runs.state.withLock { $0.running += 1; $0.most = max($0.most, $0.running); $0.pages.append($0.pages.count) }
            defer { runs.state.withLock { $0.running -= 1 } }
            try await Task.sleep(for: delay)
            return (OCRPage(imageWidth: image.width, imageHeight: image.height, blocks: []), OCRTimings?.none)
        }
        return service
    }

    /// Paging back to a page just left (3 → 4 → 3) while the page before is still being read:
    /// the page is read, not answered with the cancelled one's error.
    @Test func pagingBackToAPageJustLeftReadsIt() async throws {
        let runs = Runs()
        let service = try await service(runs)
        let data = try Self.png()
        let two = Task { try await service.page(chapterId: 1, page: 2, imageData: data) }
        try await Task.sleep(for: .milliseconds(10))
        let left = Task { try await service.page(chapterId: 1, page: 3, imageData: data) }
        try await Task.sleep(for: .milliseconds(5))
        left.cancel()
        try await Task.sleep(for: .milliseconds(5))
        let back = try await service.page(chapterId: 1, page: 3, imageData: data)
        #expect(back.page.imageWidth == 8)
        _ = try await two.value
    }

    /// Two callers waiting for one page that both leave: its recognition is cancelled (not run).
    @Test func whenEveryCallerLeavesItsCancelled() async throws {
        let runs = Runs()
        let service = try await service(runs)
        let data = try Self.png()
        let first = Task { try await service.page(chapterId: 1, page: 2, imageData: data) }
        try await Task.sleep(for: .milliseconds(10))
        let a = Task { try await service.page(chapterId: 1, page: 5, imageData: data) }
        let b = Task { try await service.page(chapterId: 1, page: 5, imageData: data) }
        try await Task.sleep(for: .milliseconds(5))
        a.cancel()
        b.cancel()
        _ = try await first.value
        _ = await (a.result, b.result)
        try await Task.sleep(for: .milliseconds(100))
        #expect(runs.state.withLock { $0.pages.count } == 1, "only page 2 was recognised")
    }
}
