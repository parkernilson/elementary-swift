import AVFoundation
internal import ElementaryCore

/// Reads any part of an audio file, for playing it from disk.
internal final class StreamedAudioFile {
    private let file: AVAudioFile
    private let chunk: AVAudioPCMBuffer
    private let chunkData: UnsafePointer<UnsafeMutablePointer<Float>>
    private var readError: Error?

    /// Where the next read starts if it doesn't seek.
    private var nextFrame: Int?

    /// How far before a position to start reading after seeking there. Some decoders, such as
    /// Opus, need to decode a little before their output is right.
    private let warmUpFrameCount: Int

    init(_ file: AVAudioFile) throws {
        guard let chunk = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: 8_192),
              let chunkData = chunk.floatChannelData
        else {
            throw AudioResourceError.unsupportedFormat
        }
        self.file = file
        self.chunk = chunk
        self.chunkData = chunkData

        warmUpFrameCount = switch file.fileFormat.streamDescription.pointee.mFormatID {
        // Seeking in these is exact.
        case kAudioFormatLinearPCM, kAudioFormatAppleLossless, kAudioFormatFLAC, kAudioFormatMPEG4AAC,
             kAudioFormatMPEGLayer3: 0
        default: 16_384
        }
    }

    /// Reads into one array per channel, and returns the number of frames that could be read.
    /// Don't call this on two threads at once.
    func read(from startFrame: Int, into channels: UnsafePointer<UnsafeMutablePointer<Float>>, count: Int) -> Int {
        if nextFrame != startFrame {
            let warmUpFrame = max(0, startFrame - warmUpFrameCount)
            file.framePosition = AVAudioFramePosition(warmUpFrame)
            nextFrame = warmUpFrame
            guard readChunks(count: startFrame - warmUpFrame, { _, _ in }) == startFrame - warmUpFrame else { return 0 }
        }
        return readChunks(count: count) { [chunkData, channelCount = Int(file.processingFormat.channelCount)] offset, newFrameCount in
            for channel in 0..<channelCount {
                channels[channel].advanced(by: offset).update(from: chunkData[channel], count: newFrameCount)
            }
        }
    }

    /// Reads from the current position. Calls `handleChunk` with the number of frames before each
    /// chunk and in it, and returns the number of frames that could be read.
    private func readChunks(count: Int, _ handleChunk: (Int, Int) -> Void) -> Int {
        var frameCount = 0
        while frameCount < count {
            do {
                try file.read(into: chunk, frameCount: AVAudioFrameCount(min(count - frameCount, Int(chunk.frameCapacity))))
            } catch {
                readError = error
                break
            }
            let newFrameCount = Int(chunk.frameLength)
            guard newFrameCount > 0 else {
                // The length of a compressed file can be an estimate, so it can end early.
                if frameCount == 0 { readError = CocoaError(.fileReadCorruptFile) }
                break
            }
            handleChunk(frameCount, newFrameCount)
            frameCount += newFrameCount
        }
        nextFrame = frameCount == count ? nextFrame.map { $0 + count } : nil
        return frameCount
    }

    /// Makes the C++ file that nodes play, which keeps this object until nothing uses it anymore.
    /// This reads the start of the file, and throws if that fails.
    func makeShared() throws -> elemswift.SharedStreamedFile {
        let channelCount = Int(file.processingFormat.channelCount)
        let frameCount = Int(file.length)
        let functions = elemswift.AudioFileReaderFunctions(
            context: Unmanaged.passRetained(self).toOpaque(),
            read: { context, startFrame, channels, count in
                // The background thread isn't made by Swift, so it has no autorelease pool.
                autoreleasepool {
                    Unmanaged<StreamedAudioFile>.fromOpaque(context).takeUnretainedValue()
                        .read(from: startFrame, into: channels, count: count)
                }
            },
            release: { Unmanaged<StreamedAudioFile>.fromOpaque($0).release() }
        )
        let shared = elemswift.SharedStreamedFile(functions, channelCount, frameCount)
        // No node uses the file yet, so nothing else is reading it.
        if let readError {
            throw AudioResourceError.unreadableFile(underlying: readError)
        }
        return shared
    }
}
