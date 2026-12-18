#include "rnnt_net.h"

#include <algorithm>
#include <cmath>
#include <cstring>
#include <fstream>
#include <limits>
#include <map>
#include <sstream>
#include <stdexcept>

#if defined(__x86_64__) || defined(_M_X64)
#include <xmmintrin.h>
#endif

namespace sdasr {
namespace learn {

void flush_denormals() {
#if defined(__x86_64__) || defined(_M_X64)
    _mm_setcsr(_mm_getcsr() | 0x8040);  // FTZ | DAZ, this thread only
#endif
}

namespace {

constexpr int D = kEncoderDim, H = kHidden, V = kVocab;

enum { kEmbed, kW, kR, kB, kPredBias, kEncBias, kOutBias, kEncW, kPredW, kOutW };

const float *at(const std::vector<float> &w, int slot) { return w.data() + slots()[size_t(slot)].offset; }
float *at(std::vector<float> &w, int slot) { return w.data() + slots()[size_t(slot)].offset; }

#if defined(_MSC_VER)
#define SD_RESTRICT __restrict
#else
#define SD_RESTRICT __restrict__
#endif

inline void axpy(float a, const float *SD_RESTRICT x, float *SD_RESTRICT y, int n) {
    for (int i = 0; i < n; ++i) y[i] += a * x[i];
}

// y += coefficients * matrix, skipping zeros (most joint units are off),
// four rows per pass over y: memory traffic is the bottleneck here.
void add_rows(const float *coefficients, const float *matrix, int rows, float *SD_RESTRICT y, int n) {
    int picked[4], count = 0;
    for (int i = 0; i < rows; ++i) {
        if (coefficients[i] == 0) continue;
        picked[count++] = i;
        if (count < 4) continue;
        const float a = coefficients[picked[0]], b = coefficients[picked[1]], c = coefficients[picked[2]],
                    d = coefficients[picked[3]];
        const float *SD_RESTRICT p = matrix + size_t(picked[0]) * size_t(n), *SD_RESTRICT q = matrix + size_t(picked[1]) * size_t(n),
                    *SD_RESTRICT r = matrix + size_t(picked[2]) * size_t(n), *SD_RESTRICT s = matrix + size_t(picked[3]) * size_t(n);
        for (int k = 0; k < n; ++k) y[k] += a * p[k] + b * q[k] + c * r[k] + d * s[k];
        count = 0;
    }
    for (int k = 0; k < count; ++k) axpy(coefficients[picked[k]], matrix + size_t(picked[k]) * size_t(n), y, n);
}

// C[n x m] += A[n x k] * B[k x m]. B is packed into 16-column panels that
// stay in L1, and each 4 x 16 tile of C lives in registers: the output matrix
// alone is larger than L2, so anything simpler waits for memory.
constexpr int kPanel = 16;

#if defined(__GNUC__) || defined(__clang__)
typedef float Lane __attribute__((vector_size(32), aligned(4)));
#endif

class Packed {
public:
    Packed(const float *matrix, int k, int m, bool transposed = false) : k_(k), m_(m) {
        data_.assign(size_t((m + kPanel - 1) / kPanel) * size_t(k) * kPanel, 0.0f);
        for (int from = 0; from < m; from += kPanel) {
            float *out = data_.data() + size_t(from) * size_t(k);
            const int width = std::min(kPanel, m - from);
            for (int i = 0; i < k; ++i)
                for (int j = 0; j < width; ++j)
                    out[i * kPanel + j] = transposed ? matrix[size_t(from + j) * size_t(k) + size_t(i)]
                                                     : matrix[size_t(i) * size_t(m) + size_t(from + j)];
        }
    }

