import SwiftUI
import AppKit
import os

extension Notification.Name {
    static let imageCacheCleared = Notification.Name("MediaTracker.imageCacheCleared")
}

struct ImageContainer: @unchecked Sendable {
    let image: CGImage
}

/// Limits concurrent detached image decoding tasks to prevent thread starvation and memory spikes.
private final class ImageDecodeLimiter: @unchecked Sendable {
    static let shared = ImageDecodeLimiter()
    private let maxConcurrent = 6
    private let lock = NSLock()
    private var running = 0
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func acquire() async {
        let shouldWait: Bool = lock.withLock {
            if running < maxConcurrent {
                running += 1
                return false
            }
            return true
        }
        if shouldWait {
            await withCheckedContinuation { continuation in
                lock.withLock {
                    waiters.append(continuation)
                }
            }
        }
    }

    func release() {
        lock.withLock {
            if !waiters.isEmpty {
                let next = waiters.removeFirst()
                next.resume()
            } else {
                running = max(0, running - 1)
            }
        }
    }
}

final class CachedImageWrapper: NSObject, @unchecked Sendable {
    let image: CGImage
    let urlString: String
    let cacheKey: String

    init(image: CGImage, urlString: String, cacheKey: String) {
        self.image = image
        self.urlString = urlString
        self.cacheKey = cacheKey
        super.init()
    }
}

enum ImagePriority {
    case low, normal, critical
}

enum PrewarmScope {
    case libraryViewport
    /// Page-append warming. Kept separate from `.libraryViewport` so a load-more
    /// does not cancel first-page warming (and vice versa).
    case libraryPagination
    case recommendations
    case detail
}

struct PrewarmSessionToken: Hashable {
    let id = UUID()
    let scope: PrewarmScope

    init(scope: PrewarmScope) {
        self.scope = scope
    }
}

@MainActor
class ImageCache: NSObject, NSCacheDelegate {
    static let shared = ImageCache()
    
    /// Network session used for image downloads (e.g. logo color extraction).
    /// Swappable via `configureForTesting(session:)` so tests can stub it with
    /// `MockURLProtocol` instead of hitting the network.
    nonisolated(unsafe) var imageSession: URLSession = .shared

    /// Replaces the image download session. Test-only; restores the system
    /// session when passed nil.
    func configureForTesting(session: URLSession? = nil) {
        imageSession = session ?? .shared
    }
    
    private let memoryCache = NSCache<NSString, CachedImageWrapper>()
    private var cacheKeysByURL: [String: Set<String>] = [:]
    /// Insertion order for `cacheKeysByURL`, so the reverse index can be capped.
    /// Without this the dictionary grows for every URL ever requested in a
    /// session, even after NSCache has evicted the decoded image.
    private var trackedURLOrder: [String] = []
    private let maxTrackedURLs = 2000
    /// When each cache key was last asked for, so a delayed eviction can tell
    /// whether the cell came back while it was waiting.
    private var lastRequestedAt: [String: Date] = [:]
    /// Upper bound for `lastRequestedAt`. Deferred evictions wait 500 ms, so a
    /// timestamp older than a minute can never influence a decision — without a
    /// cap the map grew for every URL and size ever requested in a session.
    private let maxTrackedRequestTimestamps = 4096
    private var activeTasks: [String: Task<ImageContainer?, Never>] = [:]
    private var imageRequestWaiters: [CheckedContinuation<Void, Never>] = []
    private let maxInFlightImageRequests = 24
    private var prewarmTasks: [UUID: Task<Void, Never>] = [:]
    private var lowPriorityPrewarmIDs: Set<UUID> = []
    /// Tasks grouped by an explicit viewport/refresh session. Sibling batches in
    /// one session must not cancel each other; a new session supersedes the old one.
    private var prewarmSessionTasks: [PrewarmSessionToken: Set<UUID>] = [:]
    
    private var memoryPressureSource: DispatchSourceMemoryPressure?

    private override init() {
        super.init()
        memoryCache.delegate = self
        // Adaptive sizing by RAM — matches ARCHITECTURE.md spec
        let ram = ProcessInfo.processInfo.physicalMemory
        if ram >= 16 * 1024 * 1024 * 1024 {
            memoryCache.countLimit = 1500
            memoryCache.totalCostLimit = 256 * 1024 * 1024
        } else if ram >= 8 * 1024 * 1024 * 1024 {
            // 8 GB machines are prone to memory pressure with large poster grids.
            memoryCache.countLimit = 400
            memoryCache.totalCostLimit = 64 * 1024 * 1024
        } else {
            memoryCache.countLimit = 400
            memoryCache.totalCostLimit = 64 * 1024 * 1024
        }

        // Clear memory cache on memory pressure to free up system resources
        let source = DispatchSource.makeMemoryPressureSource(eventMask: [.warning, .critical], queue: .main)
        source.setEventHandler { [weak self] in
            self?.clearMemoryCache()
        }
        source.resume()
        memoryPressureSource = source
    }
    
