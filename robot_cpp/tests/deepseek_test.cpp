#include "g1/deepseek.hpp"
#include <nlohmann/json.hpp>

#include <cassert>
#include <cmath>
#include <cstdlib>
#include <stdexcept>
#include <string>
#include <sys/stat.h>
#include <unistd.h>

namespace {
using Json = nlohmann::json;
using Kind = g1::DeepSeekAction::Kind;
const std::string instruction = "向前30厘米，向右40厘米，再左转20度";
std::string reply;
int requests = 0;

// No API key, network connection, DDS or robot is needed.
std::string complete(const std::string &payload) {
    ++requests;
    const auto body = Json::parse(payload);
    assert(body.at("model") == "deepseek-flash");
    assert(body.at("messages").size() == 2 && body.at("messages").at(1).at("content") == instruction);
    assert(body.at("thinking").at("type") == "disabled" && body.at("stream") == false);
    assert(body.at("tools").size() == 2);
    assert(body.at("tools").at(0).at("function").at("name") == "move_relative");
    assert(body.at("tools").at(1).at("function").at("name") == "stop_motion");
    assert(payload.find("speed_m_s") == std::string::npos && payload.find("max_travel_m") == std::string::npos);
    return reply;
}

Json completion(const std::string &args, const std::string &name = "move_relative") {
    Json call{{"type", "function"}, {"id", "call_01"}, {"function", {{"name", name}, {"arguments", args}}}};
    Json assistant{{"role", "assistant"}, {"content", nullptr}, {"tool_calls", {call}}};
    Json choice{{"finish_reason", "tool_calls"}, {"message", assistant}, {"index", 0}};
    return {{"object", "chat.completion"}, {"choices", {choice}}};
}

g1::DeepSeekAction evaluate(const Json &response, double limit = .5) {
    reply = response.dump();
    const int before = requests;
    auto result = g1::deepseek_detail::plan(instruction, limit, complete);
    assert(requests == before + 1);
    return result;
}

void test_configuration() {
    // Clear any inherited configuration before exercising synthetic inputs.
    unsetenv("DEEPSEEK_API_KEY");
    unsetenv("DEEPSEEK_API_KEY_FILE");
    assert(!g1::deepseek_available());
    assert(g1::deepseek_plan(instruction, .5).kind == Kind::failed);
    const std::string sample(32, 'x');
    setenv("DEEPSEEK_API_KEY", (sample + "\r\n").c_str(), 1);
    assert(!g1::deepseek_available());
    setenv("DEEPSEEK_API_KEY", sample.c_str(), 1);
    assert(g1::deepseek_available());
    char path[] = "/tmp/g1-deepseek-test.XXXXXX";
    const int fd = mkstemp(path);
    assert(fd >= 0);
    setenv("DEEPSEEK_API_KEY_FILE", path, 1);
    assert(!g1::deepseek_available()); // A configured but invalid file cannot fall back to the environment.
    assert(write(fd, sample.data(), sample.size()) == ssize_t(sample.size()));
    assert(write(fd, "\n", 1) == 1);
    assert(fchmod(fd, 0400) == 0 && g1::deepseek_available());
    assert(fchmod(fd, 0644) == 0 && !g1::deepseek_available());
    assert(fchmod(fd, 0600) == 0 && g1::deepseek_available());
    const auto link = std::string(path) + ".link";
    assert(symlink(path, link.c_str()) == 0);
    setenv("DEEPSEEK_API_KEY_FILE", link.c_str(), 1);
    assert(!g1::deepseek_available());
    close(fd);
    unlink(link.c_str());
    unlink(path);
    unsetenv("DEEPSEEK_API_KEY_FILE");
    unsetenv("DEEPSEEK_API_KEY");
}
} // namespace

int main() {
    test_configuration();
    const auto valid = completion(R"({"distance_m":0.3,"lateral_m":-0.4,"yaw_deg":20})");
    auto action = evaluate(valid);
    assert(action.kind == Kind::move && action.distance_m == .3 && action.lateral_m == -.4 && action.yaw_deg == 20);
    assert(evaluate(valid, .49).kind == Kind::rejected); // Combined distance. Never truncate.
    assert(evaluate(completion(R"({"distance_m":0,"lateral_m":0,"yaw_deg":-90})")).kind == Kind::move);
    assert(evaluate(completion("{}", "stop_motion")).kind == Kind::stop);
    assert(evaluate(completion("{}", "move_relative")).kind == Kind::rejected);
    for (auto *name : {"stop_motion", "manual_mode", "manual_jog", "https://example.invalid/", ""})
        assert(evaluate(completion(R"({"distance_m":0.1,"lateral_m":0,"yaw_deg":0})", name)).kind == Kind::rejected);

    for (auto *args : {
             R"({"distance_m":0,"lateral_m":0,"yaw_deg":0})",
             R"({"distance_m":0,"lateral_m":0,"yaw_deg":-90.001})",
             R"({"distance_m":-0.50001,"lateral_m":0,"yaw_deg":0})",
             R"({"distance_m":-0.1,"lateral_m":0,"yaw_deg":0,"speed_m_s":0.1})",
             R"({"distance_m":0.1,"distance_m":0.2,"lateral_m":0,"yaw_deg":0})",
             R"({"distance_m":"0.1","lateral_m":0,"yaw_deg":0})",
             R"({"distance_m":false,"lateral_m":0,"yaw_deg":1})",
             R"({"distance_m":1e999,"lateral_m":0,"yaw_deg":0})",
             R"({"distance_m":0.1,"yaw_deg":0})", "[]", "{}{}", "{", "null"})
        assert(evaluate(completion(args)).kind == Kind::rejected);

    for (auto *mutation : {"choices", "calls", "extras", "finish", "content", "refusal", "type", "server"}) {
        auto response = valid;
        auto &choice = response["choices"][0];
        auto &message = choice["message"];
        auto &calls = message["tool_calls"];
        const std::string field = mutation;
        if (field == "choices")
            response["choices"].push_back(valid["choices"][0]);
        else if (field == "calls")
            calls.push_back(Json(calls[0]));
        else if (field == "extras")
            calls[0]["function"]["endpoint"] = "/v1/manual/move";
        else if (field == "finish")
            choice["finish_reason"] = "length";
        else if (field == "content")
            message["content"] = "continue walking";
        else if (field == "refusal")
            message["refusal"] = "denied";
        else if (field == "type")
            calls[0]["type"] = "other";
        else
            message["server_tool_calls"] = Json::array({1});
        assert(evaluate(response).kind == Kind::rejected);
    }

    for (auto malformed : {std::string(32769, 'x'), std::string(4000, '['),
                           valid.dump() + std::string(1, '\0'), "{\"choices\":[]," + valid.dump().substr(1)}) {
        reply = malformed;
        assert(g1::deepseek_detail::plan(instruction, .5, complete).kind == Kind::rejected);
    }
    reply.clear();
    assert(g1::deepseek_detail::plan(instruction, .5, complete).kind == Kind::failed);
    assert(g1::deepseek_detail::plan(instruction, .5, [](const std::string &) -> std::string {
        throw std::runtime_error("offline");
    }).kind == Kind::failed);
    const int before = requests;
    for (double limit : {0., .049, 1.01, std::nan(""), HUGE_VAL})
        assert(g1::deepseek_detail::plan(instruction, limit, complete).kind == Kind::rejected);
    for (auto invalid : {std::string("  "), std::string(513, 'x'), std::string("x\n"), std::string("\xff")})
        assert(g1::deepseek_detail::plan(invalid, .5, complete).kind == Kind::rejected);
    assert(requests == before);
}