    // A is row-major [n x k], or [k x n] when a_transposed.
    void multiply_add(const float *a, int n, float *c, bool a_transposed = false) const {
        const size_t next = a_transposed ? 1 : size_t(k_), along = a_transposed ? size_t(n) : 1;
        for (int from = 0; from < m_; from += kPanel) {
            const float *b = data_.data() + size_t(from) * size_t(k_);
            const int width = std::min(kPanel, m_ - from);
            for (int row = 0; row < n; row += 4) {
                const int rows = std::min(4, n - row);
                float tile[4][kPanel] = {};
                const float *r[4];
                for (int q = 0; q < 4; ++q) r[q] = a + size_t(row + std::min(q, rows - 1)) * next;
                kernel(r, along, b, tile);
                for (int q = 0; q < rows; ++q) {
                    float *out = c + size_t(row + q) * size_t(m_) + from;
                    for (int j = 0; j < width; ++j) out[j] += tile[q][j];
                }
            }
        }
    }

private:
    void kernel(const float *const r[4], size_t along, const float *b, float tile[4][kPanel]) const {
#if defined(__GNUC__) || defined(__clang__)
        Lane acc[4][2] = {};
        for (int i = 0; i < k_; ++i, b += kPanel) {
            const Lane &b0 = *reinterpret_cast<const Lane *>(b), &b1 = *reinterpret_cast<const Lane *>(b + 8);
            const size_t at = size_t(i) * along;
            acc[0][0] += r[0][at] * b0, acc[0][1] += r[0][at] * b1;
            acc[1][0] += r[1][at] * b0, acc[1][1] += r[1][at] * b1;
            acc[2][0] += r[2][at] * b0, acc[2][1] += r[2][at] * b1;
            acc[3][0] += r[3][at] * b0, acc[3][1] += r[3][at] * b1;
        }
        std::memcpy(tile, acc, sizeof(acc));
#else
        for (int i = 0; i < k_; ++i, b += kPanel)
            for (int q = 0; q < 4; ++q) {
                const float x = r[q][size_t(i) * along];
                for (int j = 0; j < kPanel; ++j) tile[q][j] += x * b[j];
            }
#endif
    }

