import Foundation

/// Rebuilds a codec configuration record (`hvcC`, `avcC`) that carries no parameter sets from the
/// parameter sets in the first keyframe. Matroska files from some encoders keep VPS/SPS/PPS only in the
/// stream; with `empty_moov` the sample description is written before any packet, so the MP4 would
/// describe a stream AVPlayer cannot configure ("media cannot be used on this device").
enum ParameterSetRecord {
    /// The record with the keyframe's parameter sets added, or nil when the record is not a length-prefixed
    /// one without parameter sets (already complete, Annex B, another codec) or the keyframe has none.
    static func completed(codec: Codec, record: [UInt8], keyframe: [UInt8]) -> [UInt8]? {
        switch codec {
        case .hevc: return completedHEVC(record, keyframe)
        case .h264: return completedAVC(record, keyframe)
        }
    }

    enum Codec { case hevc, h264 }

    /// True for a length-prefixed record that lists no parameter sets.
    static func needsParameterSets(codec: Codec, record: [UInt8]) -> Bool {
        switch codec {
        case .hevc: return record.count == 23 && record[0] == 1 && record[22] == 0
        case .h264: return record.count == 7 && record[0] == 1 && record[5] & 0x1F == 0 && record[6] == 0
        }
    }

    private static func completedHEVC(_ record: [UInt8], _ keyframe: [UInt8]) -> [UInt8]? {
        // 23 header bytes; numOfArrays (the last) is 0 and nothing follows.
        guard record.count == 23, record[0] == 1, record[22] == 0 else { return nil }
        let units = nalUnits(of: keyframe, lengthSize: Int(record[21] & 3) + 1)
        var arrays: [(type: UInt8, units: [ArraySlice<UInt8>])] = []
        for type: UInt8 in [32, 33, 34] {
            let found = units.filter { $0.count > 2 && ($0[$0.startIndex] >> 1) & 0x3F == type && $0[$0.startIndex + 1] & 0xF8 == 0 }
            if !found.isEmpty { arrays.append((type, unique(found))) }
        }
        guard arrays.count == 3 else { return nil }
        var out = Array(record.dropLast())
        out.append(UInt8(arrays.count))
        for array in arrays {
            out.append(0x80 | array.type)
            out += be16(array.units.count)
            for unit in array.units { out += be16(unit.count) + unit }
        }
        return out
    }

    private static func completedAVC(_ record: [UInt8], _ keyframe: [UInt8]) -> [UInt8]? {
        // version, profile, compatibility, level, length size, numOfSPS 0, numOfPPS 0.
        guard record.count == 7, record[0] == 1, record[5] & 0x1F == 0, record[6] == 0 else { return nil }
        let units = nalUnits(of: keyframe, lengthSize: Int(record[4] & 3) + 1)
        let sps = unique(units.filter { $0.count > 3 && $0[$0.startIndex] & 0x1F == 7 })
        let pps = unique(units.filter { $0.count > 1 && $0[$0.startIndex] & 0x1F == 8 })
        guard !sps.isEmpty, !pps.isEmpty, sps.count < 32, pps.count < 256 else { return nil }
        var out = Array(record[0..<5])
        // A record without parameter sets carries no profile; take it from the first SPS (after its header byte).
        if record[1] == 0, let first = sps.first {
            out[1] = first[first.startIndex + 1]
            out[2] = first[first.startIndex + 2]
            out[3] = first[first.startIndex + 3]
        }
        out.append(0xE0 | UInt8(sps.count))
        for unit in sps { out += be16(unit.count) + unit }
        out.append(UInt8(pps.count))
        for unit in pps { out += be16(unit.count) + unit }
        return out
    }

    /// The NAL units of a packet of length-prefixed units; a truncated tail ends the walk.
    static func nalUnits(of packet: [UInt8], lengthSize: Int) -> [ArraySlice<UInt8>] {
        guard (1...4).contains(lengthSize) else { return [] }
        var units: [ArraySlice<UInt8>] = []
        var offset = 0
        while offset + lengthSize <= packet.count {
            var length = 0
            for i in 0..<lengthSize { length = length << 8 | Int(packet[offset + i]) }
            offset += lengthSize
            guard length > 0, offset + length <= packet.count else { break }
            units.append(packet[offset..<offset + length])
            offset += length
        }
        return units
    }

    private static func unique(_ units: [ArraySlice<UInt8>]) -> [ArraySlice<UInt8>] {
        var seen: [ArraySlice<UInt8>] = []
        for unit in units where !seen.contains(unit) { seen.append(unit) }
        return seen
    }

    private static func be16(_ value: Int) -> [UInt8] { [UInt8(value >> 8 & 0xFF), UInt8(value & 0xFF)] }
}
