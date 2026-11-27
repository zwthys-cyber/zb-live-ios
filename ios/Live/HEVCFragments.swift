import Foundation

/// Writes HLS-compatible fragmented MP4 without decoding or re-encoding the source frames.
enum HEVCFragments {
    typealias Track = HEVCTransport.Track

    static func initialization(width: UInt16, height: UInt16, config: Data,
                               audio: Track?, audioConfig: Data?, channels: UInt16) -> Data {
        let fileType = box("ftyp", Data("iso6".utf8) + words(1) + Data("iso6mp41hvc1".utf8))
        var header = words(0, 0, 1_000, 0, 0x10000)
        header.appendBE(UInt16(0x0100))
        header.append(Data(count: 10))
        header.append(matrix)
        header.append(Data(count: 24))
        header.appendBE(UInt32(audio == nil ? 2 : 3))
        let video = sampleTable(videoEntry(width: width, height: height, config: config))
        var movie = full("mvhd", header)
        movie.append(track(id: 1, timescale: 90_000, width: width, height: height, table: video))
        var extends = full("trex", words(1, 1, 0, 0, 0))
        if let audio, let audioConfig {
            let table = sampleTable(audioEntry(rate: audio.timescale, config: audioConfig, channels: channels))
            movie.append(track(id: 2, timescale: audio.timescale, width: 0, height: 0, table: table))
            extends.append(full("trex", words(2, 1, 0, 0, 0)))
        }
        movie.append(box("mvex", extends))
        return fileType + box("moov", movie)
    }

    static func fragment(video: Track, audio: Track?) -> Data {
        let videoBytes = video.samples.reduce(0) { $0 + $1.data.count }
        let header = full("mfhd", words(UInt32(truncatingIfNeeded: video.start)))
        let first = trackFragment(video, id: 1, dataOffset: 0)
        let second = audio.map { trackFragment($0, id: 2, dataOffset: 0) } ?? Data()
        let offset = header.count + first.count + second.count + 16 // moof and mdat headers
        var moof = header + trackFragment(video, id: 1, dataOffset: UInt32(offset))
        if let audio { moof.append(trackFragment(audio, id: 2, dataOffset: UInt32(offset + videoBytes))) }

        var payload = Data()
        payload.reserveCapacity(videoBytes + (audio?.samples.reduce(0) { $0 + $1.data.count } ?? 0))
        for sample in video.samples { payload.append(sample.data) }
        for sample in audio?.samples ?? [] { payload.append(sample.data) }
        return box("moof", moof) + box("mdat", payload)
    }

    private static let matrix = words(0x10000, 0, 0, 0, 0x10000, 0, 0, 0, 0x40000000)

    private static func track(id: UInt32, timescale: UInt32, width: UInt16, height: UInt16, table: Data) -> Data {
        let isVideo = width > 0
        var trackHeader = words(0, 0, id, 0, 0, 0, 0, 0)
        trackHeader.appendBE(UInt16(isVideo ? 0 : 0x100))
        trackHeader.appendBE(UInt16(0))
        trackHeader.append(matrix)
        trackHeader.append(words(UInt32(width) << 16, UInt32(height) << 16))

        var mediaHeader = words(0, 0, timescale, 0)
        mediaHeader.appendBE(UInt16(0x55C4)) // und
        mediaHeader.appendBE(UInt16(0))
        let handler = words(0) + Data((isVideo ? "vide" : "soun").utf8) + Data(count: 13)
        let displayHeader = isVideo ? full("vmhd", Data(count: 8), flags: 1) : full("smhd", words(0))
        let reference = box("dinf", full("dref", words(1) + full("url ", Data(), flags: 1)))
        let media = full("mdhd", mediaHeader) + full("hdlr", handler)
            + box("minf", displayHeader + reference + table)
        return box("trak", full("tkhd", trackHeader, flags: 7) + box("mdia", media))
    }

    private static func sampleTable(_ entry: Data) -> Data {
        box("stbl", full("stsd", words(1) + entry) + full("stts", words(0))
            + full("stsc", words(0)) + full("stsz", words(0, 0)) + full("stco", words(0)))
    }

    private static func videoEntry(width: UInt16, height: UInt16, config: Data) -> Data {
        var entry = Data(count: 6)
        entry.appendBE(UInt16(1))
        entry.append(Data(count: 16))
        entry.appendBE(width)
        entry.appendBE(height)
        entry.append(words(0x480000, 0x480000, 0))
        entry.appendBE(UInt16(1))
        entry.append(Data(count: 32))
        entry.appendBE(UInt16(0x18))
        entry.appendBE(UInt16.max)
        return box("hvc1", entry + box("hvcC", config))
    }

    private static func audioEntry(rate: UInt32, config: Data, channels: UInt16) -> Data {
        var entry = Data(count: 6)
        entry.appendBE(UInt16(1))
        entry.append(Data(count: 8))
        entry.appendBE(channels)
        entry.appendBE(UInt16(16))
        entry.append(words(0, min(rate, 65_535) << 16))
        let decoder = descriptor(4, Data([0x40, 0x15]) + Data(count: 11) + descriptor(5, config))
        let es = descriptor(3, Data([0, 2, 0]) + decoder + descriptor(6, Data([2])))
        return box("mp4a", entry + full("esds", es))
    }

    private static func descriptor(_ tag: UInt8, _ payload: Data) -> Data {
        Data([tag, UInt8(payload.count)]) + payload
    }

    private static func trackFragment(_ track: Track, id: UInt32, dataOffset: UInt32) -> Data {
        let header = full("tfhd", words(id), flags: 0x020000)
        var base = Data()
        base.appendBE(track.start)
        var run = words(UInt32(track.samples.count), dataOffset)
        for sample in track.samples {
            run.append(words(sample.duration, UInt32(sample.data.count)))
            if id == 1 {
                run.append(words(sample.sync ? 0x02000000 : 0x01010000, UInt32(bitPattern: sample.offset)))
            }
        }
        return box("traf", header + full("tfdt", base, version: 1)
            + full("trun", run, flags: id == 1 ? 0x000F01 : 0x000301, version: id == 1 ? 1 : 0))
    }

    private static func words(_ values: UInt32...) -> Data {
        var data = Data()
        for value in values { data.appendBE(value) }
        return data
    }

    private static func full(_ type: String, _ payload: Data, flags: UInt32 = 0, version: UInt32 = 0) -> Data {
        box(type, words((version << 24) | flags) + payload)
    }

    private static func box(_ type: String, _ payload: Data) -> Data {
        words(UInt32(8 + payload.count)) + Data(type.utf8) + payload
    }
}

extension Data {
    mutating func appendBE<T: FixedWidthInteger>(_ value: T) {
        var encoded = value.bigEndian
        Swift.withUnsafeBytes(of: &encoded) { append(contentsOf: $0) }
    }
}
