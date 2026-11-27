import CoreMedia
import Foundation

/// Demultiplexes clear HEVC/AAC transport-stream segments into their original access units.
struct HEVCTransport {
    struct Sample {
        var data: Data
        var duration: UInt32
        var offset: Int32 = 0
        var sync = true
    }

    struct Track {
        let timescale: UInt32
        let start: UInt64
        var samples: [Sample]
    }

    enum Failure: Error { case invalidVideo }

    let video: Track
    let audio: Track?
    let parameterSets: [Data]
    let audioConfig: Data?
    let channels: UInt16

    static func videoType(in data: Data) -> UInt8? {
        layout([UInt8](data))?.videoType
    }

    init(_ data: Data) throws {
        let bytes = [UInt8](data)
        guard let layout = Self.layout(bytes), layout.videoType == 0x24 else { throw Failure.invalidVideo }

        let packets = Self.pes(bytes, layout: layout)
        var sets: [UInt8: Data] = [:]
        var units: [(time: UInt64, sample: Sample)] = []
        for packet in packets[layout.videoPID] ?? [] {
            var data = Data()
            var hasPicture = false
            var sync = false
            for nal in Self.nals(packet.data) {
                let type = (nal[nal.startIndex] >> 1) & 0x3F
                if (32...34).contains(type) {
                    sets[type] = Data(nal)
                    continue
                }
                if type == 35 { continue }
                if type < 32 { hasPicture = true; sync = sync || (16...23).contains(type) }
                data.appendBE(UInt32(nal.count))
                data.append(contentsOf: nal)
            }
            guard hasPicture else { continue }
            let offset = Self.clockDelta(packet.pts, from: packet.dts)
            guard let composition = Int32(exactly: offset) else { continue }
            units.append((packet.dts, Sample(data: data, duration: 0, offset: composition, sync: sync)))
        }

        let parameterSets = [UInt8(32), 33, 34].compactMap { sets[$0] }
        guard let start = units.first?.time else { throw Failure.invalidVideo }
        var lastDuration: UInt32 = 3_000
        for index in units.indices {
            if index + 1 < units.count {
                let duration = Self.clockDelta(units[index + 1].time, from: units[index].time)
                if duration > 0, duration < 90_000 { lastDuration = UInt32(duration) }
            }
            units[index].sample.duration = lastDuration
        }

        video = Track(timescale: 90_000, start: start, samples: units.map(\.sample))
        self.parameterSets = parameterSets
        let audioFrames = Self.aac(layout.audioPID.flatMap { packets[$0] } ?? [])
        audio = audioFrames?.track
        audioConfig = audioFrames?.config
        channels = audioFrames?.channels ?? 0
    }

    func initialization() throws -> Data {
        guard parameterSets.count == 3 else { throw Failure.invalidVideo }
        // Core Media generates the HEVC sample description from the source VPS/SPS/PPS.
        let buffers = parameterSets.map { bytes -> UnsafeMutablePointer<UInt8> in
            let pointer = UnsafeMutablePointer<UInt8>.allocate(capacity: bytes.count)
            bytes.copyBytes(to: pointer, count: bytes.count)
            return pointer
        }
        defer { buffers.forEach { $0.deallocate() } }
        let pointers: [UnsafePointer<UInt8>] = buffers.map { UnsafePointer($0) }
        let sizes = parameterSets.map(\.count)
        var format: CMFormatDescription?
        let status = CMVideoFormatDescriptionCreateFromHEVCParameterSets(
            allocator: kCFAllocatorDefault, parameterSetCount: pointers.count,
            parameterSetPointers: pointers, parameterSetSizes: sizes, nalUnitHeaderLength: 4,
            extensions: nil, formatDescriptionOut: &format
        )
        guard status == noErr, let format,
              let atoms = CMFormatDescriptionGetExtension(format, extensionKey: kCMFormatDescriptionExtension_SampleDescriptionExtensionAtoms) as? [String: Any],
              let hvcc = atoms["hvcC"] as? Data else { throw Failure.invalidVideo }
        let dimensions = CMVideoFormatDescriptionGetDimensions(format)
        guard dimensions.width > 0, dimensions.height > 0,
              let width = UInt16(exactly: dimensions.width), let height = UInt16(exactly: dimensions.height) else { throw Failure.invalidVideo }
        return HEVCFragments.initialization(width: width, height: height, config: hvcc,
                                            audio: audio, audioConfig: audioConfig, channels: channels)
    }