    int k_, m_;
    std::vector<float> data_;
};

// Eight explicit lanes: vectorizes without -ffast-math.
inline float dot(const float *x, const float *y, int n) {
    float lanes[8] = {};
    int i = 0;
    for (; i + 8 <= n; i += 8)
        for (int k = 0; k < 8; ++k) lanes[k] += x[i + k] * y[i + k];
    float sum = 0;
    for (float lane : lanes) sum += lane;
    for (; i < n; ++i) sum += x[i] * y[i];
    return sum;
}

inline float sigmoid(float x) { return 1.0f / (1.0f + std::exp(-x)); }

double log_add(double a, double b) {
    if (a < b) std::swap(a, b);
    if (!std::isfinite(b)) return a;
    return a + std::log1p(std::exp(b - a));
}

// --- Prediction network -----------------------------------------------------

struct Step {
    int token = 0;
    std::vector<float> h_prev, c_prev, gates, c, h;  // gates: i o f c~ (activated), 4*H
};

void lstm_step(const std::vector<float> &w, int token, const std::vector<float> &h, const std::vector<float> &c,
               Step &out) {
    const float *x = at(w, kEmbed) + size_t(token) * H;
    const float *W = at(w, kW), *R = at(w, kR), *B = at(w, kB);
    out.token = token;
    out.h_prev = h;
    out.c_prev = c;
    out.gates.resize(4 * H);
    out.c.resize(H);
    out.h.resize(H);
    for (int g = 0; g < 4 * H; ++g) {
        const float sum = dot(W + size_t(g) * H, x, H) + dot(R + size_t(g) * H, h.data(), H) + B[g] + B[4 * H + g];
        out.gates[size_t(g)] = g < 3 * H ? sigmoid(sum) : std::tanh(sum);
    }
    for (int k = 0; k < H; ++k) {
        const float i = out.gates[size_t(k)], o = out.gates[size_t(H + k)], f = out.gates[size_t(2 * H + k)],
                    cand = out.gates[size_t(3 * H + k)];
        out.c[size_t(k)] = f * c[size_t(k)] + i * cand;
        out.h[size_t(k)] = o * std::tanh(out.c[size_t(k)]);
    }
}

// --- Joint network ----------------------------------------------------------

void project(const float *matrix, const float *bias, const float *in, int n, float *out) {
    std::copy_n(bias, H, out);
    add_rows(in, matrix, n, out, H);
}

void logits_of(const std::vector<float> &w, const float *enc, const float *pred, float *z, float *logits) {
    const float *O = at(w, kOutW);
    std::copy_n(at(w, kOutBias), V, logits);
    for (int i = 0; i < H; ++i) z[i] = std::max(0.0f, enc[i] + pred[i]);
    add_rows(z, O, H, logits, V);
}

// out[i] = exp(x[i] - max x); returns their sum. Branch-free so the
// compiler vectorizes it (relative error about 1e-5); std::exp here took
// longer than the matrix products.
float exp_below_top(const float *SD_RESTRICT x, float *SD_RESTRICT out, int n, float &top) {
    float lanes[8];
    std::fill_n(lanes, 8, x[0]);
    for (int i = 0; i + 8 <= n; i += 8)
        for (int k = 0; k < 8; ++k) lanes[k] = lanes[k] > x[i + k] ? lanes[k] : x[i + k];
    for (int i = n & ~7; i < n; ++i) lanes[0] = std::max(lanes[0], x[i]);
    top = *std::max_element(lanes, lanes + 8);
    const float highest = top;
    for (int i = 0; i < n; ++i) {
        float y = (x[i] - highest) * 1.44269504f;
        y = y > -40.0f ? y : -40.0f;  // 1e-12 is nothing, and no denormals
        const int whole = int(y - 0.5f);  // y <= 0: rounds to nearest
        const float f = (y - float(whole)) * 0.693147181f;
        const float e = 1 + f * (1 + f * (0.5f + f * (0.16666667f + f * (0.041666667f + f * 0.0083333333f))));
        const int32_t bits = (whole + 127) << 23;
        float power;
        std::memcpy(&power, &bits, 4);
        out[i] = e * power;
    }
    std::fill_n(lanes, 8, 0.0f);
    for (int i = 0; i + 8 <= n; i += 8)
        for (int k = 0; k < 8; ++k) lanes[k] += out[i + k];
    for (int i = n & ~7; i < n; ++i) lanes[0] += out[i];
    float sum = 0;
    for (float lane : lanes) sum += lane;
    return sum;
}

// --- Minimal protobuf walk: ModelProto.graph(7).initializer(5) ---------------

struct Cursor {
    const std::string &data;
    size_t pos, end;

    uint64_t varint() {
        uint64_t value = 0;
        for (int shift = 0; shift < 64; shift += 7) {
            if (pos >= end) throw std::runtime_error("truncated ONNX file");
            const uint8_t byte = uint8_t(data[pos++]);
            value |= uint64_t(byte & 0x7F) << shift;
            if (!(byte & 0x80)) return value;
        }
        throw std::runtime_error("malformed ONNX file");
    }