    func clearMemoryCache() {
        cancelPrewarming()
        for task in activeTasks.values {
            task.cancel()
        }
        activeTasks.removeAll()
        for waiter in imageRequestWaiters { waiter.resume() }
        imageRequestWaiters.removeAll()
        cacheKeysByURL.removeAll()
        trackedURLOrder.removeAll()
        lastRequestedAt.removeAll()
        memoryCache.removeAllObjects()
    }

    /// Records a cache key for `url`, capping the reverse index so a long session
    /// can't accumulate stale entries. Oldest URLs are dropped first; their
    /// decoded images are left to NSCache's own limits.
    private func trackCacheKey(_ cacheKey: String, forKey key: String) {
        if cacheKeysByURL[key] == nil {
            trackedURLOrder.append(key)
        }
        cacheKeysByURL[key, default: []].insert(cacheKey)
        guard trackedURLOrder.count > maxTrackedURLs else { return }
        let overflow = trackedURLOrder.count - maxTrackedURLs
        for stale in trackedURLOrder.prefix(overflow) {
            cacheKeysByURL[stale] = nil
        }
        trackedURLOrder.removeFirst(overflow)
    }
    
    func clearDiskIndex() {
        URLCache.shared.removeAllCachedResponses()
    }
    
    func clearFullCache() {
        clearMemoryCache()
        clearDiskIndex()
        NotificationCenter.default.post(name: .imageCacheCleared, object: nil)
    }
    
    func removeImage(forKey url: String?) async {
        guard let url = url else { return }
        for key in cacheKeysByURL[url] ?? [] {
            memoryCache.removeObject(forKey: key as NSString)
        }
        cacheKeysByURL[url] = nil
        trackedURLOrder.removeAll { $0 == url }
        if let nsURL = URL(string: url) {
            let request = URLRequest(url: nsURL)
            URLCache.shared.removeCachedResponse(for: request)
        }
    }
    
