#include "learner.h"

#include <algorithm>
#include <cmath>
#include <cstring>
#include <fstream>
#include <map>
#include <memory>
#include <mutex>
#include <numeric>
#include <random>
#include <set>
#include <sstream>
#include <thread>

#include "families/family_util.h"
#include "families/hotwords.h"
#include "manifest.h"
#include "ort_session.h"
#include "rnnt_net.h"
#include "sd_asr.h"
#include "sha256.h"
#include "teacher.h"
#include "wav.h"

namespace fs = std::filesystem;

namespace sdasr {
namespace learn {

namespace {

struct Cancelled {};

// Only the prediction network learns. Training the joint network as well
// recovered more terms in simulations but spoiled ordinary speech.
const size_t kTrained = [] { for (const Slot &s : slots()) if (s.joint) return s.offset; return size_t(0); }();

struct Config {
    // Audio test, in nats per changed token: how much less likely than the
    // model's own reading the corrected one may be.
    double teacher_margin = 4.0, repeated_margin = 6.0, user_margin = 12.0;
    int epochs = 6, folds = 3;
    size_t batch = 8, replay_per_lesson = 2;
    double learning_rate = 1e-3, pull_to_base = 1e-3;
    double max_damage = 0.0075;      // share of the other words that may change
    size_t min_recovered = 3;        // held-out fixes the candidate must get right
    double replay_seconds = 3600, lesson_seconds = 7200;
    int threads = 4;
};

struct Segment {
    size_t dictation = 0;
    double seconds = 0;
    Features features;
    std::vector<Emission> heard;   // what the base model writes
    std::vector<Emission> label;   // heard + accepted fixes
    std::vector<std::string> fixed;  // cores of the replacements in `label`
    std::vector<std::string> fixed_keys;
};

struct Word {
    size_t segment, begin, end;  // token range
    std::string text;
};

struct Candidate {
    size_t dictation;
    Replacement what;
    bool from_user;
    // Already in the text the corrector was given: an ASR hint, a vocabulary
    // rule or the personal model wrote it, the corrector only left it alone.
    bool inherited;
    size_t segment = 0, begin = 0, end = 0;
    std::vector<Emission> label;
    double margin = 0;
    std::string verdict;
    std::string key() const { return what.heard + "\t" + what.replacement_core; }
};

template <typename F>
void parallel(size_t count, int threads, const std::atomic<bool> &cancelled, F &&work) {
    std::atomic<size_t> next{0};
    std::mutex mutex;
    std::exception_ptr failure;
    std::vector<std::thread> pool;
    for (int k = 0; k < std::max(1, std::min<int>(threads, int(count))); ++k) {
        pool.emplace_back([&, k] {
            flush_denormals();
            try {
                for (size_t i; !cancelled && (i = next++) < count;) work(i, size_t(k));
            } catch (...) {
                std::lock_guard<std::mutex> lock(mutex);
                failure = std::current_exception();
                next = count;
            }
        });
    }
    for (auto &thread : pool) thread.join();
    if (failure) std::rethrow_exception(failure);
    if (cancelled) throw Cancelled();
}

class Encoder {
public:
    Encoder(const Manifest &manifest, int threads) : memory_(Ort::MemoryInfo::CreateCpu(OrtArenaAllocator, OrtMemTypeDefault)) {
        RuntimeOptions options;
        options.provider = "cpu";
        options.intra_op_threads = threads;
        options.allow_spinning = false;  // background work
        SessionFactory factory(options, manifest);
        preprocessor_ = std::make_unique<Ort::Session>(factory.open_cpu(manifest.file("preprocessor").path));
        encoder_ = std::make_unique<Ort::Session>(factory.open(manifest.file("encoder").path));
    }

