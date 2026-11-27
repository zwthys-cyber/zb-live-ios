import Foundation

/// Adjusts the audio decode timeline of muxed SC fMP4 while leaving video and sample data intact.
enum StripchatAudioTiming {
    static func timescales(in initialization: Data) -> [UInt32: UInt32] {
        let bytes = [UInt8](initialization)
        guard let moov = boxes(bytes, within: bytes.indices).first(where: { $0.name == "moov" }) else { return [:] }
        var tracks: [UInt32: UInt32] = [:]
        for track in boxes(bytes, within: moov.payload) where track.name == "trak" {
            let children = boxes(bytes, within: track.payload)
            guard let tkhd = children.first(where: { $0.name == "tkhd" }),
                  let media = children.first(where: { $0.name == "mdia" }) else { continue }
            let mediaChildren = boxes(bytes, within: media.payload)
            guard let handler = mediaChildren.first(where: { $0.name == "hdlr" }),
                  handler.payload.count >= 12,
                  String(decoding: bytes[(handler.payload.lowerBound + 8)..<(handler.payload.lowerBound + 12)], as: UTF8.self) == "soun",
                  let mdhd = mediaChildren.first(where: { $0.name == "mdhd" }),
                  let id = headerField(bytes, tkhd.payload), let scale = headerField(bytes, mdhd.payload),
                  id > 0, scale > 0 else { continue }
            tracks[id] = scale
        }
        return tracks
    }

    static func shiftingAudio(in fragment: Data, milliseconds: Int, timescales: [UInt32: UInt32]) -> Data {
        guard milliseconds != 0, !timescales.isEmpty else { return fragment }
        let offset = Int64(max(-1000, min(1000, milliseconds)))
        var bytes = [UInt8](fragment)
        for moof in boxes(bytes, within: bytes.indices) where moof.name == "moof" {
            for traf in boxes(bytes, within: moof.payload) where traf.name == "traf" {
                let children = boxes(bytes, within: traf.payload)
                guard let tfhd = children.first(where: { $0.name == "tfhd" }), tfhd.payload.count >= 8,
                      let scale = timescales[UInt32(integer(bytes, at: tfhd.payload.lowerBound + 4, size: 4))],
                      let tfdt = children.first(where: { $0.name == "tfdt" }), tfdt.payload.count >= 8 else { continue }
                let version = bytes[tfdt.payload.lowerBound]
                let size = version == 1 ? 8 : 4
                guard version <= 1, tfdt.payload.count >= 4 + size else { continue }
                let pointer = tfdt.payload.lowerBound + 4
                let time = integer(bytes, at: pointer, size: size)
                let ticks = offset * Int64(scale) / 1000
                let adjusted: UInt64
                if ticks < 0 {
                    let magnitude = UInt64(-ticks)
                    adjusted = time >= magnitude ? time - magnitude : 0
                } else {
                    let addition = time.addingReportingOverflow(UInt64(ticks))
                    guard !addition.overflow, size == 8 || addition.partialValue <= UInt64(UInt32.max) else { continue }
                    adjusted = addition.partialValue
                }
                for index in 0..<size {
                    bytes[pointer + index] = UInt8(truncatingIfNeeded: adjusted >> (8 * (size - index - 1)))
                }
            }
        }
        return Data(bytes)
    }

    private struct Box {
        let name: String
        let payload: Range<Int>
    }

    private static func boxes(_ bytes: [UInt8], within range: Range<Int>) -> [Box] {
        var boxes: [Box] = []
        var cursor = range.lowerBound
        while cursor + 8 <= range.upperBound {
            let shortSize = integer(bytes, at: cursor, size: 4)
            let name = String(decoding: bytes[(cursor + 4)..<(cursor + 8)], as: UTF8.self)
            var size = shortSize
            var header = 8
            if shortSize == 1 {
                guard cursor + 16 <= range.upperBound else { break }
                size = integer(bytes, at: cursor + 8, size: 8)
                header = 16
            } else if shortSize == 0 {
                size = UInt64(range.upperBound - cursor)
            }
            guard size >= UInt64(header), size <= UInt64(range.upperBound - cursor) else { break }
            let end = cursor + Int(size)
            boxes.append(Box(name: name, payload: (cursor + header)..<end))
            cursor = end
        }
        return boxes
    }

    private static func headerField(_ bytes: [UInt8], _ range: Range<Int>) -> UInt32? {
        guard let version = bytes[range].first, version <= 1 else { return nil }
        let offset = version == 1 ? 20 : 12
        guard range.count >= offset + 4 else { return nil }
        return UInt32(integer(bytes, at: range.lowerBound + offset, size: 4))
    }

    private static func integer(_ bytes: [UInt8], at start: Int, size: Int) -> UInt64 {
        bytes[start..<(start + size)].reduce(0) { ($0 << 8) | UInt64($1) }
    }
}
