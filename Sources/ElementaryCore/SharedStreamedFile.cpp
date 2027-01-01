#include "ElementaryCore/SharedStreamedFile.h"

#include "../../Vendor/elementary/runtime/elem/FileStreamer.h"

namespace elemswift {

namespace {

class FunctionReader final : public elem::AudioFileReader {
public:
    FunctionReader(AudioFileReaderFunctions functions, size_t numChannels, size_t numFrames)
        : mFunctions{functions}, mNumChannels{numChannels}, mNumFrames{numFrames} {}

    ~FunctionReader() override { mFunctions.release(mFunctions.context); }

    FunctionReader(FunctionReader const&) = delete;
    FunctionReader& operator=(FunctionReader const&) = delete;

    size_t numChannels() const override { return mNumChannels; }
    size_t numFrames() const override { return mNumFrames; }

    size_t read(size_t startFrame, float* const* channels, size_t numFrames) override {
        return mFunctions.read(mFunctions.context, startFrame, channels, numFrames);
    }

private:
    AudioFileReaderFunctions const mFunctions;
    size_t const mNumChannels;
    size_t const mNumFrames;
};

elem::FileStreamer& fileStreamer() {
    // Never destroyed, as files can still be playing while the app exits. Its thread sleeps
    // while nothing plays from disk.
    static auto* const streamer = new elem::FileStreamer();
    return *streamer;
}

} // namespace

SharedStreamedFile::SharedStreamedFile(AudioFileReaderFunctions reader, size_t numChannels, size_t numFrames)
    : mFile{std::make_shared<elem::StreamedFileResource>(
        fileStreamer(), std::make_unique<FunctionReader>(reader, numChannels, numFrames))} {}

void readRequestedFileParts() {
    fileStreamer().service();
}

} // namespace elemswift