    Features run(const float *samples, size_t count) {
        const int64_t shape[2] = {1, int64_t(count)}, one[1] = {1};
        int64_t length = int64_t(count);
        Ort::Value input[2] = {
            Ort::Value::CreateTensor<float>(memory_, const_cast<float *>(samples), count, shape, 2),
            Ort::Value::CreateTensor<int64_t>(memory_, &length, 1, one, 1),
        };
        const char *pre_in[] = {"waveforms", "waveforms_lens"}, *pre_out[] = {"features", "features_lens"};
        const char *enc_in[] = {"audio_signal", "length"}, *enc_out[] = {"encoded", "encoded_len"};
        auto mel = preprocessor_->Run(Ort::RunOptions{}, pre_in, input, 2, pre_out, 2);
        Ort::Value mel_input[2] = {std::move(mel[0]), std::move(mel[1])};
        auto encoded = encoder_->Run(Ort::RunOptions{}, enc_in, mel_input, 2, enc_out, 2);
        const auto info = encoded[0].GetTensorTypeAndShapeInfo().GetShape();
        if (info.size() != 3 || info[1] != kEncoderDim) throw std::runtime_error("unexpected encoder output");
        const int64_t total = info[2];
        const int64_t valid = encoded[1].GetTensorTypeAndShapeInfo().GetElementType() == ONNX_TENSOR_ELEMENT_DATA_TYPE_INT64
                                  ? encoded[1].GetTensorData<int64_t>()[0]
                                  : encoded[1].GetTensorData<int32_t>()[0];
        Features out;
        out.frames = int(std::max<int64_t>(0, std::min(valid, total)));
        out.data.resize(size_t(out.frames) * kEncoderDim);
        const float *data = encoded[0].GetTensorData<float>();
        for (int64_t d = 0; d < kEncoderDim; ++d)
            for (int t = 0; t < out.frames; ++t) out.data[size_t(t) * kEncoderDim + size_t(d)] = data[d * total + t];
        return out;
    }

private:
    Ort::MemoryInfo memory_;
    std::unique_ptr<Ort::Session> preprocessor_, encoder_;
};

// Cuts at the quietest moment 8...15 s after the previous cut.
std::vector<std::pair<size_t, size_t>> cut(const std::vector<float> &samples, size_t rate) {
    std::vector<std::pair<size_t, size_t>> out;
    const size_t shortest = 8 * rate, longest = 15 * rate, window = rate / 5, hop = rate / 50;
    size_t start = 0;
    while (samples.size() - start > longest) {
        double best = 1e300;
        size_t at = start + longest;
        for (size_t p = start + shortest; p + window <= start + longest; p += hop) {
            double energy = 0;
            for (size_t i = p; i < p + window; i += 4) energy += double(samples[i]) * samples[i];
            if (energy < best) best = energy, at = p + window / 2;
        }
        out.push_back({start, at});
        start = at;
    }
    if (samples.size() - start > rate / 3) out.push_back({start, samples.size()});
    return out;
}

std::vector<Word> words_of(const std::vector<Emission> &tokens, const std::vector<std::string> &pieces, size_t segment) {
    std::vector<Word> words;
    for (size_t k = 0; k < tokens.size(); ++k) {
        std::string piece = pieces[size_t(tokens[k].token)];
        const bool starts = piece.rfind(kWordStartPiece, 0) == 0;
        if (starts) piece.erase(0, std::strlen(kWordStartPiece));
        // The model writes «слово«вочер»» without a space before the quote.
        const bool opens = piece.rfind("\xC2\xAB", 0) == 0 || piece.rfind("(", 0) == 0;
        if (starts || opens || words.empty()) words.push_back({segment, k, k, ""});
        words.back().end = k + 1;
        words.back().text += piece;
    }
    return words;
}

std::string text_of(const std::vector<Emission> &tokens, const std::vector<std::string> &pieces) {
    std::string text;
    for (const Word &word : words_of(tokens, pieces, 0)) text += (text.empty() ? "" : " ") + word.text;
    return text;
}

// The leading/trailing punctuation the model itself wrote stays.
std::string with_punctuation(const std::string &original, const std::string &core_text) {
    std::vector<std::pair<size_t, bool>> marks;  // (byte offset, is word character)
    for (size_t i = 0; i < original.size();) {
        const size_t start = i;
        marks.push_back({start, is_word_code_point(next_code_point(original, i))});
    }
    size_t a = 0, b = marks.size();
    while (a < b && !marks[a].second) ++a;
    while (b > a && !marks[b - 1].second) --b;
    if (a == b) return core_text;
    const size_t from = marks[a].first, to = b < marks.size() ? marks[b].first : original.size();
    return original.substr(0, from) + core_text + original.substr(to);
}

struct Score {
    size_t fixes = 0, recovered = 0, words = 0, damaged = 0;
    std::vector<std::pair<std::string, std::string>> changes;  // the damaged words
    void operator+=(const Score &o) {
        fixes += o.fixes, recovered += o.recovered, words += o.words, damaged += o.damaged;
        changes.insert(changes.end(), o.changes.begin(), o.changes.end());
    }
};

// `written` against the segment's label: how many fixed words are right now,
// and how many of the other words changed.
Score score(const Segment &segment, const std::vector<Emission> &written, const std::vector<std::string> &pieces) {
    std::vector<std::string> want, got;
    for (const Word &word : words_of(segment.label, pieces, 0)) want.push_back(word_core(word.text));
    for (const Word &word : words_of(written, pieces, 0)) got.push_back(word_core(word.text));
    auto drop_empty = [](std::vector<std::string> &list) { list.erase(std::remove(list.begin(), list.end(), ""), list.end()); };
    drop_empty(want);
    drop_empty(got);
    std::multiset<std::string> fixed;
    for (const std::string &fix : segment.fixed)
        for (const std::string &word : split_words(fix)) fixed.insert(word);

    const size_t n = want.size(), m = got.size();
    std::vector<size_t> cost((n + 1) * (m + 1));
    auto at = [&](size_t i, size_t j) -> size_t & { return cost[i * (m + 1) + j]; };
    for (size_t i = 0; i <= n; ++i)
        for (size_t j = 0; j <= m; ++j) {
            if (i == 0 || j == 0) {
                at(i, j) = i + j;
            } else {
                at(i, j) = std::min({at(i - 1, j) + 1, at(i, j - 1) + 1, at(i - 1, j - 1) + (want[i - 1] != got[j - 1])});
            }
        }
    Score result;
    result.fixes = fixed.size();
    for (size_t i = n, j = m; i > 0 || j > 0;) {
        if (i > 0 && j > 0 && at(i, j) == at(i - 1, j - 1) + (want[i - 1] != got[j - 1])) {
            --i, --j;
            const auto fix = fixed.find(want[i]);
            const bool right = want[i] == got[j];
            if (fix != fixed.end()) {
                fixed.erase(fix);
                result.recovered += right;
            } else {
                ++result.words;
                result.damaged += !right;
                if (!right) result.changes.push_back({want[i], got[j]});
            }
        } else if (i > 0 && at(i, j) == at(i - 1, j) + 1) {
            --i;
            const auto fix = fixed.find(want[i]);
            if (fix != fixed.end()) {
                fixed.erase(fix);
            } else {
                ++result.words;
                ++result.damaged;
                result.changes.push_back({want[i], ""});
            }
        } else {
            --j;
            // An unfixed «бенч марки» has one word more than its label.
            if (segment.fixed.empty()) {
                ++result.damaged;
                result.changes.push_back({"", got[j]});
            }
        }
    }
    return result;
}

class Trainer {
public:
    Trainer(const std::vector<float> &base, const Config &config, const std::atomic<bool> &cancelled)
        : base_(base), config_(config), cancelled_(cancelled) {}

