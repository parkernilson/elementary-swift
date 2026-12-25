import AVFoundation
import XCTest
@testable import Elementary

final class AudioFileResourceDecodeTests: XCTestCase {
    private var stereoFixtureURL: URL {
        Bundle.module.url(forResource: "stereo-tone", withExtension: "wav", subdirectory: "Fixtures")!
    }

    // TODO: Verify this test uses realistic file contents. Maybe we should use
    // real .wav files.
    /// The stereo fixture is generated with the left channel ramping `0, 1000, 2000, 3000, ...`
    /// (mod 4) and the right channel as its exact negation, so this test can prove per-channel
    /// data survives the Swift/C++ boundary intact — not just that decoding didn't throw.
    func testDecodeAudioBufferResourcePreservesPerChannelSampleData() throws {
        let decoded = try decodeAudioBufferResource(fileURL: stereoFixtureURL)

        XCTAssertEqual(decoded.numChannels, 2)
        XCTAssertEqual(decoded.numSamples, 40)

        let left = decoded.samples(forChannel: 0)
        let right = decoded.samples(forChannel: 1)
        XCTAssertEqual(left.count, 40)
        XCTAssertEqual(right.count, 40)

        // frame 0: both channels are 0 — not very discriminating on its own, but checked anyway.
        XCTAssertEqual(left[0], 0, accuracy: 0.001)
        XCTAssertEqual(right[0], 0, accuracy: 0.001)

        // frame 1: left = 1000/32768, right = -1000/32768. A tolerance this tight only passes
        // if the channels are neither swapped, aliased, nor scrambled by the pointer rebuild.
        XCTAssertEqual(left[1], 1000.0 / 32768.0, accuracy: 0.001)
        XCTAssertEqual(right[1], -1000.0 / 32768.0, accuracy: 0.001)

        // frame 2: left = 2000/32768, right = -2000/32768.
        XCTAssertEqual(left[2], 2000.0 / 32768.0, accuracy: 0.001)
        XCTAssertEqual(right[2], -2000.0 / 32768.0, accuracy: 0.001)
    }

    /// A single `AVAudioFile.read(into:)` can return only part of a file, depending on its length and channels.
    func testDecodeAudioBufferResourceReadsWholeFiles() throws {
        for fileExtension in ["wav", "caf"] {
            for channelCount in 1...2 {
                for frameCount in [1_000, 22_050, 44_100, 441_000] {
                    let description = "\(channelCount)-channel \(fileExtension) with \(frameCount) frames"
                    let channels = (0..<channelCount).map { channel in
                        (0..<frameCount).map { Float(($0 + channel * 100) % 1_009) / 1_009 }
                    }
                    let url = try writeFile(channels, extension: fileExtension)
                    defer { try? FileManager.default.removeItem(at: url) }

                    let decoded: DecodedAudioBuffer
                    do {
                        decoded = try decodeAudioBufferResource(fileURL: url)
                    } catch {
                        XCTFail("\(description): \(error)")
                        continue
                    }

                    XCTAssertEqual(decoded.numChannels, channelCount, description)
                    XCTAssertEqual(decoded.numSamples, frameCount, description)
                    for channel in 0..<channelCount {
                        XCTAssertTrue(decoded.samples(forChannel: channel) == channels[channel], "\(description), channel \(channel)")
                    }
                }
            }
        }
    }

    /// Writes 32-bit float samples, so they come back exactly.
    private func writeFile(_ channels: [[Float]], extension fileExtension: String) throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString)
            .appendingPathExtension(fileExtension)
        let format = try XCTUnwrap(AVAudioFormat(
            standardFormatWithSampleRate: 44_100, channels: AVAudioChannelCount(channels.count)
        ))
        let frameCount = AVAudioFrameCount(channels[0].count)
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frameCount))
        buffer.frameLength = frameCount
        for (channel, samples) in channels.enumerated() {
            buffer.floatChannelData![channel].update(from: samples, count: samples.count)
        }
        // The file is only complete once it's released.
        try AVAudioFile(forWriting: url, settings: format.settings).write(from: buffer)
        return url
    }
}
