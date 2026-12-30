#include "g1/motion.hpp"
#include "tracking_fixture.hpp"
#include <algorithm>
#include <cmath>
#include <iostream>
#include <stdexcept>
using J = nlohmann::json;
#define CHECK(expr)                                                                                          \
    do {                                                                                                     \
        if (!(expr))                                                                                         \
            throw std::runtime_error(#expr);                                                                 \
    } while (false)
namespace {
double distance(const J &a, const J &b) {
    CHECK(a.size() == b.size());
    double max = 0;
    for (size_t i = 0; i < a.size(); ++i)
        max = std::max(max, std::abs(a.at(i).get<double>() - b.at(i).get<double>()));
    return max;
}
} // namespace
int main(int argc, char **argv) {
    if (argc != 2) {
        std::cerr << "Pass a path to robot_cpp/assets\n";
        return 2;
    }
    g1::Motion m(argv[1]);
    const J head = tracking_fixture::camera();
    const J hands = tracking_fixture::hands();
    CHECK(g1::Motion::valid_event(head) && g1::Motion::valid_event(hands));
    CHECK(!g1::Motion::valid_event(tracking_fixture::collapsed()));
    for (const auto *side : {"left", "right"}) {
        auto raw = hands;
        auto &wrist = raw["value"][side];
        // Proper rotation, but +X rather than -Z points toward the fingers.
        wrist[0] = wrist[10] = 0;
        wrist[2] = wrist[5] = wrist[8] = -1;
        CHECK(!g1::Motion::valid_event(raw));
        auto reversed = hands;
        reversed["value"][side][0] = reversed["value"][side][5] = -1;
        CHECK(!g1::Motion::valid_event(reversed));
        auto tips = hands;
        auto &points = tips["value"][side];
        for (int tip : {9, 14, 19, 24}) {
            std::copy_n(points.begin() + 4 * 16 + 12, 3, points.begin() + tip * 16 + 12);
            CHECK(g1::Motion::valid_event(tips) == (tip != 24));
        }
        auto missing = hands;
        auto &joints = missing["value"][side];
        std::copy_n(joints.begin() + 12, 3, joints.begin() + 14 * 16 + 12);
        CHECK(!g1::Motion::valid_event(missing));
    }
    auto invalid_camera = head;
    invalid_camera["value"]["camera"]["matrix"][0] = -1;
    CHECK(!g1::Motion::valid_event(invalid_camera));
    CHECK(!g1::Motion::valid_event({{"etype", "HAND_MOVE"}}));
    const J q = {-.4, .5, .2, .3, -.2, .1, .3, .3, -.1, -.3, -.2, .3, -.2, -.1};
    const J rest = std::vector<double>(14, 0);
    // Independent Pinocchio 3.9.0 buildReducedModel on the source URDF with all
    // non-arm joints locked at neutral, then computeGeneralizedGravity.
    const J gravity = {-5.4966520954135145, 3.890577647475948,   1.2437997413436865,  -3.125285942802303,
                       .20325513427257408,  -1.1669864104360823, .12116171548249859,  -1.7281171606355066,
                       -1.8458086982360733, -.722520055344247,   -3.3267131438664954, -.06307396272942091,
                       -1.1976039228698494, .09088582040989991};
    // Pinocchio FK and independently minimized objective at (.5,+/-.22,.20),
    // both targets rotated +/-90 degrees about X.
    const J reference = {-1.088767859, .492447664,  -.539912788,  1.093672973, .617750032,
                         .072784019,   .077617300,  -1.021907723, -.494011541, .421388147,
                         .988181033,   -.705306134, .067191045,   -.019730002};
    auto tau_error = distance(m.gravity(q), gravity);
    auto out = m.solve(head, hands, q, rest);
    auto angle_error = distance(out.at("q"), reference);
    std::cout << "Max FK reference solution difference (rad): " << angle_error
              << ", gravity difference (Nm): " << tau_error << std::endl;
    CHECK(tau_error < 1.e-8 && angle_error < .001);
    CHECK(out.at("effort") == m.gravity(out.at("q")));
    // Independent Pinocchio link Jacobians and NLopt SLSQP with the original
    // DexPilot projection and normalization for this input.
    CHECK(distance(out.at("hand_left"), {.682057202, .736301352, .407966416, 0, 0, 0}) < .002);
    CHECK(distance(out.at("hand_right"), {.678025678, .749065019, .405834743, 0, 0, 0}) < .002);
    for (int i = 0; i < 30; ++i) {
        auto another = hands;
        for (auto side : {"left", "right"})
            for (int k = 0; k < 25; ++k)
                another.at("value").at(side)[16 * k + 14] =
                    hands.at("value").at(side).at(16 * k + 14).get<double>() + .10 * std::sin(.2 * i);
        auto next = m.solve(head, another, q, rest);
        for (const char *key : {"hand_left", "hand_right"}) {
            CHECK(next.at(key).size() == 6);
            for (const auto &v : next.at(key))
                CHECK(v >= 0 && v <= 1);
        }
    }
    m.reset();
    CHECK(m.solve(head, hands, q, rest) == out);
    // A saturated left shoulder and wrist with a moving right arm. The four
    // distinct solutions must keep a constant coordinate exactly constant,
    // including on ARM64 where multiply-adds can round it outside the URDF.
    m.reset();
    J near_limit = {-.85, .18, -2.61, .94, 1.97, -1.09, -1.47,
                    -.38, -.15, -.57, 1.26, .39, -.58, .46};
    for (int i = 0; i < 8; ++i) {
        near_limit[7] = -.38 + .001 * i;
        const auto filtered = m.solve(head, hands, near_limit, rest).at("q");
        CHECK(filtered.at(2) == -2.618);
        CHECK(filtered.at(4) == 1.972222054);
    }
    m.reset();
    for (int i = 0; i < 4; ++i) {
        auto invalid = hands;
        auto &left = invalid["value"]["left"];
        if (i == 0)
            left[0] = -1;
        if (i == 1)
            left[1] = .8;
        if (i == 2)
            left[8] = nullptr;
        if (i == 3)
            left.erase(8);
        CHECK(!g1::Motion::valid_event(invalid));
        bool rejected = false;
        try {
            m.solve(head, invalid, q, rest);
        } catch (const std::invalid_argument &) {
            rejected = true;
        }
        CHECK(rejected);
    }
    std::cout << "G1 arm and Revo2 offline motion checks passed\n";
}