    // AdamW pulled towards the base weights instead of zero, so what the
    // lessons do not touch stays as it was.
    std::vector<float> train(const std::vector<const Segment *> &lessons, const std::vector<const Segment *> &replay,
                             const std::function<void()> &tick) const {
        std::vector<float> w = base_, m(w.size(), 0.0f), v(w.size(), 0.0f);
        std::mt19937 random(20261218);
        const int threads = std::max(1, std::min(config_.threads, int(config_.batch)));
        std::vector<std::vector<float>> partial(size_t(threads), std::vector<float>(w.size()));
        std::vector<const Segment *> order;
        size_t step = 0;
        const size_t per_epoch = lessons.size() + std::min(replay.size(), lessons.size() * config_.replay_per_lesson);
        const size_t steps = size_t(config_.epochs) * ((per_epoch + config_.batch - 1) / config_.batch);
        for (int epoch = 0; epoch < config_.epochs; ++epoch) {
            order = lessons;
            // Two ordinary segments per lesson, another sample every epoch.
            std::vector<const Segment *> rest = replay;
            std::shuffle(rest.begin(), rest.end(), random);
            rest.resize(per_epoch - lessons.size());
            order.insert(order.end(), rest.begin(), rest.end());
            std::shuffle(order.begin(), order.end(), random);
            for (size_t from = 0; from < order.size(); from += config_.batch) {
                const size_t count = std::min(config_.batch, order.size() - from);
                for (auto &g : partial) std::fill(g.begin(), g.end(), 0.0f);
                size_t tokens = 0;
                for (size_t i = 0; i < count; ++i) tokens += order[from + i]->label.size() + 1;
                parallel(count, threads, cancelled_, [&](size_t i, size_t k) {
                    const Segment &segment = *order[from + i];
                    transducer_loss(w, segment.features, segment.label, &partial[k], 1.0f / float(tokens));
                });
                ++step;
                update(w, m, v, partial, step, steps);
                tick();
            }
        }
        return w;
    }

