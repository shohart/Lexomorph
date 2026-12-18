// What a correction teaches the speech model: finds, between what the model
// heard and the corrected text, the short word replacements that can be
// recognition errors, and drops paraphrases, grammar and formatting.
// The survivors still have to match the audio (learner.cpp).
#pragma once

#include <cstddef>
#include <string>
#include <utility>
#include <vector>

namespace sdasr {
namespace learn {

// Words of a transcript, split at whitespace.
std::vector<std::string> split_words(const std::string &text);

// Lowercase, "ё" -> "е", punctuation trimmed at both ends.
std::string word_core(const std::string &word);

// Crude "how it sounds" form: Latin letters by their Russian reading,
// voiced/unvoiced and unstressed-vowel pairs merged, doubles collapsed.
std::string sound_key(const std::string &text);

// 1 = same sound key, 0 = nothing in common.
double sound_similarity(const std::string &a, const std::string &b);

// Same word in another grammatical form («запросов» / «запросы»).
bool same_word_inflected(const std::string &a, const std::string &b);

// heard[begin, end) was replaced by `replacement`.
struct Replacement {
    size_t begin = 0, end = 0;
    std::string heard;        // word cores joined with a space
    std::string replacement;  // as written by the teacher, edge punctuation trimmed
    std::string replacement_core;
    bool operator==(const Replacement &o) const {
        return begin == o.begin && end == o.end && replacement_core == o.replacement_core;
    }
};

// Short (<= 3 words a side) similar-sounding replacements. Insertions,
// deletions and anything with digits are ignored.
std::vector<Replacement> replacements(const std::vector<std::string> &heard, const std::vector<std::string> &taught);

}  // namespace learn
}  // namespace sdasr
