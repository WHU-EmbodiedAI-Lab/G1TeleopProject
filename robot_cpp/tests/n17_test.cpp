#include "g1/n17.hpp"
#include <cmath>
#include <iostream>
#include <limits>
#include <stdexcept>
using J = nlohmann::json;

static void check(bool ok) {
    if (!ok)
        throw std::runtime_error("N17 regression failure");
}
template <class F> static void reject(F f) {
    try {
        f();
    } catch (const std::invalid_argument &) {
        return;
    }
    throw std::runtime_error("N17 invalid input was accepted");
}
static J predict(const J &obs, const J &actions, const std::string &format) {
    J pred{{"format", format}, {"actions", actions}};
    for (auto key : {"schema", "runtime_id", "epoch", "sample", "image_id"})
        pred[key] = obs.at(key);
    return pred;
}
static void suite(const g1::N17 &net) {
    const std::string digest(64, 'a');
    J state{{"q", {1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14}},
            {"hand_left", {1, 1, 0, 0, 0, 0}},
            {"hand_right", {0, 0, 0.5, 0, 0, 0}},
            {"epoch", 2},
            {"sample", 45},
            {"runtime_id", 19}};
    const auto obs = net.observe(state, digest, 12.0);
    check(obs.at("normalized_state").size() == 26 && obs.at("zero_range_action").size() == 4);
    const auto &q = obs.at("state_rad");
    check(q[0] == 1 && q[1] == 8 && q[12] == 7 && q[13] == 14 && q[14] == 1.52f && q[15] == 1.05f &&
          q[22] == 0.735f);
    for (const auto &v : obs.at("normalized_state"))
        check(v >= -1 && v <= 1);
    J pred = predict(obs, J(16, q), "absolute_rad");
    auto assess = [&](double t) { return net.assess(obs, pred, t); };
    auto early = assess(12.19);
    check(!early.at("executed") && early.at("shadow_only") && !early.at("stale_sample") &&
          early.at("peak_arm_delta_rad") == 0 && !early.at("first_arm_offset_exceeded"));
    check(assess(14.50).at("stale_sample") && !assess(14.50).at("target_expired"));
    check(assess(15.00).at("target_expired") && assess(15.00).at("horizon_elapsed"));
    check(assess(12.8).at("horizon_elapsed") && !assess(12.8).at("executed"));
    pred["actions"][0][1] = 9.0;
    check(assess(12.01).at("first_arm_offset_exceeded") && assess(12.01).at("arm_step_rate_exceeded"));
    for (auto key : {"runtime_id", "epoch", "sample", "image_id", "schema"}) {
        J bad = pred;
        bad[key] = 1234;
        reject([&] { net.assess(obs, bad, 12.1); });
    }
    reject([&] { assess(11.9); });
    reject([&] { net.observe(state, "bad", 12.0); });
    for (auto key : {"hand_left", "hand_right", "q", "sample", "epoch", "runtime_id"}) {
        J bad = state;
        bad[key] = nullptr;
        reject([&] { net.observe(bad, digest, 12.0); });
    }
    state["hand_left"][2] = 1.001;
    reject([&] { net.observe(state, digest, 12.0); });
    pred["actions"][1][1] = std::numeric_limits<double>::infinity();
    reject([&] { assess(12.1); });
    pred["actions"][1][1] = true;
    reject([&] { assess(12.1); });
    pred["actions"] = J(40, J(26, 2.f));
    reject([&] { assess(12.1); });
    pred["format"] = "normalized";
    auto decoded = net.decode(pred.at("actions"), "normalized");
    check(decoded[0][14] == 1.45f && decoded[15][25] == 0.f && !assess(12.1).at("executed"));
    pred["actions"][39][25] = nullptr;
    reject([&] { assess(12.1); });
    reject([&] { net.decode(J(16, J(26, 0)), "unknown"); });
    reject([&] { net.decode(J(40, J(25, 0)), "normalized"); });
}
int main(int argc, char **argv) try {
    g1::N17 net(argc > 1 ? argv[1] : "config/n17_stats.json");
    if (argc == 3 && std::string(argv[2]) == "--jsonl") {
        for (std::string line; std::getline(std::cin, line);) {
            auto row = J::parse(line);
            auto obs = net.observe(row.at("state"), row.at("image_id"), 12.0);
            auto pred = predict(obs, row.at("actions"), row.at("format"));
            J result{{"observation", obs},
                     {"report", net.assess(obs, pred, row.at("now"))},
                     {"decoded", net.decode(pred.at("actions"), pred.at("format"))}};
            std::cout << result.dump() << '\n';
        }
    } else {
        suite(net);
        std::cout << "N17 adapter checks passed\n";
    }
    return 0;
} catch (const std::exception &error) {
    std::cerr << error.what() << '\n';
    return 1;
}
