#pragma once

#include "../../../../Vendor/elementary/runtime/elem/SharedResource.h"

#include <cstddef>
#include <cstdlib>
#include <memory>

namespace elemswift {

// A handle to non-interleaved samples. Copying it copies a pointer, never the samples, so
// it takes the same time for any length, and one buffer can be registered with any number
// of runtimes. elem::AudioBufferResource can't do this: it owns its samples by value, so
// each copy Swift makes of one copies every sample.
//
// Swift fills the samples through `channelData` before sharing the buffer. After that
// they must not change, since graphs can read them on other threads.
class SharedAudioBuffer final : public elem::SharedResource {
public:
    // Makes a silent buffer. If there isn't enough memory, `isValid` returns false.
    SharedAudioBuffer(size_t numChannels, size_t numSamples)
        // calloc gets zeroed pages from the system, which only take up memory once they're
        // written. A std::vector would write all of them here, before the samples do.
        : mSamples{static_cast<float*>(std::calloc(numSamples, numChannels * sizeof(float))), std::free}
        , mNumChannels{numChannels}
        , mNumSamples{numSamples}
        , mChannelStride{numSamples} {}

    bool isValid() const { return mSamples != nullptr; }
    size_t channelCount() const { return mNumChannels; }
    size_t sampleCount() const { return mNumSamples; }

    // Swift imports this as `__channelDataUnsafe`, because the pointer is only valid while
    // a handle to the buffer exists.
    float* _Nonnull channelData(size_t channelIndex) const {
        return mSamples.get() + channelIndex * mChannelStride;
    }

    // Drops the samples past `numSamples` from this handle and later copies of it, without
    // moving the others.
    void truncate(size_t numSamples) {
        if (numSamples < mNumSamples) mNumSamples = numSamples;
    }

    // elem::SharedResource. Swift can't call getChannelData, because it returns a template
    // type from a virtual method, and the others aren't const.
    elem::BufferView<float> getChannelData(size_t channelIndex) override {
        if (channelIndex >= mNumChannels) return elem::BufferView<float>(nullptr, 0);
        return elem::BufferView<float>(channelData(channelIndex), mNumSamples);
    }
    size_t numChannels() override { return mNumChannels; }
    size_t numSamples() override { return mNumSamples; }

private:
    std::shared_ptr<float> mSamples;
    size_t mNumChannels;
    size_t mNumSamples;
    size_t mChannelStride;
};

} // namespace elemswift