    func fragment() -> Data {
        HEVCFragments.fragment(video: video, audio: audio)
    }

    private struct Layout {
        let videoPID: Int
        let videoType: UInt8
        let audioPID: Int?
    }

    private static func layout(_ bytes: [UInt8]) -> Layout? {
        var pmtPID: Int?
        for offset in stride(from: 0, to: bytes.count, by: 188) {
            guard let packet = packet(bytes, offset: offset), packet.start,
                  let first = packet.payload.first else { continue }
            let start = packet.payload.startIndex + Int(first) + 1
            guard start + 3 <= packet.payload.endIndex else { continue }
            let length = (Int(bytes[start + 1] & 0x0F) << 8) | Int(bytes[start + 2])
            let end = min(start + 3 + length - 4, packet.payload.endIndex)
            if packet.pid == 0, bytes[start] == 0, start + 12 <= end {
                for entry in stride(from: start + 8, to: end - 3, by: 4) where bytes[entry] != 0 || bytes[entry + 1] != 0 {
                    pmtPID = pid(bytes[entry + 2], bytes[entry + 3])
                    break
                }
            } else if packet.pid == pmtPID, bytes[start] == 2, start + 12 <= end {
                var cursor = start + 12 + length12(bytes[start + 10], bytes[start + 11])
                var video: (Int, UInt8)?
                var audio: Int?
                while cursor + 5 <= end {
                    let type = bytes[cursor]
                    let id = pid(bytes[cursor + 1], bytes[cursor + 2])
                    if type == 0x24 || type == 0x1B { video = (id, type) }
                    if type == 0x0F { audio = id }
                    cursor += 5 + length12(bytes[cursor + 3], bytes[cursor + 4])
                }
                if let video { return Layout(videoPID: video.0, videoType: video.1, audioPID: audio) }
            }
        }
        return nil
    }

    private static func packet(_ bytes: [UInt8], offset: Int) -> (pid: Int, start: Bool, payload: ArraySlice<UInt8>)? {
        let end = offset + 188
        guard end <= bytes.count, bytes[offset] == 0x47, bytes[offset + 1] & 0x80 == 0,
              bytes[offset + 3] & 0x10 != 0 else { return nil }
        var start = offset + 4
        if bytes[offset + 3] & 0x20 != 0 { start += 1 + Int(bytes[start]) }
        guard start < end else { return nil }
        return (pid(bytes[offset + 1], bytes[offset + 2]), bytes[offset + 1] & 0x40 != 0, bytes[start..<end])
    }

    private static func pid(_ high: UInt8, _ low: UInt8) -> Int { (Int(high & 0x1F) << 8) | Int(low) }
    private static func length12(_ high: UInt8, _ low: UInt8) -> Int { (Int(high & 0x0F) << 8) | Int(low) }

    private struct PES {
        let dts: UInt64
        let pts: UInt64
        let data: [UInt8]

        init?(_ bytes: [UInt8]) {
            guard bytes.count >= 14, bytes[0] == 0, bytes[1] == 0, bytes[2] == 1,
                  bytes[7] & 0x80 != 0, bytes[8] >= 5 else { return nil }
            let hasDTS = bytes[7] & 0x40 != 0
            guard !hasDTS || bytes.count >= 19 && bytes[8] >= 10 else { return nil }
            let start = 9 + Int(bytes[8])
            let size = (Int(bytes[4]) << 8) | Int(bytes[5])
            let end = size == 0 ? bytes.count : min(bytes.count, 6 + size)
            guard start < end else { return nil }
            pts = Self.timestamp(bytes, at: 9)
            dts = hasDTS ? Self.timestamp(bytes, at: 14) : pts
            data = Array(bytes[start..<end])
        }

        private static func timestamp(_ bytes: [UInt8], at i: Int) -> UInt64 {
            (UInt64(bytes[i] & 0x0E) << 29) | (UInt64(bytes[i + 1]) << 22)
                | (UInt64(bytes[i + 2] & 0xFE) << 14) | (UInt64(bytes[i + 3]) << 7)
                | UInt64(bytes[i + 4] >> 1)
        }
    }

