#include "legacy.hpp"
#include <algorithm>
#include <cerrno>
#include <csignal>
#include <fcntl.h>
#include <fstream>
#include <openssl/crypto.h>
#include <openssl/evp.h>
#include <openssl/hmac.h>
#include <poll.h>
#include <spawn.h>
#include <sstream>
#include <sys/wait.h>
#include <unistd.h>
extern char **environ;

namespace g1::legacy {
std::int64_t mono() {
    using namespace std::chrono;
    return duration_cast<nanoseconds>(steady_clock::now().time_since_epoch()).count();
}
std::int64_t unixTime() {
    using namespace std::chrono;
    return duration_cast<nanoseconds>(system_clock::now().time_since_epoch()).count();
}
string env(const char *key, string fallback) {
    auto v = std::getenv(key);
    return v ? v : fallback;
}
string trim(const string &s) {
    auto i = s.find_first_not_of(" \t\r\n");
    return i == string::npos ? "" : s.substr(i, s.find_last_not_of(" \t\r\n") - i + 1);
}
std::vector<string> split(const string &s, char sep) {
    std::vector<string> parts;
    std::istringstream in(s);
    for (string part; std::getline(in, part, sep);)
        parts.push_back(part);
    return parts;
}
string readFile(const fs::path &path) {
    std::ifstream in(path, std::ios::binary);
    if (!in)
        throw Error(503, "cannot read file");
    return {std::istreambuf_iterator<char>(in), {}};
}
bool same(const string &a, const string &b) {
    return a.size() == b.size() && CRYPTO_memcmp(a.data(), b.data(), a.size()) == 0;
}
static string hex(const unsigned char *bytes, size_t length) {
    constexpr char digits[] = "0123456789abcdef";
    string s;
    for (size_t i = 0; i < length; ++i) {
        s += digits[bytes[i] >> 4];
        s += digits[bytes[i] & 15];
    }
    return s;
}
string sign(const string &key, const string &value) {
    unsigned char digest[EVP_MAX_MD_SIZE];
    unsigned int n;
    if (!HMAC(EVP_sha256(), key.data(), static_cast<int>(key.size()),
              reinterpret_cast<const unsigned char *>(value.data()), value.size(), digest, &n))
        throw Error(500, "SHA-256 authentication unavailable");
    return hex(digest, n);
}
string sha256(const fs::path &path) {
    std::ifstream in(path, std::ios::binary);
    std::unique_ptr<EVP_MD_CTX, decltype(&EVP_MD_CTX_free)> ctx(EVP_MD_CTX_new(), EVP_MD_CTX_free);
    if (!in || !ctx || EVP_DigestInit_ex(ctx.get(), EVP_sha256(), nullptr) != 1)
        throw Error(503, "cannot open uploaded file");
    char buffer[32768];
    while (in) {
        in.read(buffer, sizeof buffer);
        if (EVP_DigestUpdate(ctx.get(), buffer, static_cast<size_t>(in.gcount())) != 1)
            throw Error(503, "upload digest failed");
    }
    unsigned char digest[EVP_MAX_MD_SIZE];
    unsigned int n;
    if (!in.eof() || EVP_DigestFinal_ex(ctx.get(), digest, &n) != 1)
        throw Error(503, "upload read failed");
    return hex(digest, n);
}

// Only fixed service tools and fixed arguments are passed here. No shell and
// no request data are involved. Bound both time and bytes of child output.
string run(const std::vector<string> &args, std::chrono::milliseconds timeout) {
    std::vector<char *> argv;
    for (const auto &arg : args)
        argv.push_back(const_cast<char *>(arg.c_str()));
    argv.push_back(nullptr);
    int pipes[2];
    if (pipe(pipes))
        return {};
    posix_spawn_file_actions_t actions;
    posix_spawn_file_actions_init(&actions);
    posix_spawn_file_actions_adddup2(&actions, pipes[1], STDOUT_FILENO);
    posix_spawn_file_actions_addclose(&actions, pipes[0]);
    posix_spawn_file_actions_addclose(&actions, pipes[1]);
    posix_spawn_file_actions_addopen(&actions, STDERR_FILENO, "/dev/null", O_WRONLY, 0);
    pid_t pid;
    auto result = posix_spawnp(&pid, argv.front(), &actions, nullptr, argv.data(), environ);
    posix_spawn_file_actions_destroy(&actions);
    close(pipes[1]);
    if (result) {
        close(pipes[0]);
        return {};
    }
    std::int64_t until = mono() + timeout.count() * 1000000;
    string data;
    pollfd p{pipes[0], POLLIN, 0};
    bool exited = false;
    while (mono() < until && data.size() < 1024 * 1024) {
        if (poll(&p, 1, 50) > 0) {
            char bytes[4096];
            auto readBytes = read(p.fd, bytes, sizeof bytes);
            if (readBytes <= 0) {
                if (waitpid(pid, nullptr, WNOHANG) == pid) {
                    exited = true;
                    break;
                }
                usleep(1000);
            } else
                data.append(bytes, static_cast<size_t>(readBytes));
        }
    }
    close(p.fd);
    if (!exited) {
        kill(pid, SIGKILL);
        while (waitpid(pid, nullptr, 0) < 0 && errno == EINTR) {
        }
        return {};
    }
    return data;
}
} // namespace g1::legacy
