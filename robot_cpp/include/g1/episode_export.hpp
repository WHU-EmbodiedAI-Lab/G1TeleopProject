#pragma once
#include "g1/control.hpp"
#include <memory>

namespace g1 {
// Download only published sensor and image files. The caller authenticates the
// Mac role and must not hold any controller lock during filesystem access.
class EpisodeExport {
  public:
    explicit EpisodeExport(const std::string &raw_dir);
    ~EpisodeExport();
    Reply list(const Json &body);
    Reply read(const Json &body);

  private:
    struct Impl;
    std::unique_ptr<Impl> impl;
};
} // namespace g1
