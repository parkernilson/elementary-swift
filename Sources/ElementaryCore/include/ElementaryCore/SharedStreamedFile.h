#pragma once

#include "../../../../Vendor/elementary/runtime/elem/SharedResource.h"

#include <cstddef>
#include <memory>

namespace elemswift {

// How to read an audio file. Swift can't subclass elem::AudioFileReader, so it passes
// functions instead.
struct AudioFileReaderFunctions {
    // Passed to both functions
    void* _Nonnull context;

    // See elem::AudioFileReader::read
    size_t (* _Nonnull read)(void* _Nonnull context, size_t startFrame, float* _Nonnull const* _Nonnull channels, size_t numFrames);

    // Called once, when nothing uses the file anymore
    void (* _Nonnull release)(void* _Nonnull context);
};

// A handle to a file that is played from disk. Like SharedAudioBuffer, copying it copies a
// pointer, so one file can be registered with any number of runtimes.
class SharedStreamedFile final : public elem::SharedResource {
public:
    // Reads the start of the file. The rest is read on a background thread, which is shared
    // by all files.
    SharedStreamedFile(AudioFileReaderFunctions reader, size_t numChannels, size_t numFrames);

    size_t channelCount() const { return mFile->numChannels(); }
    size_t sampleCount() const { return mFile->numSamples(); }

    // elem::SharedResource
    elem::BufferView<float> getChannelData(size_t channelIndex) override { return mFile->getChannelData(channelIndex); }
    size_t numChannels() override { return mFile->numChannels(); }
    size_t numSamples() override { return mFile->numSamples(); }
    bool isStreamed() const override { return true; }
    std::shared_ptr<elem::FileStream> openStream() override { return mFile->openStream(); }

private:
    std::shared_ptr<elem::SharedResource> mFile;
};

// Reads everything that nodes have asked for, on this thread. Tests use this to not depend on
// how fast the background thread is.
void readRequestedFileParts();

} // namespace elemswift
