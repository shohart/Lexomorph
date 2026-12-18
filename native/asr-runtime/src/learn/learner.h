// One learning run over the dictations the app kept on this machine.
#pragma once

#include <atomic>
#include <functional>

#include "common.h"

namespace sdasr {
namespace learn {

// `job`: see host/learner_main.cpp. `progress(stage, done, total)`.
// Returns the report; writes a model only when report["accepted"] is true.
json run(const json &job, const std::function<void(const char *, size_t, size_t)> &progress,
         const std::atomic<bool> &cancelled);

}  // namespace learn
}  // namespace sdasr
