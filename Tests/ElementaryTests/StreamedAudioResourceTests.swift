import AVFoundation
import XCTest
@testable import Elementary

final class StreamedAudioResourceTests: XCTestCase {
    private let blockSize = 512

    private func makeFile(_ channels: [[Float]]) throws -> URL {
        let url = try writeFile(channels, extension: "caf")
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }

    /// Every frame is different from the ones around it, so playing from the wrong place shows.
    private func ramp(frameCount: Int, step: Int = 7) -> [Float] {
        (0..<frameCount).map { Float($0 * step % 10_007) / 10_007 }
    }

    /// Writes a tone that gets higher, so that every part of the file is different.
    private func makeCompressedFile(
        _ formatID: AudioFormatID, sampleRate: Double, frameCount: Int, extension fileExtension: String
    ) throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).\(fileExtension)")
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        let file = try AVAudioFile(forWriting: url, settings: [
            AVFormatIDKey: formatID, AVSampleRateKey: sampleRate, AVNumberOfChannelsKey: 1,
        ])
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(
            pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(frameCount)
        ))
        buffer.frameLength = buffer.frameCapacity
        for frame in 0..<frameCount {
            let time = Double(frame) / sampleRate
            buffer.floatChannelData![0][frame] = Float(0.5 * sin(2 * .pi * (200 + 100 * time) * time))
        }
        try file.write(from: buffer)
        return url
    }

    /// Plays a graph, and returns each channel of its output.
    private func play(
        _ resource: AudioResource, blocks: Int, channels channelCount: Int = 1, readsFile: Bool = true,
        events: ((String, Value) -> Void)? = nil, graph: () -> [NodeRepr]
    ) throws -> [[Float]] {
        let runtime = Runtime(sampleRate: 44_100, blockSize: Int32(blockSize))
        try runtime.addAudioResource(name: "file", resource)
        let renderer = Renderer(runtime)
        XCTAssertTrue(renderer.renderGraph(graphs: graph()).isOk)
        // A new start offset is read in the background.
        if readsFile { AudioResource.readRequestedFileParts() }
        return process(runtime, blocks: blocks, channels: channelCount, readsFile: readsFile, events: events)
    }

    private func process(
        _ runtime: Runtime, blocks: Int, channels channelCount: Int = 1, readsFile: Bool = true,
        events: ((String, Value) -> Void)? = nil
    ) -> [[Float]] {
        var output = [[Float]](repeating: [], count: channelCount)
        let buffers = (0..<channelCount).map { _ in UnsafeMutablePointer<Float>.allocate(capacity: blockSize) }
        defer { buffers.forEach { $0.deallocate() } }
        var pointers: [UnsafeMutablePointer<Float>?] = buffers
        for _ in 0..<blocks {
            runtime.process(outputChannelData: &pointers, numChannels: channelCount, numFrames: blockSize)
            for channel in 0..<channelCount {
                output[channel] += UnsafeBufferPointer(start: buffers[channel], count: blockSize)
            }
            if readsFile { AudioResource.readRequestedFileParts() }
            if let events { runtime.processQueuedEvents(eventCallback: events) }
        }
        return output
    }

    private func sample(startOffset: Double? = nil, mode: String? = nil, rate: Double = 1) -> [NodeRepr] {
        [El.sample(
            SampleProps(path: "file", mode: mode, startOffset: startOffset),
            trigger: El.constant(1, key: nil), rate: El.constant(rate, key: nil)
        )]
    }

    /// Plays the file from memory and from disk, and expects the same output.
    private func assertSoundsTheSame(
        _ url: URL, blocks: Int, channels: Int = 1, accuracy: Float = 0, _ description: String = "",
        graph: () -> [NodeRepr]
    ) throws {
        let memory = try play(AudioResource(contentsOf: url, storage: .memory), blocks: blocks, channels: channels, graph: graph)
        var eventNames: [String] = []
        let disk = try play(
            AudioResource(contentsOf: url, storage: .disk), blocks: blocks, channels: channels,
            events: { name, _ in eventNames.append(name) }, graph: graph
        )

        XCTAssertEqual(eventNames, [], description)
        for channel in 0..<channels {
            XCTAssertGreaterThan(memory[channel].map(abs).max() ?? 0, 0.1, description)
            let difference = zip(memory[channel], disk[channel]).map { abs($0 - $1) }.max() ?? .infinity
            XCTAssertLessThanOrEqual(difference, accuracy, "\(description), channel \(channel)")
        }
    }

    // MARK: Choosing where the samples are

    func testStreamsLongFilesByDefault() async throws {
        let short = try makeFile([[Float](repeating: 0.5, count: 44_100)])
        let long = try makeFile([[Float](repeating: 0.5, count: 2_500_001)])

        let shortResource = try await AudioResource(contentsOf: short)
        let longResource = try await AudioResource(contentsOf: long)
        let longInMemory = try await AudioResource(contentsOf: long, storage: .memory)
        let shortOnDisk = try await AudioResource(contentsOf: short, storage: .disk)

        XCTAssertFalse(shortResource.isStreamed)
        XCTAssertTrue(longResource.isStreamed)
        XCTAssertFalse(longInMemory.isStreamed)
        XCTAssertTrue(shortOnDisk.isStreamed)
        XCTAssertEqual(longResource.frameCount, 2_500_001)
        XCTAssertEqual(longResource.channelCount, 1)
    }

    func testShortcutLoadsIntoMemory() throws {
        let runtime = Runtime(sampleRate: 44_100, blockSize: Int32(blockSize))
        try runtime.addAudioResource(name: "file", fileURL: makeFile([[Float](repeating: 0.5, count: 2_500_001)]))

        // Tables only play from memory.
        let table = El.table(TableProps(path: "file"), t: El.constant(0.5, key: nil))
        XCTAssertTrue(Renderer(runtime).renderGraph(graphs: [table]).isOk)
    }

    func testTablesRejectStreamedFiles() throws {
        let runtime = Runtime(sampleRate: 44_100, blockSize: Int32(blockSize))
        try runtime.addAudioResource(
            name: "file", AudioResource(contentsOf: makeFile([ramp(frameCount: 1_000)]), storage: .disk)
        )

        let table = El.table(TableProps(path: "file"), t: El.constant(0.5, key: nil))
        XCTAssertFalse(Renderer(runtime).renderGraph(graphs: [table]).isOk)
    }

    // MARK: Playing

    func testSoundsTheSameAsFromMemory() throws {
        let url = try makeFile([ramp(frameCount: 300_000), ramp(frameCount: 300_000, step: 11)])

        try assertSoundsTheSame(url, blocks: 620, "whole file") { sample() }
        try assertSoundsTheSame(url, blocks: 100, "fast") { sample(rate: 4) }
        try assertSoundsTheSame(url, blocks: 620, "loop") { sample(startOffset: 200_000, mode: "loop") }
        try assertSoundsTheSame(url, blocks: 620, channels: 2, "mc.sample") {
            El.mcSample(MCSampleProps(path: "file"), channels: 2, gate: El.constant(1, key: nil))
        }
    }

    /// Reading part of a compressed file has to find the exact frame, and some decoders need a warm-up.
    func testSeeksExactlyInCompressedFiles() throws {
        let formats: [(AudioFormatID, Double, String, Float)] = [
            (kAudioFormatMPEG4AAC, 44_100, "m4a", 0.0001),
            (kAudioFormatAppleLossless, 44_100, "m4a", 0),
            (kAudioFormatFLAC, 44_100, "flac", 0),
            (kAudioFormatOpus, 48_000, "caf", 0.0001),
        ]
        for (formatID, sampleRate, fileExtension, accuracy) in formats {
            let url = try makeCompressedFile(
                formatID, sampleRate: sampleRate, frameCount: 400_000, extension: fileExtension
            )
            let samples = try AudioResource(contentsOf: url, storage: .memory).samples(forChannel: 0)
            let file = try StreamedAudioFile(AVAudioFile(forReading: url))
            var part = [Float](repeating: 0, count: 10_000)

            // In and out of order, across reads, and up to the end
            for start in [0, 300_000, 310_000, 100_001, 50_000, samples.count - 10_000, 8_191] {
                let count = part.withUnsafeMutableBufferPointer { buffer in
                    var channel = buffer.baseAddress!
                    return file.read(from: start, into: &channel, count: 10_000)
                }
                XCTAssertEqual(count, 10_000, "\(fileExtension) at \(start)")
                let difference = zip(part, samples[start...]).map { abs($0 - $1) }.max() ?? .infinity
                XCTAssertLessThanOrEqual(difference, accuracy, "\(fileExtension), format \(formatID), at \(start)")
            }
        }
    }

    func testReadsInTheBackground() async throws {
        let samples = ramp(frameCount: 200_000)
        let resource = try await AudioResource(contentsOf: makeFile([samples]), storage: .disk)
        let runtime = Runtime(sampleRate: 44_100, blockSize: Int32(blockSize))
        try runtime.addAudioResource(name: "file", resource)
        XCTAssertTrue(Renderer(runtime).renderGraph(graphs: sample()).isOk)

        // The start is in memory. Playing it asks for the rest, which nothing here reads.
        var events: [String] = []
        _ = process(runtime, blocks: 60, readsFile: false, events: { name, _ in events.append(name) })
        try await Task.sleep(for: .milliseconds(500))
        let output = process(runtime, blocks: 40, readsFile: false, events: { name, _ in events.append(name) })

        XCTAssertEqual(events, [])
        XCTAssertEqual(try XCTUnwrap(output[0].last), samples[100 * blockSize - 1], accuracy: 0.001)
    }

    func testTwoRuntimesShareAStreamedFile() throws {
        var resource: AudioResource? = try AudioResource(contentsOf: makeFile([ramp(frameCount: 200_000)]), storage: .disk)
        let runtimes = [0, 1].map { _ in Runtime(sampleRate: 44_100, blockSize: Int32(blockSize)) }
        for runtime in runtimes {
            try runtime.addAudioResource(name: "file", XCTUnwrap(resource))
            XCTAssertTrue(Renderer(runtime).renderGraph(graphs: sample()).isOk)
        }
        resource = nil

        let outputs = runtimes.map { process($0, blocks: 200) }

        XCTAssertEqual(outputs[0], outputs[1])
        XCTAssertGreaterThan(try XCTUnwrap(outputs[0][0].suffix(blockSize).max()), 0.1)
    }

    /// Mostly useful with ThreadSanitizer.
    func testRuntimesOnDifferentThreadsShareAStreamedFile() throws {
        let resource = try AudioResource(contentsOf: makeFile([ramp(frameCount: 400_000)]), storage: .disk)

        DispatchQueue.concurrentPerform(iterations: 4) { _ in
            let runtime = Runtime(sampleRate: 44_100, blockSize: 512)
            do {
                try runtime.addAudioResource(name: "file", resource)
            } catch {
                return XCTFail("\(error)")
            }
            let renderer = Renderer(runtime)
            for index in 0..<200 {
                let node = El.sample(
                    SampleProps(path: "file", key: "sample", startOffset: Double(100_000 + index % 4 * 50_000)),
                    trigger: El.constant(1, key: nil), rate: El.constant(1, key: nil)
                )
                XCTAssertTrue(renderer.renderGraph(graphs: [node]).isOk)
            }
        }
    }

    // MARK: Problems

    func testReportsLateSamples() throws {
        let resource = try AudioResource(contentsOf: makeFile([ramp(frameCount: 400_000)]), storage: .disk)
        var late: [Value] = []

        // Nothing waits for the disk here, and this plays much faster than it can be read.
        _ = try play(resource, blocks: 20, readsFile: false, events: { name, payload in
            if name == "streamLate" { late.append(payload) }
        }) { sample(rate: 64) }

        guard case .object(let payload)? = late.first, case .number(let frames)? = payload["frames"] else {
            return XCTFail("Expected a streamLate event with frames, got \(late)")
        }
        XCTAssertEqual(payload["path"], "file")
        XCTAssertGreaterThan(frames, 0)
    }

    func testReportsSamplesThatCannotBeRead() throws {
        let url = try makeFile([ramp(frameCount: 400_000)])
        let resource = try AudioResource(contentsOf: url, storage: .disk)
        let file = try FileHandle(forWritingTo: url)
        try file.truncate(atOffset: 200_000)
        try file.close()
        var names: Set<String> = []

        let output = try play(resource, blocks: 300, events: { name, _ in names.insert(name) }) { sample() }

        XCTAssertEqual(names, ["streamError"])
        XCTAssertEqual(output[0].last, 0)
    }

    func testThrowsIfTheStartCannotBeRead() throws {
        let url = try makeFile([ramp(frameCount: 100_000)])
        let file = try StreamedAudioFile(AVAudioFile(forReading: url))
        let handle = try FileHandle(forWritingTo: url)
        try handle.truncate(atOffset: 100)
        try handle.close()

        XCTAssertThrowsError(try { _ = try file.makeShared() }()) { error in
            guard case AudioResourceError.unreadableFile = error else {
                return XCTFail("Expected unreadableFile, got \(error)")
            }
        }
    }

    func testClosesTheFileWhenNothingUsesIt() throws {
        let url = try makeFile([ramp(frameCount: 1_000)])
        weak var weakFile: AVAudioFile?
        try autoreleasepool {
            let file = try AVAudioFile(forReading: url)
            weakFile = file
            let shared = try StreamedAudioFile(file).makeShared()
            withExtendedLifetime(shared) { XCTAssertNotNil(weakFile) }
        }

        XCTAssertNil(weakFile)
    }

    func testCancelledTaskDoesNotOpenAStream() async throws {
        let url = try makeFile([ramp(frameCount: 1_000)])
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await AudioResource(contentsOf: url, storage: .disk)
        }

        do {
            _ = try await task.value
            XCTFail("Expected a CancellationError")
        } catch is CancellationError {
        }
    }
}
