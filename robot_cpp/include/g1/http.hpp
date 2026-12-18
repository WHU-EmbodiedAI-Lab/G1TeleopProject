#pragma once

#include <cstdint>
#include <functional>
#include <memory>
#include <string>
#include <utility>

#include <nlohmann/json.hpp>

namespace g1 {

// Returns (mac.token, api.token). Existing credentials only, never rotates them.
std::pair<std::string, std::string> load_tokens(const std::string &dir);

// IPv4 loopback only. Handler calls can overlap and must be thread-safe and
// bounded. Start and stop are lifecycle operations for the owning thread.
class HttpServer final {
  public:
    using Response = std::pair<int, nlohmann::json>;
    using Handler = std::function<Response(const std::string &role, const std::string &action,
                                           const nlohmann::json &body)>;

    HttpServer(std::string macToken, std::string apiToken, Handler handler, std::uint16_t port = 8765);
    ~HttpServer();
    HttpServer(const HttpServer &) = delete;
    HttpServer &operator=(const HttpServer &) = delete;

    HttpServer &start();
    void stop();
    std::uint16_t port() const;

  private:
    struct Impl;
    std::unique_ptr<Impl> impl_;
};

} // namespace g1
