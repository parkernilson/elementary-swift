import AVFoundation
import XCTest
@testable import Elementary

final class AudioResourceTests: XCTestCase {
    private let blockSize = 512

    private func makeFile(_ channels: [[Float]], extension fileExtension: String = "caf") throws -> URL {
        let url = try writeFile(channels, extension: fileExtension)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }

    private func makeRuntime() -> Runtime {
        Runtime(sampleRate: 44_100, blockSize: Int32(blockSize))
    }

    /// Plays the table `name` until it's faded in, and returns the last sample.
    private func play(_ name: String, on runtime: Runtime) -> Float? {
        let renderer = Renderer(runtime)
        let table = El.table(TableProps(path: name), t: El.constant(0.5, key: nil))
        XCTAssertTrue(renderer.renderGraph(graphs: [table]).isOk)
        return process(runtime)
    }

    private func process(_ runtime: Runtime) -> Float? {
        var samples = [Float](repeating: 0, count: blockSize)
        samples.withUnsafeMutableBufferPointer { buffer in
            var channels: [UnsafeMutablePointer<Float>?] = [buffer.baseAddress]
            channels.withUnsafeMutableBufferPointer { channels in
                for _ in 0..<4 {
                    runtime.process(outputChannelData: channels.baseAddress!, numChannels: 1, numFrames: blockSize)
                }
            }
        }
        return samples.last
    }

    // MARK: Loading

    @MainActor
    func testLoadingDoesNotBlockTheMainActor() async throws {
        let url = try makeFile([[Float](repeating: 0.5, count: 441_000)])
        var mainActorWasFree = false
        // This can only run once the main actor is free, so not before the load suspends.
        Task { mainActorWasFree = true }

        let resource = try await AudioResource(contentsOf: url)

        XCTAssertTrue(mainActorWasFree)
        XCTAssertEqual(resource.frameCount, 441_000)
    }

    func testLoadsSynchronouslyOnABackgroundThread() throws {
        let samples = (0..<441_000).map { Float($0 % 1_009) / 1_009 }
        let url = try makeFile([samples])
        let loaded = expectation(description: "loaded")
        nonisolated(unsafe) var result: Result<AudioResource, Error>?

        DispatchQueue.global().async {
            result = Result { try AudioResource(contentsOf: url) }
            loaded.fulfill()
        }
        wait(for: [loaded], timeout: 10)

        let resource = try XCTUnwrap(result).get()
        XCTAssertTrue(resource.samples(forChannel: 0) == samples)

        let runtime = makeRuntime()
        try runtime.addAudioResource(name: "a", resource)
        XCTAssertEqual(runtime.sharedResourceKeys(), ["a"])
    }

    /// The length of a compressed file includes padding, or is estimated, depending on the file.
    func testLoadsCompressedFiles() throws {
        let frameCount = 200_000
        let format = [AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: 44_100, AVNumberOfChannelsKey: 1] as [String: Any]
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).m4a")
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        do {
            let file = try AVAudioFile(forWriting: url, settings: format)
            let buffer = try XCTUnwrap(AVAudioPCMBuffer(
                pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(frameCount)
            ))
            buffer.frameLength = buffer.frameCapacity
            for frame in 0..<frameCount {
                buffer.floatChannelData![0][frame] = 0.5 * sin(Float(frame) * 0.05)
            }
            try file.write(from: buffer)
        }

        let resource = try AudioResource(contentsOf: url)

        XCTAssertEqual(resource.frameCount, Int(try AVAudioFile(forReading: url).length))
        let samples = resource.samples(forChannel: 0)
        XCTAssertEqual(try XCTUnwrap(samples[150_000..<160_000].max()), 0.5, accuracy: 0.05)
    }

    func testThrowsForUnreadableAndEmptyFiles() async {
        let missing = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).wav")
        do {
            _ = try await AudioResource(contentsOf: missing)
            XCTFail("Expected an error")
        } catch AudioResourceError.unreadableFile {
        } catch {
            XCTFail("Expected unreadableFile, got \(error)")
        }

        let empty = Bundle.module.url(forResource: "zero-length", withExtension: "wav", subdirectory: "Fixtures")!
        do {
            _ = try await AudioResource(contentsOf: empty)
            XCTFail("Expected an error")
        } catch AudioResourceError.unsupportedFormat {
        } catch {
            XCTFail("Expected unsupportedFormat, got \(error)")
        }
    }

    // MARK: Cancelling

    func testCancelledTaskDoesNotLoad() async throws {
        let url = try makeFile([[Float](repeating: 0.5, count: 1_000)])
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await AudioResource(contentsOf: url)
        }

        do {
            _ = try await task.value
            XCTFail("Expected a CancellationError")
        } catch is CancellationError {
        }
    }

    func testStopsBetweenChunksWhenCancelled() async throws {
        let url = try makeFile([[Float](repeating: 0.5, count: 441_000)])
        let task = Task {
            var chunkCount = 0
            do {
                _ = try AudioResource(contentsOf: url, storage: .memory, beforeEachChunk: {
                    chunkCount += 1
                    if chunkCount == 3 { withUnsafeCurrentTask { $0?.cancel() } }
                    try Task.checkCancellation()
                })
                XCTFail("Expected a CancellationError")
            } catch is CancellationError {
            }
            return chunkCount
        }

        let chunkCount = try await task.value
        XCTAssertEqual(chunkCount, 3)
    }

    func testShortcutIgnoresCancellation() async throws {
        let url = try makeFile([[Float](repeating: 0.5, count: 1_000)])
        let keys = try await Task {
            withUnsafeCurrentTask { $0?.cancel() }
            let runtime = Runtime(sampleRate: 44_100, blockSize: 512)
            try runtime.addAudioResource(name: "a", fileURL: url)
            return runtime.sharedResourceKeys()
        }.value

        XCTAssertEqual(keys, ["a"])
    }

    // MARK: Registering

    func testRejectsDuplicateNamesAndKeepsTheFirstResource() throws {
        let runtime = makeRuntime()
        let first = try AudioResource(contentsOf: makeFile([[Float](repeating: 0.25, count: 1_000)]))
        let second = try AudioResource(contentsOf: makeFile([[Float](repeating: 0.75, count: 1_000)]))
        try runtime.addAudioResource(name: "a", first)

        XCTAssertThrowsError(try runtime.addAudioResource(name: "a", second)) { error in
            guard case AudioResourceError.duplicateName("a") = error else {
                return XCTFail("Expected duplicateName, got \(error)")
            }
        }
        XCTAssertEqual(play("a", on: runtime), 0.25)

        // The rejected resource can still be used.
        try runtime.addAudioResource(name: "b", second)
        XCTAssertEqual(play("b", on: runtime), 0.75)
    }

    func testTwoRuntimesShareAResource() throws {
        var resource: AudioResource? = try AudioResource(contentsOf: makeFile([[Float](repeating: 0.5, count: 100_000)]))
        let survivor = makeRuntime()
        try survivor.addAudioResource(name: "a", XCTUnwrap(resource))
        do {
            let other = makeRuntime()
            try other.addAudioResource(name: "b", XCTUnwrap(resource))
            XCTAssertEqual(play("b", on: other), 0.5)
        }
        resource = nil

        // The samples outlive the other runtime and the Swift value, and pruning while they're in use.
        XCTAssertEqual(play("a", on: survivor), 0.5)
        survivor.pruneSharedResources()
        XCTAssertEqual(survivor.sharedResourceKeys(), ["a"])
        XCTAssertEqual(process(survivor), 0.5)
    }
}
