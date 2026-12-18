#include "teacher.h"

#include <algorithm>
#include <map>
#include <set>

#include "../families/family_util.h"

namespace sdasr {
namespace learn {

namespace {

using Text = std::u32string;

Text decode(const std::string &text) {
    Text out;
    for (size_t i = 0; i < text.size();) out.push_back(next_code_point(text, i));
    return out;
}

std::string encode(const Text &text) {
    std::string out;
    for (char32_t c : text) {
        if (c < 0x80) {
            out += char(c);
        } else if (c < 0x800) {
            out += char(0xC0 | (c >> 6));
            out += char(0x80 | (c & 0x3F));
        } else if (c < 0x10000) {
            out += char(0xE0 | (c >> 12));
            out += char(0x80 | ((c >> 6) & 0x3F));
            out += char(0x80 | (c & 0x3F));
        } else {
            out += char(0xF0 | (c >> 18));
            out += char(0x80 | ((c >> 12) & 0x3F));
            out += char(0x80 | ((c >> 6) & 0x3F));
            out += char(0x80 | (c & 0x3F));
        }
    }
    return out;
}

char32_t lower(char32_t c) {
    if (c >= U'A' && c <= U'Z') return c + 32;
    if (c >= U'А' && c <= U'Я') return c + 32;
    if (c == U'Ё' || c == U'ё') return U'е';
    return c;
}

bool is_digit(char32_t c) { return c >= U'0' && c <= U'9'; }
bool is_cyrillic(char32_t c) { return c >= U'а' && c <= U'я'; }

Text trim(const Text &word) {
    size_t a = 0, b = word.size();
    while (a < b && !is_word_code_point(word[a])) ++a;
    while (b > a && !is_word_code_point(word[b - 1])) --b;
    return word.substr(a, b - a);
}

Text core(const std::string &word) {
    Text out = trim(decode(word));
    for (char32_t &c : out) c = lower(c);
    return out;
}

Text key_of(const std::string &text) {
    static const std::vector<std::pair<Text, Text>> latin = {
        {U"tion", U"шн"}, {U"sch", U"ш"}, {U"sh", U"ш"}, {U"ch", U"ч"}, {U"ck", U"к"}, {U"ph", U"ф"}, {U"th", U"т"},
        {U"ee", U"и"},    {U"ea", U"и"},  {U"oo", U"у"}, {U"ou", U"у"}, {U"ai", U"э"}, {U"ay", U"э"}, {U"qu", U"к"},
        {U"x", U"кс"},    {U"a", U"а"},   {U"b", U"б"},  {U"c", U"к"},  {U"d", U"д"},  {U"e", U"е"},  {U"f", U"ф"},
        {U"g", U"г"},     {U"h", U"х"},   {U"i", U"и"},  {U"j", U"ж"},  {U"k", U"к"},  {U"l", U"л"},  {U"m", U"м"},
        {U"n", U"н"},     {U"o", U"о"},   {U"p", U"п"},  {U"q", U"к"},  {U"r", U"р"},  {U"s", U"с"},  {U"t", U"т"},
        {U"u", U"у"},     {U"v", U"в"},   {U"w", U"в"},  {U"y", U"и"},  {U"z", U"з"},
    };
    static const std::map<char32_t, char32_t> merge = {
        {U'б', U'п'}, {U'в', U'ф'}, {U'г', U'к'}, {U'д', U'т'}, {U'ж', U'ш'}, {U'з', U'с'}, {U'щ', U'ш'},
        {U'о', U'а'}, {U'е', U'и'}, {U'э', U'и'}, {U'ы', U'и'}, {U'я', U'и'}, {U'ю', U'у'}, {U'й', U'и'},
    };
    Text in = decode(text), cyrillic, out;
    for (char32_t &c : in) c = lower(c);
    for (size_t i = 0; i < in.size();) {
        if (in[i] >= U'a' && in[i] <= U'z') {
            for (const auto &[from, to] : latin) {
                if (in.compare(i, from.size(), from) == 0) {
                    cyrillic += to;
                    i += from.size();
                    break;
                }
            }
        } else {
            if (is_cyrillic(in[i])) cyrillic += in[i];
            ++i;
        }
    }
    for (char32_t c : cyrillic) {
        if (c == U'ь' || c == U'ъ') continue;
        const auto it = merge.find(c);
        if (it != merge.end()) c = it->second;
        if (out.empty() || out.back() != c) out += c;
    }
    return out;
}

double similarity(const Text &a, const Text &b) {
    if (a.empty() || b.empty()) return a == b ? 1.0 : 0.0;
    std::vector<size_t> row(b.size() + 1);
    for (size_t j = 0; j <= b.size(); ++j) row[j] = j;
    for (size_t i = 1; i <= a.size(); ++i) {
        size_t diagonal = row[0];
        row[0] = i;
        for (size_t j = 1; j <= b.size(); ++j) {
            const size_t up = row[j];
            row[j] = std::min({up + 1, row[j - 1] + 1, diagonal + (a[i - 1] != b[j - 1])});
            diagonal = up;
        }
    }
    return 1.0 - double(row[b.size()]) / double(std::max(a.size(), b.size()));
}

bool has_digit(const Text &text) { return std::any_of(text.begin(), text.end(), is_digit); }

Text joined(const std::vector<Text> &words, size_t begin, size_t end) {
    Text out;
    for (size_t i = begin; i < end; ++i) {
        if (i > begin) out += U' ';
        out += words[i];
    }
    return out;
}

Text without_separators(Text text) {
    text.erase(std::remove_if(text.begin(), text.end(), [](char32_t c) { return c == U' ' || c == U'-'; }), text.end());
    return text;
}

// The endings of VocabularyHygiene.swift, as one set.
bool is_ending(const Text &ending, size_t stem) {
    static const std::set<Text> noun = {
        U"",   U"а",  U"я",  U"о",  U"е",  U"и",  U"ы",  U"у",  U"ю",  U"й",  U"ь",  U"ом", U"ем",  U"ой",  U"ей",
        U"ов", U"ев", U"ам", U"ям", U"ах", U"ях", U"ами", U"ями", U"ие", U"ия", U"ию", U"ии", U"их", U"им",  U"ым",
        U"ых", U"ая", U"ое", U"ую", U"ые", U"ый", U"ий", U"ью", U"ья", U"ье", U"ьи", U"яя", U"ее", U"юю",  U"ого",
        U"его", U"ому", U"ему", U"ыми", U"ими", U"ени", U"ери"};
    static const std::set<Text> verb = {U"л",  U"ла", U"ло", U"ли", U"ть",  U"ет",  U"ют", U"ит",
                                        U"ят", U"ут", U"ат", U"ешь", U"ишь", U"ете", U"ите"};
    return noun.count(ending) || (stem >= 3 && verb.count(ending));
}

}  // namespace

std::vector<std::string> split_words(const std::string &text) {
    std::vector<std::string> words;
    std::string word;
    for (size_t i = 0; i < text.size();) {
        const size_t start = i;
        if (is_space_code_point(next_code_point(text, i))) {
            if (!word.empty()) words.push_back(std::move(word));
            word.clear();
        } else {
            word.append(text, start, i - start);
        }
    }
    if (!word.empty()) words.push_back(std::move(word));
    return words;
}

std::string word_core(const std::string &word) { return encode(core(word)); }

std::string sound_key(const std::string &text) { return encode(key_of(text)); }

double sound_similarity(const std::string &a, const std::string &b) { return similarity(key_of(a), key_of(b)); }

bool same_word_inflected(const std::string &first, const std::string &second) {
    const Text a = core(first), b = core(second);
    if (a == b || a.size() < 3 || b.size() < 3) return false;
    if (!std::all_of(a.begin(), a.end(), is_cyrillic) || !std::all_of(b.begin(), b.end(), is_cyrillic)) return false;
    size_t shared = 0;
    while (shared < std::min(a.size(), b.size()) && a[shared] == b[shared]) ++shared;
    for (size_t stem = std::max<size_t>(2, std::max(a.size(), b.size()) > 3 ? std::max(a.size(), b.size()) - 3 : 0);
         stem <= shared; ++stem) {
        if (is_ending(a.substr(stem), stem) && is_ending(b.substr(stem), stem)) return true;
    }
    return false;
}

std::vector<Replacement> replacements(const std::vector<std::string> &heard, const std::vector<std::string> &taught) {
    std::vector<Text> a, b;
    for (const auto &word : heard) a.push_back(core(word));
    for (const auto &word : taught) b.push_back(core(word));
    const size_t n = a.size(), m = b.size();

    // Word alignment; a substitution costs less the more alike the words are.
    std::vector<Text> ka, kb;
    for (const auto &word : heard) ka.push_back(key_of(word));
    for (const auto &word : taught) kb.push_back(key_of(word));
    std::vector<double> cost((n + 1) * (m + 1));
    auto at = [&](size_t i, size_t j) -> double & { return cost[i * (m + 1) + j]; };
    auto change = [&](size_t i, size_t j) { return a[i] == b[j] ? 0.0 : 0.3 + 1.6 * (1 - similarity(ka[i], kb[j])); };
    for (size_t i = 0; i <= n; ++i) {
        for (size_t j = 0; j <= m; ++j) {
            double best = i + j == 0 ? 0 : 1e9;
            if (i > 0) best = std::min(best, at(i - 1, j) + 0.9);
            if (j > 0) best = std::min(best, at(i, j - 1) + 0.9);
            if (i > 0 && j > 0) best = std::min(best, at(i - 1, j - 1) + change(i - 1, j - 1));
            at(i, j) = best;
        }
    }
    // Runs of changed words between unchanged ones.
    struct Run {
        size_t a0, a1, b0, b1;
        std::vector<std::pair<size_t, size_t>> pairs;
    };
    std::vector<Run> runs;
    bool open = false;
    for (size_t i = n, j = m; i > 0 || j > 0;) {
        const double here = at(i, j);
        int move;
        if (i > 0 && j > 0 && std::abs(here - at(i - 1, j - 1) - change(i - 1, j - 1)) < 1e-9) {
            move = 0;
        } else {
            move = i > 0 && std::abs(here - at(i - 1, j) - 0.9) < 1e-9 ? 1 : 2;
        }
        if (move == 0 && a[i - 1] == b[j - 1]) {
            open = false;
            --i, --j;
            continue;
        }
        if (!open) runs.push_back({i, i, j, j, {}});
        open = true;
        Run &run = runs.back();
        if (move != 2) --i;
        if (move != 1) --j;
        if (move == 0) run.pairs.push_back({i, j});
        run.a0 = i;
        run.b0 = j;
    }
    std::reverse(runs.begin(), runs.end());

    std::vector<Replacement> out;
    auto add = [&](size_t a0, size_t a1, size_t b0, size_t b1) {
        if (a0 == a1 || b0 == b1 || a1 - a0 > 3 || b1 - b0 > 3) return false;
        const Text from = joined(a, a0, a1), to = joined(b, b0, b1);
        if (from.empty() || to.empty() || from == to || has_digit(from) || has_digit(to)) return false;
        const Text from_key = key_of(encode(without_separators(from))), to_key = key_of(encode(without_separators(to)));
        if (similarity(from_key, to_key) < 0.5) return false;
        std::string written;
        for (size_t j = b0; j < b1; ++j) written += (j > b0 ? " " : "") + taught[j];
        out.push_back({a0, a1, encode(from), encode(trim(decode(written))), encode(to)});
        return true;
    };
    for (const Run &run : runs) {
        const bool one_to_one = run.pairs.size() == run.a1 - run.a0 && run.pairs.size() == run.b1 - run.b0;
        if (!one_to_one && add(run.a0, run.a1, run.b0, run.b1)) continue;  // «бенч марки» -> «бенчмарки»
        for (auto pair = run.pairs.rbegin(); pair != run.pairs.rend(); ++pair) {
            add(pair->first, pair->first + 1, pair->second, pair->second + 1);
        }
    }
    return out;
}

}  // namespace learn
}  // namespace sdasr
