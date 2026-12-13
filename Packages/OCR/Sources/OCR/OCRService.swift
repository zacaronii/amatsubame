import CoreGraphics
import Foundation
import ImageIO

/// Cache-first OCR for manga pages, shared by every reader. Loads the models on
/// first use and makes sure a page is never processed twice at once.
public actor OCRService {
    public let cache: OCRCache
    let storeDirectory: URL
    let computeUnits: OCRComputeUnits
    private var pipeline: OCRPipeline?
    private var inFlight: [PageKey: Task<OCRResult, any Error>] = [:]
    /// Callers still waiting for each page's recognition (the reader, the downloader).
    private var waiting: [PageKey: Int] = [:]
    /// The last recognition queued: each waits for the one before, so fast paging doesn't run
    /// (and hold a full-size picture for) a recognition per page at once.
    private var last: Task<Void, Never>?
    /// Tests: stands in for the models.
    var recognizer: (@Sendable (CGImage) async throws -> (OCRPage, OCRTimings?))?

    struct PageKey: Hashable {
        var chapterId: Int
        var page: Int
    }

    public struct OCRResult: Sendable {
        public var page: OCRPage
        /// Nil when the result came from the cache.
        public var timings: OCRTimings?
    }

    public init(cache: OCRCache, storeDirectory: URL, computeUnits: OCRComputeUnits = .default) {
        self.cache = cache
        self.storeDirectory = storeDirectory
        self.computeUnits = computeUnits
    }

    public var modelsInstalled: Bool { OCRModelStore.isInstalled(in: storeDirectory) }

    /// The page's text when it's cached and ready to use. Nil too for a page read or measured
    /// by an older version (or never measured): `page(chapterId:page:imageData:)` then brings
    /// it up to date from its cached text and picture, without the models.
    public func cachedPage(chapterId: Int, page: Int) -> OCRPage? {
        guard let cached = cache.page(chapterId: chapterId, page: page), !Self.needsUpdating(cached) else { return nil }
        return cached
    }

    static func needsUpdating(_ page: OCRPage) -> Bool {
        page.read != RecognizedText.version || page.blocks.contains { $0.measured != TextLines.version }
    }

    /// The page's text blocks, from the cache or by running OCR on `imageData`.
    public func page(chapterId: Int, page: Int, imageData: Data) async throws -> OCRResult {
        if let cached = cache.page(chapterId: chapterId, page: page) {
            // Read or measured by an older version (or not measured at all): apply the newer
            // fixes to the text and measure what changed, now, page by page (no models needed).
            guard Self.needsUpdating(cached), let image = try? Self.decode(imageData) else {
                return OCRResult(page: cached, timings: nil)
            }
            let measured = Self.measuringLines(RecognizedText.updating(cached), in: image)
            try? cache.store(measured, chapterId: chapterId, page: page)
            return OCRResult(page: measured, timings: nil)
        }
        let key = PageKey(chapterId: chapterId, page: page)
        let task: Task<OCRResult, any Error>
        if let running = inFlight[key] {
            task = running
        } else {
            let recognize = try recognizer ?? { [pipeline = try loadedPipeline()] image in try await pipeline.recognize(page: image) }
            let cache = cache, previous = last
            task = Task<OCRResult, any Error> {
                await previous?.value
                // Moved on while waiting its turn: nothing decoded, nothing run.
                try Task.checkCancellation()
                let image = try Self.decode(imageData)
                let (result, timings) = try await recognize(image)
                try? cache.store(result, chapterId: chapterId, page: page)
                return OCRResult(page: result, timings: timings)
            }
            last = Task { _ = try? await task.value }
            inFlight[key] = task
        }
        waiting[key, default: 0] += 1
        defer {
            waiting[key, default: 1] -= 1
            if waiting[key] == 0 {
                waiting[key] = nil
                inFlight[key] = nil
            }
        }
        // The last caller waiting gone (the reader paged on): the recognition is cancelled too.
        return try await withTaskCancellationHandler {
            try await task.value
        } onCancel: {
            Task { await self.callerLeft(key, task) }
        }
    }

    func useRecognizer(_ recognize: @escaping @Sendable (CGImage) async throws -> (OCRPage, OCRTimings?)) {
        recognizer = recognize
    }

    private func callerLeft(_ key: PageKey, _ task: Task<OCRResult, any Error>) {
        if (waiting[key] ?? 0) <= 1 { task.cancel() }
    }

    /// The page with each block's lines of lettering measured where they're missing (and its
    /// orientation checked again, as a fresh read would: `TextLines.orientedLayout`).
    static func measuringLines(_ page: OCRPage, in image: CGImage) -> OCRPage {
        var page = page
        page.blocks = page.blocks.map { block in
            guard block.measured != TextLines.version else { return block }
            var block = block
            let (vertical, text, layout) = TextLines.orientedLayout(of: block.box, in: image, read: block.text, guess: block.vertical)
            block.vertical = vertical
            block.text = text
            block.place(layout)
            return block
        }
        return page
    }

    /// Reads a region the user drew on a page.
    public func recognize(region: NormalizedRect, imageData: Data) async throws -> OCRBlock {
        let pipeline = try loadedPipeline()
        return try await pipeline.recognize(region: region, in: try Self.decode(imageData))
    }

    /// Forget the loaded models (after they're deleted or replaced).
    public func unloadModels() {
        pipeline = nil
    }

    private func loadedPipeline() throws -> OCRPipeline {
        if let pipeline { return pipeline }
        guard modelsInstalled else { throw OCRError.modelsNotInstalled }
        let loaded = try OCRPipeline(modelDirectory: storeDirectory.appending(path: "compiled"), computeUnits: computeUnits)
        pipeline = loaded
        return loaded
    }

    static func decode(_ data: Data) throws -> CGImage {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let image = CGImageSourceCreateImageAtIndex(source, 0, [kCGImageSourceShouldCacheImmediately: true] as CFDictionary) else {
            throw OCRError.imageConversionFailed
        }
        return image
    }
}
