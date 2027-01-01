import AVFoundation
internal import ElementaryCore

/// Errors thrown while loading an audio file into a shared resource.
public enum AudioResourceError: Error {
    case unreadableFile(underlying: Error)
    case unsupportedFormat
    case duplicateName(String)
}

/// An audio file that's ready to be registered with a `Runtime`.
///
/// Load it on any thread, then register it on the thread that renders the graph:
///
/// ```swift
/// let kick = try await AudioResource(contentsOf: url)
/// try runtime.addAudioResource(name: "kick", kick)
/// ```
///
/// Short files are decoded into memory, and long ones play from disk: see `Storage`.
///
/// The samples never change after loading. Copies of a resource, and every runtime it's
/// registered with, share the same samples, which are freed once nothing uses them.
///
/// Any format AVFoundation can decode is supported. The samples keep the file's sample rate:
/// they aren't resampled to the runtime's.
public struct AudioResource: Sendable {
    /// Where the samples are while the file plays.
    public enum Storage: Sendable {
        /// Uses `memory` for files that take up to 10 MB there, which is about 28 seconds of stereo
        /// at 44.1 kHz, and `disk` for longer ones.
        case automatic

        /// Decodes the whole file into memory. It can then play in every node that takes a file, and
        /// its samples are never late.
        case memory

        /// Reads the file in the background while it plays, so loading it takes about the same time
        /// for any length. Each node that plays it holds about 3 seconds of it at 44.1 kHz.
        ///
        /// Only `El.sample` and `El.mcSample` can play from disk. Rendering a graph fails if another
        /// node uses the file:
        ///
        /// - `El.table` and `El.mcTable` can jump anywhere in the file on every sample, so there's
        ///   nothing to read ahead.
        /// - The `sampleseq` nodes don't support it yet. Whether they should is undecided:
        ///   https://github.com/parkernilson/elementary/issues/24
        ///
        /// If samples aren't read in time, they're silent, and `Runtime.processQueuedEvents` gives a
        /// `streamLate` event. If they can't be read at all, it gives a `streamError` event. Both
        /// events have the `path` and the number of `frames` that were missing since the last one.
        ///
        /// The start of the file is ready right away, but a new `startOffset` is read in the
        /// background, so playing from it immediately after setting it can be late.
        ///
        /// Otherwise it sounds the same as from memory. The exception is HE-AAC, whose decoder adds
        /// noise that differs each time playback jumps to another place.
        ///
        /// The file must not change while it's in use. It stays open until nothing uses it.
        case disk

        fileprivate func isDisk(frameCount: Int, channelCount: Int) -> Bool {
            switch self {
            case .automatic: frameCount * channelCount * MemoryLayout<Float>.size > 10_000_000
            case .memory: false
            case .disk: true
            }
        }
    }

    /// Keeps the C++ types out of this struct's layout, because `ElementaryCore` is an internal
    /// import. It's `@unchecked` because C++ types aren't `Sendable`. That's safe here: the contents
    /// are constant, and nothing writes to samples in memory after `init`.
    fileprivate final class Contents: @unchecked Sendable {
        enum Kind {
            case memory(elemswift.SharedAudioBuffer)
            case disk(elemswift.SharedStreamedFile)
        }

        let kind: Kind

        init(_ kind: Kind) {
            self.kind = kind
        }
    }

    fileprivate let contents: Contents

    /// Whether the file plays from disk instead of memory.
    public var isStreamed: Bool {
        if case .disk = contents.kind { true } else { false }
    }

    /// Loads an audio file without blocking the calling actor, such as the main actor.
    ///
    /// Throws an `AudioResourceError` if the file can't be loaded, or a `CancellationError` if the
    /// task is cancelled, which is checked before each chunk of the file.
    public init(contentsOf fileURL: URL, storage: Storage = .automatic) async throws {
        // This runs off the caller's actor because it's async and not isolated to one.
        try self.init(contentsOf: fileURL, storage: storage, beforeEachChunk: Task.checkCancellation)
    }