    size_t steps(size_t lessons, size_t replay) const {
        const size_t per_epoch = lessons + std::min(replay, lessons * config_.replay_per_lesson);
        return size_t(config_.epochs) * ((per_epoch + config_.batch - 1) / config_.batch);
    }

private:
    void update(std::vector<float> &w, std::vector<float> &m, std::vector<float> &v,
                std::vector<std::vector<float>> &partial, size_t step, size_t steps) const {
        std::vector<float> &g = partial[0];
        // In slices, one thread each; cheap next to a batch of losses.
        const size_t slices = partial.size(), size = (kTrained + slices - 1) / slices;
        auto slice = [&](size_t k) { return std::make_pair(std::min(kTrained, k * size), std::min(kTrained, (k + 1) * size)); };
        std::vector<double> squares(slices, 0.0);
        parallel(slices, int(slices), cancelled_, [&](size_t k, size_t) {
            const auto [from, to] = slice(k);
            for (size_t j = 1; j < partial.size(); ++j)
                for (size_t i = from; i < to; ++i) g[i] += partial[j][i];
            for (size_t i = from; i < to; ++i) squares[k] += double(g[i]) * g[i];
        });
        const double norm = std::sqrt(std::accumulate(squares.begin(), squares.end(), 0.0));
        if (!std::isfinite(norm)) return;
        const float clip = norm > 1.0 ? float(1.0 / norm) : 1.0f;
        const double warm = std::min(1.0, double(step) / std::max<double>(1, 0.1 * double(steps)));
        const double cool = 0.5 * (1 + std::cos(3.14159265358979 * double(step) / double(steps + 1)));
        const float rate = float(config_.learning_rate * warm * cool);
        const float c1 = float(1 - std::pow(0.9, double(step))), c2 = float(1 - std::pow(0.999, double(step)));
        const float pull = float(config_.pull_to_base * warm * cool);
        parallel(slices, int(slices), cancelled_, [&](size_t k, size_t) {
            const auto [from, to] = slice(k);
            for (size_t i = from; i < to; ++i) {
                const float x = g[i] * clip;
                m[i] = 0.9f * m[i] + 0.1f * x;
                v[i] = 0.999f * v[i] + 0.001f * x * x;
                w[i] -= rate * (m[i] / c1) / (std::sqrt(v[i] / c2) + 1e-8f) + pull * (w[i] - base_[i]);
            }
        });
    }

