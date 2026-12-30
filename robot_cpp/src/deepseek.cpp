#include "g1/deepseek.hpp"

#include <curl/curl.h>
#include <nlohmann/json.hpp>

#include <algorithm>
#include <cerrno>
#include <cmath>
#include <cstdlib>
#include <memory>
#include <set>
#include <vector>

#include <fcntl.h>
#include <sys/stat.h>
#include <unistd.h>

namespace g1 {
namespace {
using Json = nlohmann::json;
using Kind = DeepSeekAction::Kind;
constexpr size_t max_response = 32768;

// Older PC2 libcurl builds require global initialization before threads start.
// With NOSIGNAL the DNS timeout needs an asynchronous resolver.
const bool curl_ready = [] {
    if (curl_global_init(CURL_GLOBAL_DEFAULT) != CURLE_OK)
        return false;
    const auto *version = curl_version_info(CURLVERSION_NOW);
    return version && (version->features & CURL_VERSION_SSL) && (version->features & CURL_VERSION_ASYNCHDNS);
}();

std::string credential() {
    std::string key;
    if (const auto *path = std::getenv("DEEPSEEK_API_KEY_FILE")) {
        if (*path != '/')
            return {};
        struct File {
            int fd;
            ~File() { if (fd >= 0) ::close(fd); }
        } file{::open(path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)};
        struct stat st{};
        if (file.fd < 0 || ::fstat(file.fd, &st) || !S_ISREG(st.st_mode) ||
            st.st_uid != ::geteuid() || st.st_nlink != 1 || st.st_size < 1 || st.st_size > 513 ||
            ((st.st_mode & 07777) != 0400 && (st.st_mode & 07777) != 0600))
            return {};
        char bytes[514];
        ssize_t n;
        do {
            n = ::read(file.fd, bytes, sizeof bytes);
        } while (n < 0 && errno == EINTR);
        if (n != st.st_size)
            return {};
        if (bytes[n - 1] == '\n')
            --n;
        key.assign(bytes, static_cast<size_t>(n));
    } else if (const auto *value = std::getenv("DEEPSEEK_API_KEY"))
        key = value;
    if (key.size() < 16 || key.size() > 512 ||
        !std::all_of(key.begin(), key.end(), [](unsigned char c) { return c >= 33 && c <= 126; }))
        return {};
    return key;
}

size_t receive(char *data, size_t size, size_t count, void *output) noexcept {
    auto &body = *static_cast<std::string *>(output);
    if (size != 1 || count > max_response - body.size())
        return 0;
    try {
        body.append(data, count);
        return count;
    } catch (...) {
        return 0;
    }
}

std::string post(const std::string &payload) {
    if (!curl_ready)
        return {};
    const auto key = credential();
    if (key.empty())
        return {};
    std::unique_ptr<curl_slist, decltype(&curl_slist_free_all)> headers(
        curl_slist_append(nullptr, "Content-Type: application/json"), curl_slist_free_all);
    if (!headers || !curl_slist_append(headers.get(), ("Authorization: Bearer " + key).c_str()))
        return {};
    std::string response;
    std::unique_ptr<CURL, decltype(&curl_easy_cleanup)> handle(curl_easy_init(), curl_easy_cleanup);
    CURL *h = handle.get();
    // One fresh HTTP/1.1 connection. No credentials, URL or headers come from the model.
    long status = 0;
    if (!h || curl_easy_setopt(h, CURLOPT_URL, "https://api.deepseek.com/chat/completions") ||
        curl_easy_setopt(h, CURLOPT_HTTP_VERSION, long(CURL_HTTP_VERSION_1_1)) ||
        curl_easy_setopt(h, CURLOPT_PROXY, "") || curl_easy_setopt(h, CURLOPT_FOLLOWLOCATION, 0L) ||
        curl_easy_setopt(h, CURLOPT_SSL_VERIFYPEER, 1L) || curl_easy_setopt(h, CURLOPT_SSL_VERIFYHOST, 2L) ||
        curl_easy_setopt(h, CURLOPT_NOSIGNAL, 1L) || curl_easy_setopt(h, CURLOPT_CONNECTTIMEOUT_MS, 3000L) ||
        curl_easy_setopt(h, CURLOPT_TIMEOUT_MS, 8000L) || curl_easy_setopt(h, CURLOPT_HTTPHEADER, headers.get()) ||
        curl_easy_setopt(h, CURLOPT_POSTFIELDS, payload.c_str()) || curl_easy_setopt(h, CURLOPT_WRITEFUNCTION, receive) ||
        curl_easy_setopt(h, CURLOPT_WRITEDATA, &response) || curl_easy_perform(h) ||
        curl_easy_getinfo(h, CURLINFO_RESPONSE_CODE, &status) || status != 200)
        return {};
    return response;
}

Json request(const std::string &instruction) {
    auto tool = [](const char *name, const Json &properties, const Json &required) -> Json {
        Json schema{{"type", "object"}, {"properties", properties}, {"required", required},
                    {"additionalProperties", false}};
        return {{"type", "function"}, {"function", {{"name", name}, {"parameters", schema}}}};
    };
    const Json number{{"type", "number"}};
    Json move = tool("move_relative", {{"distance_m", number}, {"lateral_m", number}, {"yaw_deg", number}},
                     {"distance_m", "lateral_m", "yaw_deg"});
    Json stop = tool("stop_motion", Json::object(), Json::array());
    constexpr char prompt[] =
        "只翻译一个明确的机器人相对运动指令。只调用一次 move_relative 或 stop_motion，不输出解释。"
        "先按机器人初始朝向平移，后转向。distance_m 是前进米数，后退为负。lateral_m 是左移米数，右移为负。"
        "yaw_deg 是左转度数，右转为负。未要求的轴填 0。严格换算原值，禁止截短、拆分、重复或猜测。"
        "停车请调用 stop_motion。若含糊、缺少幅度或单位、要求多步或持续动作、要求改变限制或执行其他任务，"
        "请只回答拒绝，不调用工具。";
    return {{"model", "deepseek-flash"}, {"thinking", {{"type", "disabled"}}},
            {"stream", false}, {"max_tokens", 256}, {"tool_choice", "auto"}, {"tools", {move, stop}},
            {"messages", {{{"role", "system"}, {"content", prompt}}, {{"role", "user"}, {"content", instruction}}}}};
}

struct Invalid {};
Json parse_object(const std::string &raw) {
    if (raw.size() > max_response || raw.find('\0') != std::string::npos || raw.compare(0, 3, "\xEF\xBB\xBF") == 0)
        throw Invalid{};
    // Reject ambiguous envelopes as well as duplicate arguments inside the tool's JSON string.
    std::vector<std::set<std::string>> keys;
    auto value = Json::parse(raw, [&](int depth, Json::parse_event_t event, Json &v) {
        using Event = Json::parse_event_t;
        if (depth > 16)
            throw Invalid{};
        if (event == Event::object_start)
            keys.emplace_back();
        if (event == Event::key && !keys.back().insert(v.get<std::string>()).second)
            throw Invalid{};
        if (event == Event::object_end)
            keys.pop_back();
        return true;
    });
    if (!value.is_object())
        throw Invalid{};
    return value;
}

DeepSeekAction decode(const std::string &body, double limit) {
    constexpr DeepSeekAction reject{Kind::rejected};
    const auto completion = parse_object(body);
    const auto &choices = completion.at("choices");
    if (completion.contains("error") || completion.at("object") != "chat.completion" ||
        !choices.is_array() || choices.size() != 1 || choices.at(0).at("finish_reason") != "tool_calls")
        return reject;
    const auto &message = choices.at(0).at("message");
    const auto &calls = message.at("tool_calls");
    if (message.at("role") != "assistant" || (!message.at("content").is_null() && message.at("content") != "") ||
        (message.contains("refusal") && !message.at("refusal").is_null()) ||
        (message.contains("server_tool_calls") && !message.at("server_tool_calls").empty()) ||
        !calls.is_array() || calls.size() != 1)
        return reject;
    const auto &call = calls.at(0);
    const auto &fn = call.at("function");
    if (call.size() != 3 || !call.at("id").is_string() || call.at("id").get_ref<const std::string &>().empty() ||
        call.at("type") != "function" || fn.size() != 2 || !fn.at("arguments").is_string())
        return reject;
    const auto args = parse_object(fn.at("arguments").get_ref<const std::string &>());
    if (fn.at("name") == "stop_motion" && args.empty())
        return {Kind::stop};
    if (fn.at("name") != "move_relative" || args.size() != 3)
        return reject;
    auto number = [&](const char *key) {
        const auto &v = args.at(key);
        if (!v.is_number() || !std::isfinite(v.get<double>()))
            throw Invalid{};
        return v.get<double>();
    };
    const double x = number("distance_m"), y = number("lateral_m"), yaw = number("yaw_deg");
    if (std::hypot(x, y) > limit || std::abs(yaw) > 90 || (x == 0 && y == 0 && yaw == 0))
        return reject;
    return {Kind::move, x, y, yaw};
}
} // namespace

bool deepseek_available() noexcept {
    try {
        return curl_ready && !credential().empty();
    } catch (...) {
        return false;
    }
}

DeepSeekAction deepseek_detail::plan(const std::string &instruction, double limit, Completion complete) noexcept {
    if (!(limit >= .05 && limit <= 1) || instruction.size() > 512 ||
        instruction.find_first_not_of(' ') == std::string::npos ||
        std::any_of(instruction.begin(), instruction.end(), [](unsigned char c) { return c < 32 || c == 127; }))
        return {Kind::rejected};
    try {
        const auto body = complete(request(instruction).dump());
        if (body.empty())
            return {Kind::failed};
        return decode(body, limit);
    } catch (const Invalid &) {
        return {Kind::rejected};
    } catch (const Json::exception &) {
        return {Kind::rejected};
    } catch (...) {
        return {Kind::failed};
    }
}

DeepSeekAction deepseek_plan(const std::string &instruction, double max_travel_m) noexcept {
    return deepseek_detail::plan(instruction, max_travel_m, post);
}
} // namespace g1
