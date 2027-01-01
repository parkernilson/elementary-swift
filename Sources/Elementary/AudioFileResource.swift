import AVFoundation
internal import ElementaryCore

/// Errors thrown while loading an audio file into a shared resource.
public enum AudioResourceError: Error {
    case unreadableFile(underlying: Error)
    case unsupportedFormat
    case duplicateName(String)
}

/// The samples of an audio file, ready to be registered with a `Runtime`.
///
/// Load it on any thread, then register it on the thread that renders the graph:
///
/// ```swift
/// let kick = try await AudioResource(contentsOf: url)
/// try runtime.addAudioResource(name: "kick", kick)
/// ```
///
/// The samples never change after loading. Copies of a resource, and every runtime it's
/// registered with, share the same samples, which are freed once nothing uses them.
///
/// Any format AVFoundation can decode is supported. The samples keep the file's sample rate:
/// they aren't resampled to the runtime's.
public struct AudioResource: Sendable {
    /// Keeps the C++ buffer out of this struct's layout, because `ElementaryCore` is an internal
    /// import. It's `@unchecked` because C++ types aren't `Sendable`. That's safe here: the buffer
    /// is a constant, and nothing writes to its samples after `init`.
    private final class Storage: @unchecked Sendable {
        let buffer: elemswift.SharedAudioBuffer

        init(buffer: elemswift.SharedAudioBuffer) {
            self.buffer = buffer
        }
    }

    private let storage: Storage

    internal var buffer: elemswift.SharedAudioBuffer { storage.buffer }

    /// Loads an audio file without blocking the calling actor, such as the main actor.
    ///
    /// Throws an `AudioResourceError` if the file can't be loaded, or a `CancellationError` if the
    /// task is cancelled, which is checked before each chunk of the file.
    public init(contentsOf fileURL: URL) async throws {
        // This runs off the caller's actor because it's async and not isolated to one.
        try self.init(contentsOf: fileURL, beforeEachChunk: Task.checkCancellation)
    }

    /// Loads an audio file on the current thread, blocking it until the file is loaded.
    ///
    /// Throws an `AudioResourceError` if the file can't be loaded. If this runs in a task, it
    /// also throws a `CancellationError` if the task is cancelled, which is checked before each
    /// chunk of the file.
    public init(contentsOf fileURL: URL) throws {
        try self.init(contentsOf: fileURL, beforeEachChunk: Task.checkCancellation)
    }

    /// Loads an audio file, and stops if `beforeEachChunk` throws.
    internal init(contentsOf fileURL: URL, beforeEachChunk: () throws -> Void) throws {
        let file: AVAudioFile
        do {
            file = try AVAudioFile(forReading: fileURL)
        } catch {
            throw AudioResourceError.unreadableFile(underlying: error)
        }

        guard file.length > 0 else {
            throw AudioResourceError.unsupportedFormat
        }

        let channelCount = Int(file.processingFormat.channelCount)
        let capacity = Int(file.length)
        var buffer = elemswift.SharedAudioBuffer(channelCount, capacity)
        guard buffer.isValid(),
              let chunk = AVAudioPCMBuffer(
                  pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(min(capacity, 65_536))
              ),
              let chunkData = chunk.floatChannelData
        else {
            throw AudioResourceError.unsupportedFormat
        }

        // `AVAudioFile.read(into:)` can return fewer frames than requested, and always writes from the start of the
        // buffer it's given. So the file is read in chunks, which are appended here.
        var frameCount = 0
        while file.framePosition < file.length {
            try beforeEachChunk()
            do {
                try file.read(into: chunk)
            } catch {
                throw AudioResourceError.unreadableFile(underlying: error)
            }
            let newFrameCount = min(Int(chunk.frameLength), capacity - frameCount)
            // The length of a compressed file can be an estimate, so it can end early.
            guard newFrameCount > 0 else { break }
            for channel in 0..<channelCount {
                buffer.__channelDataUnsafe(channel).advanced(by: frameCount)
                    .update(from: chunkData[channel], count: newFrameCount)
            }
            frameCount += newFrameCount
        }
        buffer.truncate(frameCount)

        storage = Storage(buffer: buffer)
    }

    // These have plain Swift types, so tests can use them: Swift can't return a C++ type like
    // `SharedAudioBuffer` across a module boundary, even with `@testable import`.

    internal var channelCount: Int { buffer.channelCount() }
    internal var frameCount: Int { buffer.sampleCount() }

    internal func samples(forChannel channel: Int) -> [Float] {
        withExtendedLifetime(storage) {
            Array(UnsafeBufferPointer(start: buffer.__channelDataUnsafe(channel), count: frameCount))
        }
    }
}

extension Runtime {
    /// Registers a loaded audio file as a shared resource under `name`, ready to be referenced by
    /// a Sample node's `path` property.
    ///
    /// This doesn't copy the samples, so it takes the same time for any length. The same resource
    /// can be registered under several names, and with several runtimes, even if they run on
    /// different threads. Don't use the name of a resource for a feedback tap: the tap would write
    /// to its samples.
    ///
    /// Throws `AudioResourceError.duplicateName` if `name` is already registered.
    ///
    /// Must be called from the same non-realtime thread that drives graph mutation/rendering,
    /// since the underlying shared resource map is not synchronized.
    public func addAudioResource(name: String, _ resource: AudioResource) throws {
        guard coreRuntime.addSharedResource(std.string(name), resource.buffer) else {
            throw AudioResourceError.duplicateName(name)
        }
    }

    /// Loads an audio file from disk and registers it as a shared resource under `name`,
    /// ready to be referenced by a Sample node's `path` property.
    ///
    /// This blocks until the whole file is loaded. To load it in the background, create an
    /// `AudioResource` and pass it to `addAudioResource(name:_:)`, which also describes the rules
    /// that apply here.
    ///
    /// Must be called from the same non-realtime thread that drives graph mutation/rendering,
    /// since the underlying shared resource map is not synchronized.
    @discardableResult
    public func addAudioResource(name: String, fileURL: URL) throws -> Bool {
        // This has never stopped when its task is cancelled, so it doesn't check.
        try addAudioResource(name: name, AudioResource(contentsOf: fileURL, beforeEachChunk: {}))
        return true
    }
}
