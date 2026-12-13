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
    /// Each page's recognition under way, with the calls waiting for it (the reader, the
    /// downloader). The last call to leave cancels it and takes it off at once, so asking for
    /// the page again (paging back) starts afresh instead of joining a cancelled one.
    private var inFlight: [PageKey: Entry] = [:]

    private struct Entry {
        let id = UUID()
        let task: Task<OCRResult, any Error>
        var calls: Set<UUID> = []
    }
    /// The last recognition queued: each waits for the one before, so fast paging doesn't run
    /// (and hold a full-size picture for) a recognition per page at once.
    private var last: Task<Void, Never>?
    /// Tests: stands in for the models.
    var recognizer: (@Sendable (CGImage) async throws -> (OCRPage, OCRTimings?))?

    /// A page of a server's chapter: after a switch to another Kavita server, the same numbers
    /// are another page, which doesn't join the first one's recognition.
    struct PageKey: Hashable {
        var chapterId: Int
        var page: Int
        var generation: Int?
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
        // Taken before the work: a result that comes after a switch isn't stored.
        let generation = cache.generation()
        if let cached = cache.page(chapterId: chapterId, page: page) {
            // Read or measured by an older version (or not measured at all): apply the newer
            // fixes to the text and measure what changed, now, page by page (no models needed).
            guard Self.needsUpdating(cached), let image = try? Self.decode(imageData) else {
                return OCRResult(page: cached, timings: nil)
            }
            let measured = Self.measuringLines(RecognizedText.updating(cached), in: image)
            try? cache.store(measured, chapterId: chapterId, page: page, started: generation)
            return OCRResult(page: measured, timings: nil)
        }
        let key = PageKey(chapterId: chapterId, page: page, generation: generation)
        if inFlight[key] == nil {
            let recognize = try recognizer ?? { [pipeline = try loadedPipeline()] image in try await pipeline.recognize(page: image) }
            let cache = cache, previous = last
            let task = Task<OCRResult, any Error> {
                await previous?.value
                // Moved on while waiting its turn: nothing decoded, nothing run.
                try Task.checkCancellation()
                let image = try Self.decode(imageData)
                let (result, timings) = try await recognize(image)
                try? cache.store(result, chapterId: chapterId, page: page, started: generation)
                return OCRResult(page: result, timings: timings)
            }
            last = Task { _ = try? await task.value }
            inFlight[key] = Entry(task: task)
        }
        let call = UUID()
        inFlight[key]?.calls.insert(call)
        guard let entry = inFlight[key] else { throw CancellationError() }
        defer { leave(key, entry.id, call, cancelling: false) }
        return try await withTaskCancellationHandler {
            try await entry.task.value
        } onCancel: {
            Task { await self.leave(key, entry.id, call, cancelling: true) }
        }
    }

    /// A call done with its page (or gone: the reader paged on). The last one gone cancels the
    /// recognition; either way the entry goes with its last call, and only its own entry.
    private func leave(_ key: PageKey, _ id: UUID, _ call: UUID, cancelling: Bool) {
        guard var entry = inFlight[key], entry.id == id else { return }
        entry.calls.remove(call)
        if entry.calls.isEmpty {
            if cancelling { entry.task.cancel() }
            inFlight[key] = nil
        } else {
            inFlight[key] = entry
        }
    }

    func useRecognizer(_ recognize: @escaping @Sendable (CGImage) async throws -> (OCRPage, OCRTimings?)) {
        recognizer = recognize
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