    // Next field; for length-delimited ones [begin, stop) is the payload.
    bool next(uint32_t &field, size_t &begin, size_t &stop, uint64_t &value) {
        if (pos >= end) return false;
        const uint64_t key = varint();
        field = uint32_t(key >> 3);
        begin = stop = 0;
        value = 0;
        uint64_t length = 0;
        switch (key & 7) {
            case 0: value = varint(); return true;
            case 1: length = 8; break;
            case 2: length = varint(); break;
            case 5: length = 4; break;
            default: throw std::runtime_error("malformed ONNX file");
        }
        if (length > end - pos) throw std::runtime_error("truncated ONNX file");
        begin = pos;
        stop = pos = pos + size_t(length);
        return true;
    }
};

std::map<std::string, std::pair<size_t, size_t>> raw_tensors(const std::string &data) {
    std::map<std::string, std::pair<size_t, size_t>> found;
    uint32_t field;
    size_t begin, stop;
    uint64_t value;
    Cursor model{data, 0, data.size()};
    while (model.next(field, begin, stop, value)) {
        if (field != 7) continue;
        Cursor graph{data, begin, stop};
        while (graph.next(field, begin, stop, value)) {
            if (field != 5) continue;
            Cursor tensor{data, begin, stop};
            std::string name;
            std::pair<size_t, size_t> raw{0, 0};
            uint64_t type = 0;
            while (tensor.next(field, begin, stop, value)) {
                if (field == 2) type = value;
                if (field == 8) name = data.substr(begin, stop - begin);
                if (field == 9) raw = {begin, stop - begin};
            }
            if (type == 1 && raw.second > 0) found[name] = raw;
        }
    }
    return found;
}

std::string read_file(const std::filesystem::path &path) {
    std::ifstream in(path, std::ios::binary);
    if (!in) throw std::runtime_error("cannot read " + path.u8string());
    std::stringstream buffer;
    buffer << in.rdbuf();
    return buffer.str();
}

void write_file(const std::filesystem::path &path, const std::string &data) {
    std::ofstream out(path, std::ios::binary | std::ios::trunc);
    out.write(data.data(), std::streamsize(data.size()));
    out.close();
    if (!out) throw std::runtime_error("cannot write " + path.u8string());
}

}  // namespace

const std::vector<Slot> &slots() {
    static const std::vector<Slot> all = [] {
        std::vector<Slot> list = {
            {"embed.weight", false, 0, size_t(V) * H},
            {"onnx::LSTM_93", false, 0, size_t(4) * H * H},
            {"onnx::LSTM_94", false, 0, size_t(4) * H * H},
            {"onnx::LSTM_95", false, 0, size_t(8) * H},
            {"pred.bias", true, 0, size_t(H)},
            {"enc.bias", true, 0, size_t(H)},
            {"joint_net.1.bias", true, 0, size_t(V)},
            {"onnx::MatMul_26", true, 0, size_t(D) * H},
            {"onnx::MatMul_27", true, 0, size_t(H) * H},
            {"onnx::MatMul_28", true, 0, size_t(H) * V},
        };
        size_t offset = 0;
        for (Slot &slot : list) {
            slot.offset = offset;
            offset += slot.count;
        }
        return list;
    }();
    return all;
}

size_t weight_count() { return slots().back().offset + slots().back().count; }

OnnxWeights::OnnxWeights(const std::filesystem::path &decoder, const std::filesystem::path &joint)
    : decoder_(read_file(decoder)), joint_(read_file(joint)) {
    const auto in_decoder = raw_tensors(decoder_), in_joint = raw_tensors(joint_);
    for (const Slot &slot : slots()) {
        const auto &tensors = slot.joint ? in_joint : in_decoder;
        const auto it = tensors.find(slot.name);
        if (it == tensors.end() || it->second.second != slot.count * sizeof(float)) {
            throw std::runtime_error(std::string("unexpected model layout: ") + slot.name);
        }
        positions_.push_back(it->second.first);
    }
}

std::vector<float> OnnxWeights::weights() const {
    std::vector<float> all(weight_count());
    for (size_t i = 0; i < slots().size(); ++i) {
        const Slot &slot = slots()[i];
        std::memcpy(all.data() + slot.offset, (slot.joint ? joint_ : decoder_).data() + positions_[i],
                    slot.count * sizeof(float));
    }
    return all;
}

void OnnxWeights::write(const std::vector<float> &weights, const std::filesystem::path &decoder,
                        const std::filesystem::path &joint) const {
    std::string decoder_bytes = decoder_, joint_bytes = joint_;
    for (size_t i = 0; i < slots().size(); ++i) {
        const Slot &slot = slots()[i];
        std::memcpy(&(slot.joint ? joint_bytes : decoder_bytes)[positions_[i]], weights.data() + slot.offset,
                    slot.count * sizeof(float));
    }
    write_file(decoder, decoder_bytes);
    write_file(joint, joint_bytes);
}

std::vector<Emission> greedy(const std::vector<float> &w, const Features &features, int max_symbols) {
    std::vector<Emission> out;
    std::vector<float> enc(H), pred(H), z(H), logits(V);
    Step step, next;
    lstm_step(w, kBlank, std::vector<float>(H, 0.0f), std::vector<float>(H, 0.0f), step);
    project(at(w, kPredW), at(w, kPredBias), step.h.data(), H, pred.data());
    for (int t = 0; t < features.frames; ++t) {
        project(at(w, kEncW), at(w, kEncBias), features.data.data() + size_t(t) * D, D, enc.data());
        for (int emitted = 0; emitted < max_symbols; ++emitted) {
            logits_of(w, enc.data(), pred.data(), z.data(), logits.data());
            const int token = int(std::max_element(logits.begin(), logits.end()) - logits.begin());
            if (token == kBlank) break;
            out.push_back({token, t});
            lstm_step(w, token, step.h, step.c, next);
            std::swap(step, next);
            project(at(w, kPredW), at(w, kPredBias), step.h.data(), H, pred.data());
        }
    }
    return out;
}

double transducer_loss(const std::vector<float> &w, const Features &features, const std::vector<Emission> &target,
                       std::vector<float> *gradient, float scale) {
    const int T = features.frames, U = int(target.size());
    if (T == 0) return 0;

    // Allowed u for each frame: node (t, u) means u tokens are out. The
    // band is monotonic and always keeps a path from (0,0) to (T-1,U).
    std::vector<int> lo(static_cast<size_t>(T)), hi(static_cast<size_t>(T));
    for (int t = 0, a = 0, b = 0; t < T; ++t) {
        while (b < U && target[size_t(b)].frame - kBand <= t) ++b;
        while (a < U && target[size_t(a)].frame + kBand < t) ++a;
        lo[size_t(t)] = std::min(a, b);
        hi[size_t(t)] = t == T - 1 ? U : b;
    }

    std::vector<Step> steps(static_cast<size_t>(U + 1));
    std::vector<float> P(size_t(U + 1) * H), E(size_t(T) * H);
    const Packed O(at(w, kOutW), H, V);
    {
        std::vector<float> zero(H, 0.0f);
        for (int u = 0; u <= U; ++u) {
            const bool first = u == 0;
            lstm_step(w, first ? kBlank : target[size_t(u - 1)].token, first ? zero : steps[size_t(u - 1)].h,
                      first ? zero : steps[size_t(u - 1)].c, steps[size_t(u)]);
            project(at(w, kPredW), at(w, kPredBias), steps[size_t(u)].h.data(), H, P.data() + size_t(u) * H);
        }
    }
    for (int t = 0; t < T; ++t) std::copy_n(at(w, kEncBias), H, E.data() + size_t(t) * H);
    Packed(at(w, kEncW), D, H).multiply_add(features.data.data(), T, E.data());

    const double none = -std::numeric_limits<double>::infinity();
    std::vector<size_t> row(static_cast<size_t>(T + 1), 0);
    for (int t = 0; t < T; ++t) row[size_t(t + 1)] = row[size_t(t)] + size_t(hi[size_t(t)] - lo[size_t(t)] + 1);
    struct Node {
        double blank, label, alpha, beta;
    };
    std::vector<Node> nodes(row.back());
    auto node = [&](int t, int u) -> Node & { return nodes[row[size_t(t)] + size_t(u - lo[size_t(t)])]; };
    auto inside = [&](int t, int u) { return t < T && u >= lo[size_t(t)] && u <= hi[size_t(t)]; };

    // Joint network for kChunk nodes at a time.
    constexpr int kChunk = 48;
    std::vector<std::pair<int, int>> places;
    for (int t = 0; t < T; ++t)
        for (int u = lo[size_t(t)]; u <= hi[size_t(t)]; ++u) places.push_back({t, u});
    std::vector<float> z(size_t(kChunk) * H), logits(size_t(kChunk) * V), scratch(V);
    auto joint = [&](const std::pair<int, int> *which, int count) {
        for (int n = 0; n < count; ++n) {
            const float *e = E.data() + size_t(which[n].first) * H, *p = P.data() + size_t(which[n].second) * H;
            float *row_z = z.data() + size_t(n) * H;
            for (int i = 0; i < H; ++i) row_z[i] = std::max(0.0f, e[i] + p[i]);
            std::copy_n(at(w, kOutBias), V, logits.data() + size_t(n) * V);
        }
        O.multiply_add(z.data(), count, logits.data());
    };
    for (size_t from = 0; from < places.size(); from += kChunk) {
        const int count = int(std::min<size_t>(kChunk, places.size() - from));
        joint(&places[from], count);
        for (int n = 0; n < count; ++n) {
            const auto [t, u] = places[from + size_t(n)];
            const float *l = logits.data() + size_t(n) * V;
            float top;
            const double sum = exp_below_top(l, scratch.data(), V, top);
            const double norm = double(top) + std::log(sum);
            node(t, u) = {l[kBlank] - norm, u < U ? l[target[size_t(u)].token] - norm : none, none, none};
        }
    }
    for (int t = 0; t < T; ++t) {
        for (int u = lo[size_t(t)]; u <= hi[size_t(t)]; ++u) {
            double a = t == 0 && u == 0 ? 0.0 : none;
            if (t > 0 && inside(t - 1, u)) a = log_add(a, node(t - 1, u).alpha + node(t - 1, u).blank);
            if (inside(t, u - 1)) a = log_add(a, node(t, u - 1).alpha + node(t, u - 1).label);
            node(t, u).alpha = a;
        }
    }
    const double total = node(T - 1, U).alpha + node(T - 1, U).blank;
    if (!gradient || !std::isfinite(total)) return -total;

    for (int t = T - 1; t >= 0; --t) {
        for (int u = hi[size_t(t)]; u >= lo[size_t(t)]; --u) {
            Node &n = node(t, u);
            double b = t == T - 1 && u == U ? n.blank : none;
            if (inside(t + 1, u)) b = log_add(b, n.blank + node(t + 1, u).beta);
            if (inside(t, u + 1)) b = log_add(b, n.label + node(t, u + 1).beta);
            n.beta = b;
        }
    }

    places.erase(std::remove_if(places.begin(), places.end(), [&](const std::pair<int, int> &at_node) {
        const Node &n = node(at_node.first, at_node.second);
        return !(n.alpha + n.beta - total > -11.5);  // under 1e-5: off the alignment, no gradient
    }), places.end());
    std::vector<float> dE(E.size(), 0.0f), dP(P.size(), 0.0f), d(size_t(kChunk) * V), back(size_t(kChunk) * H);
    std::vector<float> &g = *gradient;
    const Packed O_transposed(at(w, kOutW), V, H, true);
    for (size_t from = 0; from < places.size(); from += kChunk) {
        const int count = int(std::min<size_t>(kChunk, places.size() - from));
        joint(&places[from], count);
        for (int n = 0; n < count; ++n) {
            const auto [t, u] = places[from + size_t(n)];
            const Node &here = node(t, u);
            const double after_blank = t == T - 1 ? (u == U ? 0.0 : none) : (inside(t + 1, u) ? node(t + 1, u).beta : none);
            const double after_label = inside(t, u + 1) ? node(t, u + 1).beta : none;
            const float *l = logits.data() + size_t(n) * V;
            float *out = d.data() + size_t(n) * V;
            float top;
            const float sum = exp_below_top(l, out, V, top);
            const float share = float(std::exp(here.alpha + here.beta - total)) * scale / sum;
            for (int k = 0; k < V; ++k) out[k] *= share;
            out[kBlank] -= float(std::exp(here.alpha + here.blank + after_blank - total)) * scale;
            if (u < U) out[target[size_t(u)].token] -= float(std::exp(here.alpha + here.label + after_label - total)) * scale;
            axpy(1.0f, out, at(g, kOutBias), V);
        }
        Packed(d.data(), count, V).multiply_add(z.data(), H, at(g, kOutW), true);
        std::fill(back.begin(), back.end(), 0.0f);
        O_transposed.multiply_add(d.data(), count, back.data());
        for (int n = 0; n < count; ++n) {
            const auto [t, u] = places[from + size_t(n)];
            for (int i = 0; i < H; ++i) {
                const size_t at_unit = size_t(n) * H + size_t(i);
                if (z[at_unit] <= 0) continue;
                dE[size_t(t) * H + size_t(i)] += back[at_unit];
                dP[size_t(u) * H + size_t(i)] += back[at_unit];
            }
        }
    }

    float *gEncB = at(g, kEncBias), *gPred = at(g, kPredW), *gPredB = at(g, kPredBias);
    for (int t = 0; t < T; ++t) axpy(1.0f, dE.data() + size_t(t) * H, gEncB, H);
    Packed(dE.data(), T, H).multiply_add(features.data.data(), D, at(g, kEncW), true);

    const float *predW = at(w, kPredW), *W = at(w, kW), *R = at(w, kR);
    float *gW = at(g, kW), *gR = at(g, kR), *gB = at(g, kB);
    std::vector<float> dh(H, 0.0f), dc(H, 0.0f), dgate(4 * H), dh_prev(H), dc_prev(H);
    for (int u = U; u >= 0; --u) {
        const Step &s = steps[size_t(u)];
        const float *dp = dP.data() + size_t(u) * H;
        axpy(1.0f, dp, gPredB, H);
        for (int i = 0; i < H; ++i) {
            axpy(s.h[size_t(i)], dp, gPred + size_t(i) * H, H);
            dh[size_t(i)] += dot(predW + size_t(i) * H, dp, H);
        }
        for (int k = 0; k < H; ++k) {
            const size_t K = size_t(k);
            const float i = s.gates[K], o = s.gates[size_t(H) + K], f = s.gates[size_t(2 * H) + K],
                        cand = s.gates[size_t(3 * H) + K];
            const float tc = std::tanh(s.c[K]);
            const float dcell = dc[K] + dh[K] * o * (1 - tc * tc);
            dgate[K] = dcell * cand * i * (1 - i);
            dgate[size_t(H) + K] = dh[K] * tc * o * (1 - o);
            dgate[size_t(2 * H) + K] = dcell * s.c_prev[K] * f * (1 - f);
            dgate[size_t(3 * H) + K] = dcell * i * (1 - cand * cand);
            dc_prev[K] = dcell * f;
        }
        std::fill(dh_prev.begin(), dh_prev.end(), 0.0f);
        const float *x = at(w, kEmbed) + size_t(s.token) * H;
        float *gx = at(g, kEmbed) + size_t(s.token) * H;
        for (int k = 0; k < 4 * H; ++k) {
            const float dk = dgate[size_t(k)];
            gB[k] += dk;
            axpy(dk, x, gW + size_t(k) * H, H);
            axpy(dk, s.h_prev.data(), gR + size_t(k) * H, H);
            axpy(dk, W + size_t(k) * H, gx, H);
            axpy(dk, R + size_t(k) * H, dh_prev.data(), H);
        }
        std::swap(dh, dh_prev);
        std::swap(dc, dc_prev);
    }
    return -total;
}

}  // namespace learn
}  // namespace sdasr
