// Personal learning: gradients against finite differences, the banded loss
// on a toy case, and the teacher's word filter.
#include <cmath>
#include <iostream>
#include <random>

#include "learn/rnnt_net.h"
#include "learn/teacher.h"

using namespace sdasr::learn;

static int failures = 0;
static void check(bool ok, const std::string &what) {
    if (!ok) ++failures;
    std::cout << (ok ? "ok   " : "FAIL ") << what << "\n";
}

static std::string show(const std::string &heard, const std::string &taught) {
    std::string out;
    for (const auto &r : replacements(split_words(heard), split_words(taught))) {
        out += (out.empty() ? "" : " | ") + r.heard + ">" + r.replacement;
    }
    return out;
}

int main() {
    std::mt19937 random(7);
    std::normal_distribution<float> normal(0.0f, 1.0f);
    std::vector<float> weights(weight_count());
    for (float &x : weights) x = 0.05f * normal(random);
    Features features;
    features.frames = 40;
    features.data.resize(size_t(features.frames) * kEncoderDim);
    for (float &x : features.data) x = normal(random);
    const std::vector<Emission> target = {{5, 3}, {700, 9}, {700, 10}, {12, 30}};
    std::vector<float> gradient(weights.size(), 0.0f);
    const double loss = transducer_loss(weights, features, target, &gradient);
    check(std::isfinite(loss) && loss > 0, "loss is finite");
    check(std::abs(transducer_loss(weights, features, target) - loss) < 1e-6, "loss alone equals loss with gradient");
    for (const Slot &slot : slots()) {
        // The steepest weight of each tensor: the difference quotient of a
        // float loss is too noisy on flat ones.
        size_t index = slot.offset;
        for (size_t i = slot.offset; i < slot.offset + slot.count; ++i)
            if (std::abs(gradient[i]) > std::abs(gradient[index])) index = i;
        const float kept = weights[index], step = 4e-3f;  // small: ReLU kinks
        weights[index] = kept + step;
        const double up = transducer_loss(weights, features, target);
        weights[index] = kept - step;
        const double down = transducer_loss(weights, features, target);
        weights[index] = kept;
        const double numeric = (up - down) / (2 * step);
        check(std::abs(numeric - gradient[index]) < 0.03 * std::abs(numeric) + 2e-3,
              std::string("gradient ") + slot.name + " " + std::to_string(gradient[index]) + " ~ " + std::to_string(numeric));
    }

    check(show("ставь комит и пуш", "Ставь коммит и пуш.") == "комит>коммит", "doubled letter");
    check(show("гоняй бенч марки снова", "Гоняй бенчмарки снова") == "бенч марки>бенчмарки", "joined words");
    check(show("открой докере файл", "открой Docker файл") == "докере>Docker", "latin spelling");
    check(show("пофикси выловленные баги", "исправь обнаруженные ошибки").empty(), "paraphrase is ignored");
    check(show("ну это двадцать пять рублей", "это 25 рублей").empty(), "numbers and fillers are ignored");
    check(show("один два три", "один два три четыре").empty(), "insertions are ignored");
    check(show("Ещё раз", "еще раз").empty(), "case and yo are ignored");
    check(same_word_inflected("запросов", "запросы"), "inflection");
    check(!same_word_inflected("комит", "коммит") && !same_word_inflected("билт", "билд"), "spelling is not inflection");
    check(sound_key("комит") == sound_key("коммит") && sound_key("билт") == sound_key("билд"), "same sound");
    return failures ? 1 : 0;
}
