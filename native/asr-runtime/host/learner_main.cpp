// LexomorphLearner: one personal-learning run, then exit.
//
//   LexomorphLearner <job.json>
//
// job.json: {"model_directory", "assets_directory", "base_decoder",
//   "base_joint" (float graphs of the same model revision),
//   "recordings_directory" (<id>.wav + <id>.json), "output_directory",
//   "trusted_correctors": [...], "protected_phrases": [...], "threads", "now",
//   "teacher"? (the server whose "taught" text replaces "corrected")}
// Recording: {"at", "asr", "rules", "corrector"?, "corrected"?, "final", "edited"?,
//   "taught"?, "taught_by"?}
//
// stdout: one JSON object per line: {"stage","done","total"} and, last,
// {"report": {...}} or {"error": "..."}. Closing stdin cancels the run, so
// the helper never outlives the app.
#include <atomic>
#include <fstream>
#include <iostream>
#include <mutex>
#include <sstream>
#include <thread>

#include "learn/learner.h"

int main(int argc, char **argv) {
    if (argc != 2) {
        std::cerr << "usage: LexomorphLearner <job.json>\n";
        return 2;
    }
    static std::atomic<bool> cancelled{false};
    std::thread([] {
        while (std::cin.get() != std::char_traits<char>::eof()) {
        }
        cancelled = true;
    }).detach();
    auto say = [](const sdasr::json &line) {
        std::cout << line.dump(-1, ' ', false, sdasr::json::error_handler_t::replace) << std::endl;
    };
    int status = 0;
    try {
        std::ifstream in(std::filesystem::u8path(argv[1]), std::ios::binary);
        std::stringstream text;
        text << in.rdbuf();
        const auto report = sdasr::learn::run(
            sdasr::json::parse(text.str()),
            [&](const char *stage, size_t done, size_t total) {
                say({{"stage", stage}, {"done", done}, {"total", total}});
            },
            cancelled);
        say({{"report", report}});
    } catch (const std::exception &error) {
        say({{"error", error.what()}});
        status = 1;
    }
    std::cout.flush();
    std::_Exit(status);  // the stdin thread is still blocked in a read
}