    private static func pes(_ bytes: [UInt8], layout: Layout) -> [Int: [PES]] {
        var results: [Int: [PES]] = [:]
        var pending: [Int: [UInt8]] = [:]
        for offset in stride(from: 0, to: bytes.count, by: 188) {
            guard let packet = packet(bytes, offset: offset),
                  packet.pid == layout.videoPID || packet.pid == layout.audioPID else { continue }
            if packet.start {
                if let previous = pending.removeValue(forKey: packet.pid), let pes = PES(previous) {
                    results[packet.pid, default: []].append(pes)
                }
                pending[packet.pid] = []
            }
            if pending[packet.pid] != nil { pending[packet.pid]?.append(contentsOf: packet.payload) }
        }
        for (pid, data) in pending {
            if let pes = PES(data) { results[pid, default: []].append(pes) }
        }
        return results
    }

    private static func nals(_ bytes: [UInt8]) -> [ArraySlice<UInt8>] {
        var units: [ArraySlice<UInt8>] = []
        var cursor = 0
        var start: Int?
        while cursor + 2 < bytes.count {
            if bytes[cursor] == 0, bytes[cursor + 1] == 0 {
                let length = bytes[cursor + 2] == 1 ? 3
                    : (cursor + 3 < bytes.count && bytes[cursor + 2] == 0 && bytes[cursor + 3] == 1 ? 4 : 0)
                if length > 0 {
                    if let start, cursor - start >= 2 { units.append(bytes[start..<cursor]) }
                    cursor += length
                    start = cursor
                    continue
                }
            }
            cursor += 1
        }
        if let start, bytes.count - start >= 2 { units.append(bytes[start...]) }
        return units
    }

    private static func clockDelta(_ value: UInt64, from base: UInt64) -> Int64 {
        let period: Int64 = 1 << 33
        let diff = Int64(value) - Int64(base)
        if diff < -period / 2 { return diff + period }
        if diff > period / 2 { return diff - period }
        return diff
    }

    private struct AACFrames {
        let track: Track
        let config: Data
        let channels: UInt16
    }

    private static func aac(_ packets: [PES]) -> AACFrames? {
        let rates: [UInt32] = [96000, 88200, 64000, 48000, 44100, 32000, 24000, 22050, 16000, 12000, 11025, 8000, 7350]
        var frames: [Sample] = []
        var info: (rate: UInt32, start: UInt64, config: Data, channels: UInt16)?
        for packet in packets {
            let bytes = packet.data
            var cursor = 0
            while cursor + 7 <= bytes.count {
                guard bytes[cursor] == 0xFF, bytes[cursor + 1] & 0xF6 == 0xF0 else { break }
                let profile = (bytes[cursor + 2] >> 6) + 1
                let frequency = (bytes[cursor + 2] >> 2) & 0x0F
                let channels = ((bytes[cursor + 2] & 1) << 2) | (bytes[cursor + 3] >> 6)
                let header = bytes[cursor + 1] & 1 == 0 ? 9 : 7
                let length = (Int(bytes[cursor + 3] & 3) << 11) | (Int(bytes[cursor + 4]) << 3) | Int(bytes[cursor + 5] >> 5)
                guard Int(frequency) < rates.count, channels > 0, length > header, cursor + length <= bytes.count,
                      bytes[cursor + 6] & 3 == 0 else { break }
                if info == nil {
                    let rate = rates[Int(frequency)]
                    let config = Data([(profile << 3) | (frequency >> 1), ((frequency & 1) << 7) | (channels << 3)])
                    info = (rate, (packet.pts * UInt64(rate) + 45_000) / 90_000, config, UInt16(channels == 7 ? 8 : channels))
                }
                frames.append(Sample(data: Data(bytes[(cursor + header)..<(cursor + length)]), duration: 1024))
                cursor += length
            }
        }
        guard let info, !frames.isEmpty else { return nil }
        return AACFrames(track: Track(timescale: info.rate, start: info.start, samples: frames),
                         config: info.config, channels: info.channels)
    }
}