    const std::vector<float> &base_;
    const Config &config_;
    const std::atomic<bool> &cancelled_;
};

json read_json(const fs::path &path) {
    std::ifstream in(path, std::ios::binary);
    std::stringstream buffer;
    buffer << in.rdbuf();
    return json::parse(buffer.str(), nullptr, false);
}

std::string text_field(const json &object, const char *key) {
    const auto it = object.find(key);
    return it != object.end() && it->is_string() ? it->get<std::string>() : std::string();
}

template <typename T>
void option(const json &object, const char *key, T &value) {
    const auto it = object.find(key);
    if (it != object.end() && it->is_number()) value = it->get<T>();
}

size_t fold_of(const std::string &id, int folds) {
    uint32_t hash = 2166136261u;
    for (unsigned char c : id) hash = (hash ^ c) * 16777619u;
    return hash % uint32_t(folds);
}

// The exported directory through the same C API the app uses: the proof
// that the files load and decode as the trainer thinks they do.
std::vector<std::string> transcribe_exported(const fs::path &model, const fs::path &assets, int threads,
                                             const std::vector<std::vector<float>> &clips) {
    const json config = {{"engine", "onnxruntime"}, {"model_directory", model.u8string()},
                         {"assets_directory", assets.u8string()}, {"provider", "cpu"}, {"intra_op_threads", threads}};
    sd_asr_handle *context = nullptr;
    char *error = nullptr;
    if (sd_asr_create(config.dump().c_str(), &context, &error) != SD_ASR_OK) {
        const std::string message = error ? error : "unknown error";
        sd_asr_free(error);
        throw std::runtime_error("the trained model does not load: " + message);
    }
    std::vector<std::string> texts;
    for (const auto &clip : clips) {
        char *result = nullptr;
        if (sd_asr_transcribe_pcm_f32(context, clip.data(), clip.size(), 16000, nullptr, &result, &error) != SD_ASR_OK) {
            sd_asr_free(error);
            sd_asr_destroy(context);
            throw std::runtime_error("the trained model does not transcribe");
        }
        texts.push_back(text_field(json::parse(result), "text"));
        sd_asr_free(result);
    }
    sd_asr_destroy(context);
    return texts;
}

}  // namespace

json run(const json &job, const std::function<void(const char *, size_t, size_t)> &progress,
         const std::atomic<bool> &cancelled) try {
    Config config;
    if (const auto tuning = job.find("tuning"); tuning != job.end()) {
        option(*tuning, "teacher_margin", config.teacher_margin);
        option(*tuning, "repeated_margin", config.repeated_margin);
        option(*tuning, "user_margin", config.user_margin);
        option(*tuning, "epochs", config.epochs);
        option(*tuning, "learning_rate", config.learning_rate);
        option(*tuning, "pull_to_base", config.pull_to_base);
        option(*tuning, "max_damage", config.max_damage);
        option(*tuning, "min_recovered", config.min_recovered);
        option(*tuning, "replay_per_lesson", config.replay_per_lesson);
    }
    option(job, "threads", config.threads);
    const fs::path model = fs::u8path(text_field(job, "model_directory")), assets = fs::u8path(text_field(job, "assets_directory"));
    const fs::path recordings = fs::u8path(text_field(job, "recordings_directory"));
    const fs::path output = fs::u8path(text_field(job, "output_directory"));
    const std::string teacher = text_field(job, "teacher");
    std::set<std::string> trusted, protected_words;
    for (const auto &name : job.value("trusted_correctors", json::array())) trusted.insert(name.get<std::string>());
    for (const auto &phrase : job.value("protected_phrases", json::array()))
        for (const auto &word : split_words(phrase.get<std::string>())) protected_words.insert(word_core(word));

    const Manifest manifest = load_manifest(model, assets, false);
    if (manifest.family != "gigaam_rnnt" || int_param(manifest, "vocab_size") != kVocab ||
        int_param(manifest, "blank_id") != kBlank || int_param(manifest, "max_symbols_per_frame") != kMaxSymbolsPerFrame) {
        throw std::runtime_error("personal learning supports only the GigaAM v3 e2e RNN-T model");
    }
    const std::vector<std::string> pieces = load_tokens(manifest.file("tokens").path, kVocab);
    const hotwords::UnigramTokenizer tokenizer(assets / "gigaam_v3_spm.tsv", pieces);
    const OnnxWeights graphs(fs::u8path(text_field(job, "base_decoder")), fs::u8path(text_field(job, "base_joint")));
    const std::vector<float> base = graphs.weights();

    // --- What was dictated -----------------------------------------------
    struct Dictation {
        std::string id;
        json record;
        bool has_teacher = false, has_user = false;
    };
    std::vector<Dictation> dictations;
    for (const auto &entry : fs::directory_iterator(recordings)) {
        if (entry.path().extension() != ".json") continue;
        Dictation d;
        d.record = read_json(entry.path());
        if (!d.record.is_object()) continue;
        d.id = entry.path().stem().u8string();
        d.has_teacher = d.record.value("corrected", json()).is_string() && trusted.count(text_field(d.record, "corrector"));
        d.has_user = d.record.value("edited", json()).is_string();
        // The user's server checked it since. Not for an edited one: there the
        // edit is compared with what the corrector had really inserted.
        if (!teacher.empty() && !d.has_user && text_field(d.record, "taught_by") == teacher) {
            d.record["corrected"] = text_field(d.record, "taught");
            d.has_teacher = true;
        }
        dictations.push_back(std::move(d));
    }
    // Newest first: the limits below then keep the recent speech.
    std::sort(dictations.begin(), dictations.end(), [](const Dictation &a, const Dictation &b) {
        return text_field(a.record, "at") > text_field(b.record, "at");
    });

    std::vector<Segment> segments;
    std::vector<std::vector<float>> clips;  // a few, for the final check
    std::vector<Candidate> candidates;
    std::map<std::string, std::set<size_t>> support, confirmed, kept;
    json corrector_fixes = json::array();
    double lesson_seconds = 0, replay_seconds = 0;
    size_t used = 0, done = 0;
    // Several short clips at once with two threads each: one clip does not
    // scale past a few threads.
    const size_t together = size_t(std::max(1, config.threads / 2));
    Encoder encoder(manifest, std::min(2, std::max(1, config.threads)));
    struct Heard {
        std::vector<Segment> segments;
        std::vector<std::vector<float>> clips;
        bool differs = false;
    };
    for (size_t from_index = 0; from_index < dictations.size(); from_index += together) {
        if (lesson_seconds + replay_seconds > config.lesson_seconds + config.replay_seconds) break;
        std::vector<Heard> batch(std::min(together, dictations.size() - from_index));
        const bool enough_replay = replay_seconds > config.replay_seconds;
        parallel(batch.size(), int(together), cancelled, [&](size_t k, size_t) {
            const Dictation &d = dictations[from_index + k];
            if (!d.has_teacher && !d.has_user) return;
            batch[k].differs = d.has_user || split_words(text_field(d.record, "rules")) != split_words(text_field(d.record, "corrected"));
            if (!batch[k].differs && enough_replay) return;
            WavAudio audio;
            std::string error;
            if (!read_wav_mono((recordings / fs::u8path(d.id + ".wav")).string(), audio, error) || audio.sample_rate != 16000) return;
            for (const auto &[from, to] : cut(audio.samples, 16000)) {
                Segment segment;
                segment.dictation = from_index + k;
                segment.seconds = double(to - from) / 16000;
                segment.features = encoder.run(audio.samples.data() + from, to - from);
                segment.heard = segment.label = greedy(base, segment.features);
                if (segment.heard.empty()) continue;
                batch[k].segments.push_back(std::move(segment));
                batch[k].clips.emplace_back(audio.samples.begin() + long(from), audio.samples.begin() + long(to));
            }
        });
        for (size_t k = 0; k < batch.size(); ++k) {
            progress("listening", ++done, dictations.size());
            if (batch[k].segments.empty()) continue;
            const size_t index = from_index + k;
            const Dictation &d = dictations[index];
            const std::string before = text_field(d.record, d.has_teacher ? "corrected" : "rules");
            ++used;
            std::vector<Word> heard;
            for (size_t i = 0; i < batch[k].segments.size(); ++i) {
                Segment &segment = batch[k].segments[i];
                (batch[k].differs ? lesson_seconds : replay_seconds) += segment.seconds;
                for (Word &word : words_of(segment.heard, pieces, segments.size()))
                    if (!word_core(word.text).empty()) heard.push_back(std::move(word));
                segments.push_back(std::move(segment));
                if (clips.size() < 6) clips.push_back(std::move(batch[k].clips[i]));
            }

            std::vector<std::string> heard_words;
            for (const Word &word : heard) heard_words.push_back(word.text);
            auto found = replacements(heard_words, split_words(before));
            auto given = replacements(heard_words, split_words(text_field(d.record, "asr")));
            for (Replacement &r : replacements(heard_words, split_words(text_field(d.record, "rules")))) given.push_back(std::move(r));
            auto inherited = [&](const Replacement &r) { return std::find(given.begin(), given.end(), r) != given.end(); };
            if (d.has_user) {
                // Against the edited text: a replacement the corrector did not
                // make is the user's; one the user took back is the
                // corrector's mistake and teaches nothing here.
                const auto final_words = split_words(text_field(d.record, "edited"));
                const auto by_user = replacements(heard_words, final_words);
                for (const Replacement &r : found) {
                    if (std::find(by_user.begin(), by_user.end(), r) != by_user.end()) continue;
                    std::string instead = r.heard;
                    for (const Replacement &u : by_user)
                        if (u.begin < r.end && r.begin < u.end) instead = u.replacement;
                    corrector_fixes.push_back({{"dictation", d.id}, {"heard", r.heard}, {"corrector", r.replacement}, {"user", instead}});
                }
                for (const Replacement &r : by_user) {
                    const bool mine = std::find(found.begin(), found.end(), r) == found.end();
                    candidates.push_back({index, r, mine, !mine && inherited(r), 0, 0, 0, {}, 0, ""});
                }
                found.clear();
            }
            for (const Replacement &r : found) candidates.push_back({index, r, false, inherited(r), 0, 0, 0, {}, 0, ""});
            for (size_t c = candidates.size(); c-- > 0 && candidates[c].dictation == index;) {
                Candidate &candidate = candidates[c];
                candidate.segment = heard[candidate.what.begin].segment;
                candidate.begin = heard[candidate.what.begin].begin;
                candidate.end = heard[candidate.what.end - 1].end;
                if (heard[candidate.what.end - 1].segment != candidate.segment) candidate.verdict = "across a cut";
                support[candidate.key()].insert(index);
                if (!candidate.inherited) confirmed[candidate.key()].insert(index);
            }
            // Words the teacher saw and left alone.
            std::set<size_t> touched;
            for (const Candidate &candidate : candidates)
                if (candidate.dictation == index)
                    for (size_t i = candidate.what.begin; i < candidate.what.end; ++i) touched.insert(i);
            for (size_t i = 0; i < heard.size(); ++i)
                if (!touched.count(i)) kept[word_core(heard[i].text)].insert(index);
        }
    }

    // --- Which corrections match the sound ---------------------------------
    std::set<std::string> taken_back;
    for (const json &fix : corrector_fixes) taken_back.insert(text_field(fix, "heard") + "\t" + word_core(text_field(fix, "corrector")));
    std::vector<size_t> undecided;
    for (size_t c = 0; c < candidates.size(); ++c) {
        Candidate &candidate = candidates[c];
        if (!candidate.verdict.empty()) continue;
        const Replacement &r = candidate.what;
        if (!candidate.from_user) {
            const auto from = split_words(r.heard), to = split_words(r.replacement_core);
            bool inflected = from.size() == to.size();
            for (size_t i = 0; inflected && i < from.size(); ++i)
                inflected = from[i] == to[i] || same_word_inflected(from[i], to[i]);
            bool own = false;
            for (const std::string &word : from) own = own || protected_words.count(word);
            if (inflected) candidate.verdict = "grammar";
            else if (candidate.inherited && !confirmed.count(candidate.key())) candidate.verdict = "not confirmed";
            else if (own) candidate.verdict = "word from the dictionary";
            else if (taken_back.count(candidate.key())) candidate.verdict = "taken back by the user";
            else if (from.size() == 1 && kept[r.heard].size() > support[candidate.key()].size()) candidate.verdict = "usually left as is";
        }
        if (!candidate.verdict.empty()) continue;
        const Segment &segment = segments[candidate.segment];
        std::string original;
        for (const Word &word : words_of(std::vector<Emission>(segment.heard.begin() + long(candidate.begin),
                                                               segment.heard.begin() + long(candidate.end)), pieces, 0))
            original += (original.empty() ? "" : " ") + word.text;
        std::vector<int> ids;
        if (!tokenizer.encode(with_punctuation(original, r.replacement), ids)) {
            candidate.verdict = "cannot be written by this model";
            continue;
        }
        // New tokens spread evenly over the time of the old ones.
        const int from = segment.heard[candidate.begin].frame, to = segment.heard[candidate.end - 1].frame;
        candidate.label.assign(segment.heard.begin(), segment.heard.begin() + long(candidate.begin));
        for (size_t k = 0; k < ids.size(); ++k)
            candidate.label.push_back({ids[k], from + int(size_t(to - from) * k / std::max<size_t>(1, ids.size() - 1))});
        candidate.label.insert(candidate.label.end(), segment.heard.begin() + long(candidate.end), segment.heard.end());
        undecided.push_back(c);
    }
    done = 0;
    parallel(undecided.size(), config.threads, cancelled, [&](size_t i, size_t) {
        Candidate &candidate = candidates[undecided[i]];
        const Segment &segment = segments[candidate.segment];
        const size_t changed = std::max<size_t>(1, candidate.label.size() - (segment.heard.size() - (candidate.end - candidate.begin)));
        candidate.margin = (transducer_loss(base, segment.features, candidate.label) -
                            transducer_loss(base, segment.features, segment.heard)) / double(changed);
        const double limit = candidate.from_user ? config.user_margin
                             : confirmed[candidate.key()].size() > 1 ? config.repeated_margin : config.teacher_margin;
        candidate.verdict = candidate.margin <= limit ? "accepted" : "does not match the sound";
    });

    // --- Lessons ------------------------------------------------------------
    std::vector<size_t> order(candidates.size());
    std::iota(order.begin(), order.end(), size_t(0));
    std::sort(order.begin(), order.end(), [&](size_t a, size_t b) { return candidates[a].begin > candidates[b].begin; });
    size_t accepted = 0;
    std::set<std::string> accepted_pairs;
    for (size_t c : order) {  // right to left, so token positions stay valid
        const Candidate &candidate = candidates[c];
        if (candidate.verdict != "accepted") continue;
        Segment &segment = segments[candidate.segment];
        const size_t tail = segment.heard.size() - candidate.end;
        const std::vector<Emission> fresh(candidate.label.begin() + long(candidate.begin), candidate.label.end() - long(tail));
        segment.label.erase(segment.label.begin() + long(candidate.begin), segment.label.begin() + long(candidate.end));
        segment.label.insert(segment.label.begin() + long(candidate.begin), fresh.begin(), fresh.end());
        segment.fixed.push_back(candidate.what.replacement_core);
        segment.fixed_keys.push_back(candidate.key());
        accepted_pairs.insert(candidate.key());
        ++accepted;
    }
    std::set<size_t> doubtful;  // a correction that was refused: the truth is unknown
    for (const Candidate &candidate : candidates)
        if (candidate.verdict != "accepted") doubtful.insert(candidate.segment);
    std::vector<size_t> lessons, replay;
    for (size_t i = 0; i < segments.size(); ++i) {
        if (!segments[i].fixed.empty()) lessons.push_back(i);
        else if (!doubtful.count(i)) replay.push_back(i);
    }

    json decisions = json::array();
    for (const Candidate &candidate : candidates) {
        decisions.push_back({{"dictation", dictations[candidate.dictation].id}, {"heard", candidate.what.heard},
                             {"replacement", candidate.what.replacement}, {"source", candidate.from_user ? "user" : "corrector"},
                             {"margin", std::round(candidate.margin * 100) / 100}, {"verdict", candidate.verdict}});
    }
    json report = {{"dictations", used}, {"lessons", accepted}, {"lesson_words", accepted_pairs.size()},
                   {"seconds", std::round(lesson_seconds + replay_seconds)}, {"decisions", decisions},
                   {"corrector_fixes", corrector_fixes}, {"accepted", false}};
    if (accepted < config.min_recovered) {
        report["reason"] = "not_enough_lessons";
        return report;
    }

    // --- Does it help on dictations it has not seen? ------------------------
    const Trainer trainer(base, config, cancelled);
    auto evaluate = [&](const std::vector<float> &weights, const std::vector<size_t> &which) {
        std::vector<Score> scores(which.size());
        parallel(which.size(), config.threads, cancelled, [&](size_t i, size_t) {
            scores[i] = score(segments[which[i]], greedy(weights, segments[which[i]].features), pieces);
        });
        Score total;
        for (const Score &s : scores) total += s;
        return total;
    };
    auto pointers = [&](const std::vector<size_t> &which) {
        std::vector<const Segment *> out;
        for (size_t i : which) out.push_back(&segments[i]);
        return out;
    };
    const size_t all_steps = trainer.steps(lessons.size(), replay.size()) * size_t(config.folds + 1);
    size_t step = 0;
    auto tick = [&] { progress("learning", std::min(++step, all_steps), all_steps); };
    // How much of the learned change to apply: the weights are blended with
    // the base ones, which keeps most of the gain and undoes most of the harm.
    constexpr double kStrengths[] = {1.0, 0.75, 0.5, 0.35};
    Score tried[std::size(kStrengths)], held_out_base;
    auto blend = [&](std::vector<float> weights, double strength) {
        for (size_t i = 0; i < weights.size(); ++i) weights[i] = base[i] + float(strength) * (weights[i] - base[i]);
        return weights;
    };
    for (int fold = 0; fold < config.folds; ++fold) {
        std::vector<size_t> train_lessons, train_replay, test;
        for (size_t i : lessons) (fold_of(dictations[segments[i].dictation].id, config.folds) == size_t(fold) ? test : train_lessons).push_back(i);
        for (size_t i : replay) (fold_of(dictations[segments[i].dictation].id, config.folds) == size_t(fold) ? test : train_replay).push_back(i);
        if (test.empty() || train_lessons.empty()) continue;
        const std::vector<float> weights = trainer.train(pointers(train_lessons), pointers(train_replay), tick);
        for (size_t s = 0; s < std::size(kStrengths); ++s) tried[s] += evaluate(blend(weights, kStrengths[s]), test);
        held_out_base += evaluate(base, test);
    }
    // «Damaged» counts every word that is not what the base model wrote. In
    // simulations with known texts at most a third of them were real new
    // errors (the rest fixed or reshuffled already wrong words), hence 1/2.
    auto share = [](const Score &score) { return score.words ? double(score.damaged) / double(score.words) : 1.0; };
    auto worth = [&](const Score &score) { return double(score.recovered) - 0.5 * double(score.damaged); };
    size_t best = std::size(kStrengths) - 1;
    json strengths = json::array();
    for (size_t s = std::size(kStrengths); s-- > 0;) {
        if (share(tried[s]) <= config.max_damage && worth(tried[s]) > worth(tried[best])) best = s;
        strengths.push_back({{"strength", kStrengths[s]}, {"recovered", tried[s].recovered}, {"damaged", tried[s].damaged}});
    }
    const Score &held_out = tried[best];
    report["held_out"] = {{"fixes", held_out.fixes}, {"recovered", held_out.recovered}, {"recovered_before", held_out_base.recovered},
                          {"words", held_out.words}, {"damaged", held_out.damaged}, {"damage", share(held_out)},
                          {"strength", kStrengths[best]}, {"tried", strengths}, {"changes", tried[0].changes}};
    if (held_out.recovered < held_out_base.recovered + config.min_recovered) {
        report["reason"] = "no_improvement";
        return report;
    }
    if (share(held_out) > config.max_damage ||
        worth(held_out) < double(held_out_base.recovered + config.min_recovered)) {
        report["reason"] = "would_spoil_other_words";
        return report;
    }

    // --- The model for use: all lessons, then the same check on disk --------
    const std::vector<float> weights = blend(trainer.train(pointers(lessons), pointers(replay), tick), kStrengths[best]);
    progress("checking", 0, 1);
    fs::remove_all(output);
    fs::create_directories(output);
    const fs::path decoder = output / "decoder.onnx", joint = output / "joint.onnx";
    graphs.write(weights, decoder, joint);
    for (const char *role : {"encoder", "tokens"}) {
        const fs::path source = manifest.file(role).path, target = output / source.filename();
        std::error_code error;
        fs::create_hard_link(source, target, error);  // same volume: no second copy of the encoder
        if (error) fs::copy_file(source, target);
    }
    json document = read_json(model / "manifest.json");
    for (const auto &[role, path] : {std::pair<const char *, fs::path>{"decoder", decoder}, {"joiner", joint}}) {
        document["files"][role] = {{"path", path.filename().u8string()}, {"size", fs::file_size(path)}, {"sha256", sha256_file(path)}};
    }
    document["personal"] = {{"lessons", accepted}, {"created_at", text_field(job, "now")}};
    std::ofstream(output / "manifest.json", std::ios::binary) << document.dump(1);

    const auto exported = transcribe_exported(output, assets, config.threads, clips);
    // Without spaces: the two write them differently around dashes and quotes.
    auto compact = [](std::string text) {
        text.erase(std::remove(text.begin(), text.end(), ' '), text.end());
        return text;
    };
    size_t different = 0;
    for (size_t i = 0; i < clips.size(); ++i)  // clips are the first segments, in order
        different += compact(text_of(greedy(weights, segments[i].features), pieces)) != compact(exported[i]);
    report["export_check"] = {{"clips", clips.size()}, {"different", different}};
    if (different > 1) {
        fs::remove_all(output);
        report["reason"] = "export_mismatch";
        return report;
    }
    progress("checking", 1, 1);
    report["accepted"] = true;
    return report;
} catch (const Cancelled &) {
    return {{"accepted", false}, {"reason", "cancelled"}};
}

}  // namespace learn
}  // namespace sdasr
