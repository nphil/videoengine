import Testing
@testable import VideoEngine

struct ParameterSetRecordTests {
    /// The 23-byte record of Blue Planet III's Matroska CodecPrivate: no arrays, 4-byte lengths.
    static let emptyHVCC: [UInt8] = [
        1, 2, 0x20, 0, 0, 0, 0, 0, 0x90, 0, 0, 0, 0x99, 0, 0, 0, 1, 2, 2, 0, 0, 0x4f, 0,
    ]

    static let vps: [UInt8] = [0x40, 0x01, 0x0C, 0x01]
    static let sps: [UInt8] = [0x42, 0x01, 0x02, 0x03, 0x04]
    static let pps: [UInt8] = [0x44, 0x01, 0xC1]
    static let idr: [UInt8] = [0x26, 0x01, 0xAA, 0xBB]

    static func prefixed(_ units: [[UInt8]]) -> [UInt8] {
        units.flatMap { [0, 0, 0, UInt8($0.count)] + $0 }
    }

    @Test func hevcRecordWithoutArraysGainsTheKeyframesParameterSets() throws {
        let keyframe = Self.prefixed([Self.vps, Self.sps, Self.pps, Self.idr])
        let record = try #require(ParameterSetRecord.completed(codec: .hevc, record: Self.emptyHVCC, keyframe: keyframe))
        #expect(Array(record[0..<22]) == Array(Self.emptyHVCC[0..<22]))
        #expect(record[22] == 3)
        let expected: [UInt8] = [0xA0, 0, 1, 0, 4] + Self.vps + [0xA1, 0, 1, 0, 5] + Self.sps + [0xA2, 0, 1, 0, 3] + Self.pps
        #expect(Array(record[23...]) == expected)
    }

    @Test func completeAnnexBOrParameterlessInputsStayUnchanged() {
        var complete = Self.emptyHVCC
        complete[22] = 1
        complete += [0xA0, 0, 1, 0, 4] + Self.vps
        let keyframe = Self.prefixed([Self.vps, Self.sps, Self.pps, Self.idr])
        #expect(!ParameterSetRecord.needsParameterSets(codec: .hevc, record: complete))
        #expect(ParameterSetRecord.needsParameterSets(codec: .hevc, record: Self.emptyHVCC))
        #expect(ParameterSetRecord.completed(codec: .hevc, record: complete, keyframe: keyframe) == nil)
        #expect(ParameterSetRecord.completed(codec: .hevc, record: [0, 0, 0, 1, 0x40, 1], keyframe: keyframe) == nil)
        #expect(ParameterSetRecord.completed(codec: .hevc, record: Self.emptyHVCC, keyframe: Self.prefixed([Self.idr])) == nil)
    }

    @Test func avcRecordWithoutParameterSetsGainsThem() throws {
        let sps: [UInt8] = [0x67, 100, 0, 40, 0xAC]
        let pps: [UInt8] = [0x68, 0xEE, 0x3C]
        let keyframe = Self.prefixed([sps, pps, [0x65, 0x88]])
        let record = try #require(
            ParameterSetRecord.completed(codec: .h264, record: [1, 0, 0, 0, 0xFF, 0xE0, 0], keyframe: keyframe)
        )
        #expect(record == [1, 100, 0, 40, 0xFF, 0xE1, 0, 5] + sps + [1, 0, 3] + pps)
    }
}