    /// Loads an audio file on the current thread, blocking it until the file is loaded.
    ///
    /// Throws an `AudioResourceError` if the file can't be loaded. If this runs in a task, it
    /// also throws a `CancellationError` if the task is cancelled, which is checked before each
    /// chunk of the file.
    public init(contentsOf fileURL: URL, storage: Storage = .automatic) throws {
        try self.init(contentsOf: fileURL, storage: storage, beforeEachChunk: Task.checkCancellation)
    }

    /// Loads an audio file, and stops if `beforeEachChunk` throws.
    internal init(contentsOf fileURL: URL, storage: Storage, beforeEachChunk: () throws -> Void) throws {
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

        if storage.isDisk(frameCount: capacity, channelCount: channelCount) {
            try beforeEachChunk()
            contents = try Contents(.disk(StreamedAudioFile(file).makeShared()))
            return
        }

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

        contents = Contents(.memory(buffer))
    }

    // These have plain Swift types, so tests can use them: Swift can't return a C++ type like
    // `SharedAudioBuffer` across a module boundary, even with `@testable import`.

    internal var channelCount: Int {
        switch contents.kind {
        case .memory(let buffer): buffer.channelCount()
        case .disk(let file): file.channelCount()
        }
    }

    internal var frameCount: Int {
        switch contents.kind {
        case .memory(let buffer): buffer.sampleCount()
        case .disk(let file): file.sampleCount()
        }
    }

    /// Empty if the file plays from disk.
    internal func samples(forChannel channel: Int) -> [Float] {
        guard case .memory(let buffer) = contents.kind else { return [] }
        return withExtendedLifetime(contents) {
            Array(UnsafeBufferPointer(start: buffer.__channelDataUnsafe(channel), count: frameCount))
        }
    }

    /// Reads everything that nodes playing from disk have asked for, before returning.
    internal static func readRequestedFileParts() {
        elemswift.readRequestedFileParts()
    }
}

extension Runtime {
    /// Registers a loaded audio file as a shared resource under `name`, ready to be referenced by
    /// a Sample node's `path` property.
    ///
    /// This doesn't copy the samples, so it takes the same time for any length.
    ///
    /// The same resource can be registered under several names, and with several runtimes, even if
    /// they run on different threads.
    ///
    /// Don't use the name of a resource for a feedback tap: the tap would write to its samples.
    ///
    /// Throws `AudioResourceError.duplicateName` if `name` is already registered.
    ///
    /// Must be called from the same non-realtime thread that drives graph mutation/rendering,
    /// since the underlying shared resource map is not synchronized.
    public func addAudioResource(name: String, _ resource: AudioResource) throws {
        let wasAdded = switch resource.contents.kind {
        case .memory(let buffer): coreRuntime.addSharedResource(std.string(name), buffer)
        case .disk(let file): coreRuntime.addSharedResource(std.string(name), file)
        }
        guard wasAdded else {
            throw AudioResourceError.duplicateName(name)
        }
    }

    /// Loads an audio file from disk and registers it as a shared resource under `name`,
    /// ready to be referenced by a Sample node's `path` property.
    ///
    /// This decodes the whole file into memory, and blocks until that's done. To load it in the
    /// background or play it from disk, create an `AudioResource` and pass it to
    /// `addAudioResource(name:_:)`, which also describes the rules that apply here.
    ///
    /// Must be called from the same non-realtime thread that drives graph mutation/rendering,
    /// since the underlying shared resource map is not synchronized.
    @discardableResult
    public func addAudioResource(name: String, fileURL: URL) throws -> Bool {
        // This has never stopped when its task is cancelled, so it doesn't check.
        try addAudioResource(name: name, AudioResource(contentsOf: fileURL, storage: .memory, beforeEachChunk: {}))
        return true
    }
}