    func evictOffscreenImage(forKey key: String?, targetSize: CGSize? = nil) {
        guard let key = key, !key.isEmpty else { return }
        let cacheKey = generateCacheKey(key: key, size: targetSize)
        let scheduledAt = Date()
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 500_000_000)
            guard !Task.isCancelled else { return }
            // Skip eviction if the image is being actively re-requested — e.g. the
            // cell scrolled back into view while this task was waiting. Evicting it
            // would force a wasteful re-decode on scrub-back.
            guard activeTasks[cacheKey] == nil else { return }
            // A cell that came back is usually served from the cache, which never
            // registers in `activeTasks`, so the check above misses it. Compare
            // request timestamps instead: any request made after this eviction was
            // scheduled means something is using the image again.
            if let lastRequest = self.lastRequestedAt[cacheKey], lastRequest > scheduledAt {
                return
            }
            self.memoryCache.removeObject(forKey: cacheKey as NSString)
            self.lastRequestedAt[cacheKey] = nil
            self.cacheKeysByURL[key]?.remove(cacheKey)
            if self.cacheKeysByURL[key]?.isEmpty == true {
                self.cacheKeysByURL[key] = nil
                self.trackedURLOrder.removeAll { $0 == key }
            }
        }
    }

    /// Stops work that exists only to warm future viewports. Active visible-image
    /// requests are kept separate in `activeTasks` and are not cancelled here.
    func cancelPrewarming() {
        for task in prewarmTasks.values {
            task.cancel()
        }
        prewarmTasks.removeAll()
        prewarmSessionTasks.removeAll()
        lowPriorityPrewarmIDs.removeAll()
    }

    /// Starts one logical prewarm operation for a viewport/refresh. Calling this
    /// again cancels tasks from the previous session, not sibling batches added
    /// to the current session afterward.
    func beginPrewarmSession(scope: PrewarmScope = .libraryViewport) -> PrewarmSessionToken {
        let obsoleteSessions = prewarmSessionTasks.keys.filter { $0.scope == scope }
        for token in obsoleteSessions {
            for id in prewarmSessionTasks[token] ?? [] {
                prewarmTasks[id]?.cancel()
                prewarmTasks.removeValue(forKey: id)
                lowPriorityPrewarmIDs.remove(id)
            }
            prewarmSessionTasks[token] = nil
        }
        return PrewarmSessionToken(scope: scope)
    }

    /// A new grid viewport supersedes previous low-priority warming work.
    /// Normal-priority carousel warming remains available to the current screen.
    private func cancelLowPriorityPrewarming() {
        for id in lowPriorityPrewarmIDs {
            prewarmTasks[id]?.cancel()
            prewarmTasks.removeValue(forKey: id)
        }
        lowPriorityPrewarmIDs.removeAll()
    }
    
    func checkMemoryCache(forKey key: String, targetSize: CGSize?) -> ImageContainer? {
        let cacheKey = generateCacheKey(key: key, size: targetSize)
        if let wrapper = memoryCache.object(forKey: cacheKey as NSString) {
            return ImageContainer(image: wrapper.image)
        }
        return nil
    }
    
    private func generateCacheKey(key: String, size: CGSize?) -> String {
        if let size = size {
            return "\(key)_\(Int(size.width))x\(Int(size.height))"
        }
        return key
    }
    
    func prewarmImages(
        urls: [URL],
        targetSize: CGSize? = nil,
        priority: ImagePriority = .normal,
        session: PrewarmSessionToken? = nil
    ) {
        guard !urls.isEmpty else { return }

        // Legacy one-off low-priority calls still supersede older one-off work.
        // Explicit sessions never cancel siblings here.
        if priority == .low, session == nil {
            cancelLowPriorityPrewarming()
        }

        let id = UUID()
        let taskPriority: TaskPriority = priority == .low ? .utility : .userInitiated
        let task = Task(priority: taskPriority) { [weak self] in
            guard let self else { return }
            // Let the caller register this session before a warm-cache pass can
            // finish synchronously and attempt cleanup.
            await Task.yield()
            for url in urls {
                guard !Task.isCancelled else { break }
                let key = url.absoluteString
                let cacheKey = self.generateCacheKey(key: key, size: targetSize)
                guard self.checkMemoryCache(forKey: key, targetSize: targetSize) == nil,
                      self.activeTasks[cacheKey] == nil else {
                    continue
                }
                _ = await self.get(forKey: key, targetSize: targetSize, priority: priority)
            }
            self.finishPrewarming(id: id, session: session)
        }
        prewarmTasks[id] = task
        if let session {
            prewarmSessionTasks[session, default: []].insert(id)
        }
        if priority == .low {
            lowPriorityPrewarmIDs.insert(id)
        }
    }

    private func finishPrewarming(id: UUID, session: PrewarmSessionToken?) {
        prewarmTasks.removeValue(forKey: id)
        lowPriorityPrewarmIDs.remove(id)
        if let session {
            prewarmSessionTasks[session]?.remove(id)
            if prewarmSessionTasks[session]?.isEmpty == true {
                prewarmSessionTasks[session] = nil
            }
        }
    }

    func prewarmImages(
        _ metadata: [MediaThumbnailMetadata],
        limit: Int = 10,
        targetSize: CGSize? = nil,
        priority: ImagePriority = .normal,
        session: PrewarmSessionToken? = nil
    ) {
        let urls = metadata.prefix(limit).compactMap { $0.posterURL }.compactMap { URL(string: $0) }
        prewarmImages(urls: urls, targetSize: targetSize, priority: priority, session: session)
    }
    
    func get(forKey key: String, targetSize: CGSize? = nil, priority: ImagePriority = .normal, alwaysPreserveAlpha: Bool = false) async -> ImageContainer? {
        let cacheKey = generateCacheKey(key: key, size: targetSize)
        trackCacheKey(cacheKey, forKey: key)
        lastRequestedAt[cacheKey] = Date()
        if lastRequestedAt.count > maxTrackedRequestTimestamps {
            // Stale entries can't affect a 500 ms eviction decision. Dropping them
            // only means the "cell came back" guard is skipped for those keys.
            let cutoff = Date().addingTimeInterval(-60)
            lastRequestedAt = lastRequestedAt.filter { $0.value >= cutoff }
        }

        if let cached = checkMemoryCache(forKey: key, targetSize: targetSize) {
            return cached
        }
        
        if let active = activeTasks[cacheKey] {
            return await active.value
        }

        // Bound downloaded bodies and decode work, not just the six concurrent
        // decodes. A cold carousel can otherwise retain dozens of response Data
        // values while waiting for a decode slot.
        while activeTasks.count >= maxInFlightImageRequests {
            await withCheckedContinuation { continuation in
                imageRequestWaiters.append(continuation)
            }
        }
        if let cached = checkMemoryCache(forKey: key, targetSize: targetSize) {
            return cached
        }
        if let active = activeTasks[cacheKey] {
            return await active.value
        }

        // Share the continuation-based I/O limiter with other cache maintenance
        // instead of repeatedly polling while a cold-start burst is in progress.
        let capturedSession = self.imageSession
        let task = Task<ImageContainer?, Never> { [weak self] in
            guard let self = self else { return nil }
            guard let url = URL(string: key) else { return nil }
            
            do {
                let scale = NSScreen.main?.backingScaleFactor ?? 2.0
                let request = URLRequest(url: url, cachePolicy: .returnCacheDataElseLoad, timeoutInterval: 15.0)
                let (data, response) = try await capturedSession.data(for: request)
                guard !Task.isCancelled else { return nil }

                // A non-2xx body (rate limit, expired CDN path) decodes to nothing,
                // and `.returnCacheDataElseLoad` would store it in URLCache — making
                // one transient failure permanent until a cache purge. Fail fast
                // instead so the next attempt can hit the network again.
                if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
                    AppLogger.debug("Image request failed (\(http.statusCode)) for \(key)", logger: AppLogger.network)
                    return nil
                }

                // Decode off the main actor to avoid blocking UI.
                let finalCGImage: CGImage? = await Task.detached(priority: .utility) { [scale] in
                    await ImageDecodeLimiter.shared.acquire()
                    defer { ImageDecodeLimiter.shared.release() }
                    // "image/svg+xml" has no ".svg" substring, so the mime test
                    // never matched and SVG logos only worked via the URL suffix.
                    let isSVG = key.lowercased().hasSuffix(".svg")
                        || (response.mimeType?.lowercased().contains("svg") ?? false)
                    if isSVG {
                        return Self.renderSVGToCGImage(data: data, targetSize: targetSize)
                    } else if let source = CGImageSourceCreateWithData(data as CFData, nil) {
                        if let target = targetSize {
                            let maxDimension = max(target.width, target.height) * scale
                            let options: [CFString: Any] = [
                                kCGImageSourceShouldCache: true,
                                kCGImageSourceShouldCacheImmediately: true,
                                kCGImageSourceCreateThumbnailFromImageAlways: true,
                                kCGImageSourceCreateThumbnailWithTransform: true,
                                kCGImageSourceThumbnailMaxPixelSize: Int(maxDimension)
                            ]
                            return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
                        } else {
                            let options: [CFString: Any] = [
                                kCGImageSourceShouldCache: true,
                                kCGImageSourceShouldCacheImmediately: true
                            ]
                            return CGImageSourceCreateImageAtIndex(source, 0, options as CFDictionary)
                        }
                    }
                    return nil
                }.value
                
                if let cgImage = finalCGImage {
                    let wrapper = CachedImageWrapper(image: cgImage, urlString: key, cacheKey: cacheKey)
                    self.memoryCache.setObject(wrapper, forKey: cacheKey as NSString, cost: cgImage.bytesPerRow * cgImage.height)

                    // Populate the cache even if the requesting cell scrolled away — the image
                    // is fully decoded, so discarding it forces a wasteful re-decode on scrub-back.
                    if Task.isCancelled { return nil }

                    return ImageContainer(image: cgImage)
                }
            } catch {
                // Silently ignore or delegate error log
            }
            return nil
        }
        
        activeTasks[cacheKey] = task
        defer {
            activeTasks[cacheKey] = nil
            if activeTasks.count < maxInFlightImageRequests,
               let waiter = imageRequestWaiters.first {
                imageRequestWaiters.removeFirst()
                waiter.resume()
            }
        }
        return await task.value
    }
    
    nonisolated static func renderSVGToCGImage(data: Data, targetSize: CGSize?) -> CGImage? {
        guard let nsImage = NSImage(data: data) else { return nil }
        let size = targetSize ?? nsImage.size
        nsImage.size = size
        // cgImage(forProposedRect:) is thread-safe and avoids NSGraphicsContext main-thread requirement
        return nsImage.cgImage(forProposedRect: nil, context: nil, hints: nil)
    }
    
}
