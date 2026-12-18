// The trainable part of GigaAM v3 e2e RNN-T: prediction network (embedding +
// one LSTM) and joint network, 1.8 M weights. The encoder stays frozen and
// runs in ONNX Runtime; these layers run here because ONNX Runtime ships no
// training on the platforms the app supports.
//
// docs/specs/personal-model-learning-spec.md
#pragma once

#include <cstdint>
#include <filesystem>
#include <string>
#include <vector>

namespace sdasr {
namespace learn {

inline constexpr int kEncoderDim = 768;
inline constexpr int kHidden = 320;
inline constexpr int kVocab = 1025;
inline constexpr int kBlank = 1024;
inline constexpr int kMaxSymbolsPerFrame = 3;   // checked against the manifest

// One tensor inside the flat weight vector.
struct Slot {
    const char *name;   // initializer name in the ONNX graph
    bool joint;         // which of the two files it lives in
    size_t offset;
    size_t count;
};
const std::vector<Slot> &slots();
size_t weight_count();

// The float decoder/joint graphs: weights are read from and written back to
// their raw_data in place, so the graphs themselves never change.
class OnnxWeights {
public:
    OnnxWeights(const std::filesystem::path &decoder, const std::filesystem::path &joint);
    std::vector<float> weights() const;
    void write(const std::vector<float> &weights, const std::filesystem::path &decoder,
               const std::filesystem::path &joint) const;

private:
    std::string decoder_, joint_;
    std::vector<size_t> positions_;  // per slot: byte offset of raw_data in its file
};

// Training produces many near-zero floats, and Intel cores handle denormals
// tens of times slower. Call once on every thread that trains.
void flush_denormals();

// Encoder output of one segment, frame-major [frames * kEncoderDim].
struct Features {
    int frames = 0;
    std::vector<float> data;
};

struct Emission {
    int token;
    int frame;
};

// Greedy RNN-T, the same loop as GigaamRnntFamily::transcribe.
std::vector<Emission> greedy(const std::vector<float> &weights, const Features &features,
                             int max_symbols = kMaxSymbolsPerFrame);

// Negative log-likelihood of `target` (full sum over alignments within
// +-kBand frames of each token's expected frame). Accumulates the gradient,
// scaled by `scale`, when `gradient` is not null.
inline constexpr int kBand = 15;  // 0.6 s
double transducer_loss(const std::vector<float> &weights, const Features &features,
                       const std::vector<Emission> &target, std::vector<float> *gradient = nullptr,
                       float scale = 1.0f);

}  // namespace learn
}  // namespace sdasr
