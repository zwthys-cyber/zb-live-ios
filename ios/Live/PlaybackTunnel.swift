import Foundation
import Darwin

enum TunnelError: LocalizedError {
    case unavailable(Int), notPlaylist, unsupported, timeout
    var errorDescription: String? {
        switch self {
        case .unavailable(let code) where code > 0: return "直播线路返回 HTTP \(code)。"
        case .unavailable: return "直播线路暂时连不上。"
        case .notPlaylist: return "直播地址没有返回可播放的视频清单。"
        case .unsupported: return "这条线路的视频编码暂时无法播放。"
        case .timeout: return "直播线路连接超时。"
        }
    }
}

/// Local HTTP server that pins HLS to the sharpest variant and remuxes HTTP-FLV into HLS.
final class PlaybackTunnel: @unchecked Sendable {
    private let lock = NSLock()
    private let token = UUID().uuidString.replacingOccurrences(of: "-", with: "")
    private var port = 0
    private var listenFD: Int32 = -1
    private var stopped = false
    private var invalidated = false
    private var headers: [String: String] = [:]
    private var playlistSource: URL?
    private var playlistFinal: URL?
    private var warmed: Data?
    private var stripchatMaster: URL?
    private var checkHEVCTransport = false
    private var hevcPlaylists: [URL: HEVCPlaylistMode] = [:]
    private var latestFailure: String?
    private let mouflonKeys: [String: String]
    private let stripchatAudioOffsetMS: Int
    private var stripchatAudioInit: URL?
    private var stripchatAudioTimescales: [UInt32: UInt32] = [:]
    private let segmenter = FLVSegmenter()
    private var flvStatus: Int?
    private var flvError: Error?
    private var flvBytes = 0
    private var flvTask: URLSessionDataTask?
    private var streamSession: URLSession?
    private let playlistSession: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 20
        config.timeoutIntervalForResource = 30
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        return URLSession(configuration: config)
    }()
    private let pump = FLVPump()

    init(mouflonKeys: [String: String] = ProcessInfo.processInfo.arguments.contains("--ui-testing") ? MouflonPlaylist.fixtureKeys : MouflonPlaylist.publicKeys,
         stripchatAudioOffsetMS: Int = 0) {
        self.mouflonKeys = mouflonKeys
        self.stripchatAudioOffsetMS = stripchatAudioOffsetMS
    }

    var failureDescription: String? { lock.sync { latestFailure } }

    func open(_ candidates: [StreamCandidate], headers: [String: String]) async throws -> URL {
        self.headers = headers
        try startServer()
        guard let first = candidates.first else { throw TunnelError.unavailable(0) }
        switch first.kind {
        case .flv:
            try await waitForFLV(first.url)
            return endpoint("live.m3u8")
        case .hls, .hevcTransportHLS:
            let verifyTransport = first.kind == .hevcTransportHLS
            lock.sync { checkHEVCTransport = verifyTransport }
            let selected = try await sharpest(candidates.map(\.url))
            let loaded = verifyTransport ? try await prepareTransportHLS(selected) : selected
            lock.sync {
                playlistSource = loaded.source
                playlistFinal = loaded.final
                warmed = loaded.data
            }
            return endpoint("root.m3u8")
        case .stripchat:
            let masters = candidates.map { StripchatPlayback.originalMaster(for: $0.url) ?? $0.url }
            let (master, loaded) = try await bestStripchat(masters)
            lock.sync {
                stripchatMaster = master
                playlistSource = loaded.source
                playlistFinal = loaded.final
                warmed = loaded.data
            }
            return endpoint("root.m3u8")
        }
    }

    func stop() {
        lock.lock()
        stopped = true
        let fd = listenFD
        listenFD = -1
        let task = flvTask
        flvTask = nil
        let session = streamSession
        let shouldInvalidate = !invalidated
        invalidated = true
        lock.unlock()
        task?.cancel()
        session?.invalidateAndCancel()
        if shouldInvalidate { playlistSession.invalidateAndCancel() }
        if fd >= 0 {
            shutdown(fd, SHUT_RDWR)
            close(fd)
        }
    }

    private func startServer() throws {
        lock.lock()
        if listenFD >= 0 { lock.unlock(); return }
        lock.unlock()
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { throw TunnelError.unavailable(0) }
        var reuse: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &reuse, socklen_t(MemoryLayout.size(ofValue: reuse)))
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = 0
        address.sin_addr.s_addr = UInt32(0x7F000001).bigEndian
        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
        guard bound == 0, listen(fd, 64) == 0 else { close(fd); throw TunnelError.unavailable(0) }
        var actual = sockaddr_in()
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &actual) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &length) }
        }
        lock.lock()
        port = Int(UInt16(bigEndian: actual.sin_port))
        listenFD = fd
        lock.unlock()
        Thread.detachNewThread { [weak self] in self?.acceptLoop(fd) }
    }

    private func acceptLoop(_ fd: Int32) {
        while true {
            lock.lock()
            let halt = stopped
            lock.unlock()
            if halt { break }
            var descriptor = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            let ready = poll(&descriptor, nfds_t(1), 200)
            if ready < 0 { break }
            if ready == 0 { continue }
            let client = accept(fd, nil, nil)
            guard client >= 0 else { continue }
            var nosig: Int32 = 1
            setsockopt(client, SOL_SOCKET, SO_NOSIGPIPE, &nosig, socklen_t(MemoryLayout.size(ofValue: nosig)))
            var timeout = timeval(tv_sec: 20, tv_usec: 0)
            setsockopt(client, SOL_SOCKET, SO_SNDTIMEO, &timeout, socklen_t(MemoryLayout.size(ofValue: timeout)))
            setsockopt(client, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout.size(ofValue: timeout)))
            Task { await self.respond(client) }
        }
    }

    deinit { stop() }

    private func endpoint(_ path: String) -> URL {
        lock.lock()
        let current = port
        lock.unlock()
        return URL(string: "http://127.0.0.1:\(current)/t/\(token)/\(path)")!
    }

    private func respond(_ fd: Int32) async {
        defer { close(fd) }
        guard let request = readHeaders(fd) else { return }
        let lines = request.split(separator: "\r\n", omittingEmptySubsequences: false).map(String.init)
        guard let requestLine = lines.first?.split(separator: " ") , requestLine.count >= 2 else { return }
        let method = String(requestLine[0])
        let path = String(requestLine[1])
        let parts = path.split(separator: "?").first.map { String($0).split(separator: "/").map(String.init) } ?? []
        guard parts.count >= 3, parts[0] == "t", parts[1] == token else {
            write(fd, status: 404, type: "text/plain", body: Data("missing".utf8), head: method == "HEAD")
            return
        }
        let route = parts[2]
        do {
            if route == "live.m3u8" {
                let playlist = lock.sync { Data(segmenter.playlist().utf8) }
                write(fd, status: 200, type: "application/vnd.apple.mpegurl", body: playlist, head: method == "HEAD", header: request)
            } else if route == "seg", parts.count >= 4, let index = Int(parts[3].replacingOccurrences(of: ".ts", with: "")) {
                let data = lock.sync { segmenter.segment(at: index) }
                guard let data else {
                    write(fd, status: 404, type: "text/plain", body: Data("missing segment".utf8), head: method == "HEAD")
                    return
                }
                write(fd, status: 200, type: "video/MP2T", body: data, head: method == "HEAD", header: request)
            } else if route == "root.m3u8" {
                let playlist = try await currentPlaylist()
                lock.sync { latestFailure = nil }
                write(fd, status: 200, type: "application/vnd.apple.mpegurl", body: Data(playlist.utf8), head: method == "HEAD", header: request)
            } else if route == "hevc-init", parts.count >= 4, let playlist = decodeMediaPath(parts[3]),
                      case .remux(let data)? = lock.sync({ hevcPlaylists[playlist] }) {
                write(fd, status: 200, type: "video/mp4", body: data, head: method == "HEAD", header: request)
            } else if route == "hevc", parts.count >= 4, let upstream = decodeMediaPath(parts[3]) {
                let (data, http) = try await fetch(upstream)
                guard (200..<300).contains(http.statusCode) else { throw TunnelError.unavailable(http.statusCode) }
                let fragment = try HEVCTransport(data).fragment()
                write(fd, status: 200, type: "video/mp4", body: fragment, head: method == "HEAD", header: request)
            } else if route == "p", parts.count >= 4, let upstream = decode(parts[3]) {
                let (data, http) = try await fetch(upstream)
                guard (200..<300).contains(http.statusCode) else { throw TunnelError.unavailable(http.statusCode) }
                let final = http.url ?? upstream
                if Self.isPlaylist(data, mime: http.mimeType) {
                    let text = String(decoding: data, as: UTF8.self)
                    let rewritten = try await rewritePlaylist(text, base: final)
                    write(fd, status: 200, type: "application/vnd.apple.mpegurl", body: Data(rewritten.utf8), head: method == "HEAD", header: request)
                } else {
                    let media = StripchatAudioTiming.shiftingAudio(in: data, milliseconds: stripchatAudioOffsetMS,
                                                                   timescales: lock.sync { stripchatAudioTimescales })
                    write(fd, status: 200, type: Self.mediaType(upstream, data: media, mime: http.mimeType), body: media, head: method == "HEAD", header: request)
                }
            } else {
                write(fd, status: 404, type: "text/plain", body: Data("unknown".utf8), head: method == "HEAD")
            }
        } catch {
            lock.sync { latestFailure = error.localizedDescription }
            write(fd, status: 502, type: "text/plain", body: Data((error.localizedDescription).utf8), head: method == "HEAD")
        }
    }

    private func currentPlaylist() async throws -> String {
        let (cached, final, source, scMaster): (Data?, URL?, URL?, URL?) = lock.sync {
            let cached = warmed
            let final = playlistFinal
            warmed = nil
            return (cached, final, playlistSource, stripchatMaster)
        }
        let data: Data
        let base: URL
        if let cached, let final {
            data = cached
            base = final
        } else if let source {
            let loaded: LoadedPlaylist
            if let scMaster {
                do { loaded = try await loadStripchatMedia(source) }
                catch is CancellationError { throw CancellationError() }
                catch {
                    // A retired descriptor can return an HTTP-200 advert. Refresh the
                    // master and renegotiate once; never feed that advert to AVPlayer.
                    loaded = try await loadStripchat(scMaster)
                    lock.sync {
                        playlistSource = loaded.source
                        playlistFinal = loaded.final
                    }
                }
            } else { loaded = try await loadPlaylist(source, allowUnwrap: false) }
            data = loaded.data
            base = loaded.final
        } else {
            throw TunnelError.notPlaylist
        }
        let text = String(decoding: data, as: UTF8.self)
        return try await rewritePlaylist(text, base: base)
    }

    private enum HEVCPlaylistMode {
        case passthrough
        case remux(Data)
    }

    private func prepareTransportHLS(_ root: LoadedPlaylist) async throws -> LoadedPlaylist {
        var playlist = root
        for _ in 0..<3 {
            let text = String(decoding: playlist.data, as: UTF8.self)
            guard let variant = HLSRewriter.highestVariant(in: text, base: playlist.final),
                  HLSRewriter.attribute(variant.info, key: "AUDIO") == nil else {
                _ = try await rewritePlaylist(text, base: playlist.final)
                return playlist
            }
            playlist = try await loadPlaylist(variant.url, allowUnwrap: false, timeout: 8)
        }
        throw TunnelError.notPlaylist
    }

    private func rewritePlaylist(_ text: String, base: URL) async throws -> String {
        let normal = { HLSRewriter.rewrite(text, base: base) { self.upstreamProxy($0) } }
        guard lock.sync({ checkHEVCTransport }),
              text.contains("#EXTINF:"), !text.contains("#EXT-X-STREAM-INF:"),
              !text.contains("#EXT-X-MAP:"), !text.contains("#EXT-X-BYTERANGE:"),
              HLSRewriter.isDirectlyPlayable(text) else { return normal() }
        let rawLines = text.components(separatedBy: .newlines)
        let mode: HEVCPlaylistMode
        if let cached = lock.sync({ hevcPlaylists[base] }) {
            mode = cached
        } else {
            let segments = rawLines.compactMap { line -> URL? in
                let line = line.trimmingCharacters(in: .whitespaces)
                guard !line.isEmpty, !line.hasPrefix("#") else { return nil }
                return HLSRewriter.resolve(line, base: base)
            }
            mode = try await inspectTransport(segments)
            lock.sync { hevcPlaylists[base] = mode }
        }
        guard case .remux = mode else { return normal() }
        let initURL = endpoint("hevc-init/\(encode(base)).mp4")
        let source = rawLines.filter { !$0.hasPrefix("#EXT-X-VERSION:") }
            .map { line in line == "#EXTM3U" ? "#EXTM3U\n#EXT-X-VERSION:7\n#EXT-X-MAP:URI=\"\(initURL.absoluteString)\"" : line }
            .joined(separator: "\n")
        return HLSRewriter.rewrite(source, base: base) { url in
            if url == initURL { return initURL.absoluteString }
            return self.endpoint("hevc/\(self.encode(url)).m4s").absoluteString
        }
    }

    private func decodeMediaPath(_ path: String) -> URL? {
        path.split(separator: ".", maxSplits: 1).first.flatMap { decode(String($0)) }
    }

    private func inspectTransport(_ segments: [URL]) async throws -> HEVCPlaylistMode {
        var failure: Error?
        for segment in segments.suffix(3).reversed() {
            try Task.checkCancellation()
            do {
                let (data, response) = try await fetch(segment, timeout: 6)
                guard (200..<300).contains(response.statusCode) else { throw TunnelError.unavailable(response.statusCode) }
                guard HEVCTransport.videoType(in: data) == 0x24 else { return .passthrough }
                return .remux(try HEVCTransport(data).initialization())
            } catch { failure = error }
        }
        try Task.checkCancellation()
        if let failure { throw failure }
        return .passthrough
    }

    private func upstreamProxy(_ url: URL) -> String { endpoint("p/\(encode(url))").absoluteString }

    private func waitForFLV(_ url: URL) async throws {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 30
        config.timeoutIntervalForResource = 6 * 60 * 60
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        let session = URLSession(configuration: config, delegate: pump, delegateQueue: nil)
        pump.onResponse = { [weak self] status in self?.noteStatus(status) }
        pump.onData = { [weak self] data in self?.noteData(data) }
        pump.onComplete = { [weak self] error in self?.noteComplete(error) }
        var request = authorized(url)
        request.timeoutInterval = 6 * 60 * 60
        let task = session.dataTask(with: request)
        lock.sync {
            streamSession = session
            flvTask = task
        }
        task.resume()
        let deadline = Date().addingTimeInterval(12)
        while Date() < deadline {
            try Task.checkCancellation()
            let state: (Int, Int?, Bool, Error?) = lock.sync {
                (segmenter.segmentCount, flvStatus, segmenter.rejectedVideo && !segmenter.sawVideo && flvBytes > 256_000, flvError)
            }
            if let status = state.1, !(200..<300).contains(status) { throw TunnelError.unavailable(status) }
            if state.0 >= 1 { return }
            if state.2 { throw TunnelError.unsupported }
            if let error = state.3 { throw error }
            try await Task.sleep(nanoseconds: 100_000_000)
        }
        if lock.sync({ segmenter.segmentCount }) >= 1 { return }
        throw TunnelError.timeout
    }

    private func noteStatus(_ status: Int) { lock.sync { flvStatus = status } }
    private func noteData(_ data: Data) { lock.sync { flvBytes += data.count; segmenter.append(data) } }
    private func noteComplete(_ error: Error?) {
        lock.sync {
            if stopped { return }
            if segmenter.segmentCount == 0 { flvError = error ?? TunnelError.unavailable(flvStatus ?? 0) }
            segmenter.flush()
        }
    }

    private struct LoadedPlaylist: Sendable { var data: Data; var source: URL; var final: URL }

    private struct StripchatSelection: Sendable {
        let master: URL
        let variant: HLSRewriter.Variant
        let schemes: [MouflonPlaylist.Scheme?]
    }

    private func bestStripchat(_ masters: [URL]) async throws -> (URL, LoadedPlaylist) {
        if masters.count == 1, let master = masters.first {
            return (master, try await loadStripchat(master))
        }
        let results = await withTaskGroup(of: (Int, Result<StripchatSelection, Error>).self) { group in
            for (index, master) in masters.enumerated() {
                group.addTask {
                    do { return (index, .success(try await self.inspectStripchat(master, timeout: 8))) }
                    catch { return (index, .failure(error)) }
                }
            }
            var results: [(Int, Result<StripchatSelection, Error>)] = []
            for await result in group { results.append(result) }
            return results.sorted { $0.0 < $1.0 }
        }
        let choices = results.compactMap { entry in
            (try? entry.1.get()).map { (entry.0, $0) }
        }.sorted { lhs, rhs in
            let left = HLSRewriter.quality(lhs.1.variant)
            let right = HLSRewriter.quality(rhs.1.variant)
            return left == right ? lhs.0 < rhs.0 : left > right
        }
        var failure: Error = StripchatPlaybackError.unavailable
        if let first = results.first, case .failure(let error) = first.1 { failure = error }
        for (_, choice) in choices {
            try Task.checkCancellation()
            do { return (choice.master, try await loadStripchat(choice)) }
            catch is CancellationError { throw CancellationError() }
            catch { failure = error }
        }
        try Task.checkCancellation()
        throw failure
    }

    private func inspectStripchat(_ master: URL, timeout: TimeInterval = 20) async throws -> StripchatSelection {
        let loaded = try await loadPlaylist(master, allowUnwrap: false, timeout: timeout)
        let text = String(decoding: loaded.data, as: UTF8.self)
        let scheme = try MouflonPlaylist.negotiate(text, keys: mouflonKeys)
        guard let best = HLSRewriter.highestVariant(in: text, base: loaded.final) else { throw StripchatPlaybackError.noVariant }
        let schemes = MouflonPlaylist.schemes(in: text).filter { mouflonKeys[$0.keyID] != nil }
        let choices: [MouflonPlaylist.Scheme?] = schemes.isEmpty ? [scheme] : schemes.prefix(3).map { Optional($0) }
        return StripchatSelection(master: master, variant: best, schemes: choices)
    }

    private func loadStripchat(_ master: URL) async throws -> LoadedPlaylist {
        let selection = try await inspectStripchat(master)
        return try await loadStripchat(selection)
    }

    private func loadStripchat(_ selection: StripchatSelection) async throws -> LoadedPlaylist {
        for (index, choice) in selection.schemes.enumerated() {
            let url = try MouflonPlaylist.applying(choice, to: selection.variant.url)
            do { return try await loadStripchatMedia(url) }
            catch StripchatPlaybackError.unavailable where index + 1 < selection.schemes.count { continue }
        }
        throw StripchatPlaybackError.unavailable
    }

    private func loadStripchatMedia(_ url: URL) async throws -> LoadedPlaylist {
        let loaded = try await loadPlaylist(url, allowUnwrap: false)
        let text = String(decoding: loaded.data, as: UTF8.self)
        let decoded = try MouflonPlaylist.decode(text, base: loaded.final, keys: mouflonKeys)
        guard decoded.contains("#EXTINF:") else { throw StripchatPlaybackError.noVariant }
        if stripchatAudioOffsetMS != 0 { try await prepareStripchatAudio(decoded, base: loaded.final) }
        return LoadedPlaylist(data: Data(decoded.utf8), source: loaded.source, final: loaded.final)
    }

    private func prepareStripchatAudio(_ playlist: String, base: URL) async throws {
        guard let map = playlist.split(whereSeparator: \.isNewline).first(where: { $0.hasPrefix("#EXT-X-MAP:") }),
              let uri = HLSRewriter.attribute(String(map), key: "URI"),
              let url = HLSRewriter.resolve(uri, base: base) else { throw StripchatPlaybackError.audioTimingUnavailable }
        if lock.sync({ stripchatAudioInit == url }) { return }
        let (data, http) = try await fetch(url, timeout: 6)
        let timescales = StripchatAudioTiming.timescales(in: data)
        guard (200..<300).contains(http.statusCode), !timescales.isEmpty else {
            throw StripchatPlaybackError.audioTimingUnavailable
        }
        lock.sync {
            stripchatAudioInit = url
            stripchatAudioTimescales = timescales
        }
    }

    /// Pick the sharpest clear playlist. A single low rendition is compared with same-host upgrades and a clear embedded address.
    private func sharpest(_ urls: [URL]) async throws -> LoadedPlaylist {
        var best: LoadedPlaylist?
        var bestScore = -1
        var sawNotPlaylist = false
        var last: Error = TunnelError.unavailable(0)
        for url in urls {
            do {
                let loaded = try await loadBest(url)
                let text = String(decoding: loaded.data, as: UTF8.self)
                let value = HLSRewriter.isDirectlyPlayable(text) ? HLSRewriter.sharpness(text) : -1
                if best == nil || value > bestScore {
                    best = loaded
                    bestScore = value
                }
                if bestScore >= 1920 * 1080 { break }
            } catch let error as TunnelError {
                if case .notPlaylist = error { sawNotPlaylist = true }
                last = error
            } catch {
                last = error
            }
        }
        if let best { return best }
        throw sawNotPlaylist ? TunnelError.notPlaylist : last
    }

    private func loadBest(_ url: URL) async throws -> LoadedPlaylist {
        let primary = try await resolve(url)
        let text = String(decoding: primary.data, as: UTF8.self)
        let playable = HLSRewriter.isDirectlyPlayable(text)
        let primaryScore = playable ? HLSRewriter.sharpness(text) : -1
        if playable, primaryScore >= HLSRewriter.hdThreshold { return primary }
        var probes: [URL] = []
        if let nested = PlaybackPlan.embeddedStream(url), nested != url, nested != primary.final { probes.append(nested) }
        for candidate in HLSRewriter.upgradeURLs(for: primary.final) where candidate != primary.final && !probes.contains(candidate) {
            probes.append(candidate)
        }
        guard !probes.isEmpty else { return primary }
        var best = primary
        var bestScore = primaryScore
        for candidate in await fetchPlayable(Array(probes.prefix(4)), timeout: 4) {
            let value = HLSRewriter.sharpness(String(decoding: candidate.data, as: UTF8.self))
            if value > bestScore {
                best = candidate
                bestScore = value
            }
        }
        return best
    }

    private func resolve(_ url: URL, allowEmbedded: Bool = true) async throws -> LoadedPlaylist {
        do {
            let (data, http) = try await fetch(url, timeout: 20)
            if allowEmbedded, [401, 403, 404, 410, 451, 502].contains(http.statusCode), let nested = PlaybackPlan.embeddedStream(url), nested != url {
                return try await resolve(nested, allowEmbedded: false)
            }
            guard (200..<300).contains(http.statusCode) else { throw TunnelError.unavailable(http.statusCode) }
            guard Self.isPlaylist(data, mime: http.mimeType) else { throw TunnelError.notPlaylist }
            return LoadedPlaylist(data: data, source: url, final: http.url ?? url)
        } catch let error as TunnelError {
            throw error
        } catch {
            if allowEmbedded, let nested = PlaybackPlan.embeddedStream(url), nested != url {
                return try await resolve(nested, allowEmbedded: false)
            }
            throw error
        }
    }

    private func fetchPlayable(_ urls: [URL], timeout: TimeInterval) async -> [LoadedPlaylist] {
        let session = playlistSession
        let requests = urls.map { authorized($0, timeout: timeout) }
        return await withTaskGroup(of: LoadedPlaylist?.self) { group in
            for request in requests {
                group.addTask {
                    guard let (data, response) = try? await session.data(for: request),
                          let http = response as? HTTPURLResponse,
                          (200..<300).contains(http.statusCode),
                          data.count <= 20 * 1024 * 1024,
                          let address = request.url,
                          PlaybackTunnel.isPlaylist(data, mime: http.mimeType) else { return nil }
                    let text = String(decoding: data, as: UTF8.self)
                    guard HLSRewriter.isDirectlyPlayable(text) else { return nil }
                    let final = http.url ?? address
                    return LoadedPlaylist(data: data, source: address, final: final)
                }
            }
            var found: [LoadedPlaylist] = []
            for await item in group {
                if let item { found.append(item) }
            }
            return found
        }
    }

    private func loadPlaylist(_ url: URL, allowUnwrap: Bool, timeout: TimeInterval = 20) async throws -> LoadedPlaylist {
        if allowUnwrap { return try await resolve(url) }
        let (data, http) = try await fetch(url, timeout: timeout)
        guard (200..<300).contains(http.statusCode) else { throw TunnelError.unavailable(http.statusCode) }
        guard Self.isPlaylist(data, mime: http.mimeType) else { throw TunnelError.notPlaylist }
        return LoadedPlaylist(data: data, source: url, final: http.url ?? url)
    }

    private func fetch(_ url: URL, timeout: TimeInterval = 20) async throws -> (Data, HTTPURLResponse) {
        let (data, response) = try await playlistSession.data(for: authorized(url, timeout: timeout))
        guard let http = response as? HTTPURLResponse else { throw TunnelError.unavailable(0) }
        guard data.count <= 20 * 1024 * 1024 else { throw TunnelError.unavailable(0) }
        return (data, http)
    }

    private func authorized(_ url: URL, timeout: TimeInterval = 20) -> URLRequest {
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: timeout)
        var fields = headers
        if (fields["User-Agent"] ?? "").isEmpty {
            fields["User-Agent"] = "Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.0 Mobile/15E148 Safari/604.1"
        }
        for (key, value) in fields where !value.isEmpty {
            let name = key.lowercased()
            if name != "host" && name != "content-length" { request.setValue(value, forHTTPHeaderField: key) }
        }
        return request
    }

    private func readHeaders(_ fd: Int32) -> String? {
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while data.count < 65536 {
            if data.range(of: Data([13, 10, 13, 10])) != nil { break }
            let count = recv(fd, &buffer, buffer.count, 0)
            if count <= 0 { break }
            data.append(buffer, count: count)
        }
        return String(data: data, encoding: .utf8) ?? String(data: data, encoding: .isoLatin1)
    }

    private func write(_ fd: Int32, status: Int, type: String, body: Data, head: Bool, header: String = "") {
        var payload = body
        var code = status
        var reason = status == 200 ? "OK" : status == 206 ? "Partial Content" : status == 404 ? "Not Found" : "Bad Gateway"
        var extra = "Accept-Ranges: bytes\r\n"
        if let range = Self.byteRange(header, length: body.count), range.lowerBound >= 0, range.lowerBound < body.count {
            let end = min(body.count - 1, range.upperBound - 1)
            payload = body.subdata(in: range.lowerBound..<(end + 1))
            code = 206
            reason = "Partial Content"
            extra += "Content-Range: bytes \(range.lowerBound)-\(end)/\(body.count)\r\n"
        }
        let headText = "HTTP/1.1 \(code) \(reason)\r\nContent-Type: \(type)\r\nContent-Length: \(payload.count)\r\nConnection: close\r\nCache-Control: no-store\r\n\(extra)\r\n"
        var bytes = Data(headText.utf8)
        if !head { bytes.append(payload) }
        bytes.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            var sent = 0
            while sent < raw.count {
                let count = Darwin.send(fd, base.advanced(by: sent), raw.count - sent, 0)
                if count <= 0 { break }
                sent += count
            }
        }
    }

    private static func isPlaylist(_ data: Data, mime: String?) -> Bool {
        var body = data.prefix(2048)
        if body.starts(with: [0xEF, 0xBB, 0xBF]) { body = body.dropFirst(3) }
        if body.starts(with: Data("#EXTM3U".utf8)) { return true }
        let type = mime?.lowercased() ?? ""
        return type.contains("mpegurl") || type.contains("m3u8")
    }

    private static func mediaType(_ url: URL, data: Data, mime: String?) -> String {
        if isPlaylist(data, mime: mime) { return "application/vnd.apple.mpegurl" }
        switch url.pathExtension.lowercased() {
        case "ts": return "video/MP2T"
        case "mp4", "m4s", "m4v", "cmfv", "cmfa": return "video/mp4"
        case "aac": return "audio/aac"
        default:
            if let mime, !mime.isEmpty { return mime }
            return "application/octet-stream"
        }
    }

    private static func byteRange(_ header: String, length: Int) -> Range<Int>? {
        guard let line = header.split(separator: "\r\n").first(where: { $0.lowercased().hasPrefix("range:") }) else { return nil }
        let value = line.drop(while: { $0 != ":" }).dropFirst().trimmingCharacters(in: .whitespaces)
        guard value.lowercased().hasPrefix("bytes=") else { return nil }
        let span = value.dropFirst(6)
        let parts = span.split(separator: "-", maxSplits: 1, omittingEmptySubsequences: false).map(String.init)
        guard let first = parts.first else { return nil }
        if first.isEmpty, let suffix = Int(parts.last ?? "") { return max(0, length - suffix)..<length }
        guard let start = Int(first), start < length else { return nil }
        let endInclusive = (parts.count > 1 && !parts[1].isEmpty ? Int(parts[1]) : nil) ?? (length - 1)
        return start..<min(length, endInclusive + 1)
    }

    private func encode(_ url: URL) -> String {
        Data(url.absoluteString.utf8).base64EncodedString().replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
    }

    private func decode(_ token: String) -> URL? {
        var text = token.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        text += String(repeating: "=", count: (4 - text.count % 4) % 4)
        guard let data = Data(base64Encoded: text), let raw = String(data: data, encoding: .utf8) else { return nil }
        return URL(string: raw)
    }
}

private extension NSLock {
    func sync<T>(_ body: () -> T) -> T { lock(); defer { unlock() }; return body() }
}

private final class FLVPump: NSObject, URLSessionDataDelegate {
    var onResponse: ((Int) -> Void)?
    var onData: ((Data) -> Void)?
    var onComplete: ((Error?) -> Void)?
    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse, completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        onResponse?((response as? HTTPURLResponse)?.statusCode ?? 0)
        completionHandler(.allow)
    }
    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) { onData?(data) }
    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) { onComplete?(error) }
}
