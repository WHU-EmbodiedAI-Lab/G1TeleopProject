#include "g1/head_follow.hpp"
#include "tracking_fixture.hpp"
#include <stdexcept>

#define CHECK(x)                                                                                              \
    do {                                                                                                      \
        if (!(x))                                                                                             \
            throw std::runtime_error("failed: " #x);                                                          \
    } while (false)

namespace {
using Follow = g1::HeadFollow;
using Json = nlohmann::json;

// Coordinates in the OpenXR world. Yaw is positive around the vertical Y axis.
Json camera(int frame, double x = 0, double z = 0, double yaw = 0, double height = 1.6) {
    const double angle = yaw * std::acos(-1.) / 180., c = std::cos(angle), s = std::sin(angle);
    auto e = tracking_fixture::camera();
    e["ts"] = 1770000000000LL + 40 * frame;
    e["value"]["camera"]["matrix"] = {c, 0, -s, 0, 0, 1, 0, 0, s, 0, c, 0, x, height, z, 1};
    return e;
}

void directions() {
    Follow follow;
    CHECK(!follow.update(camera(0), 1, 1).valid);
    follow.arm(1);
    auto cmd = follow.update(camera(0, 2, 3), 1, 1);
    CHECK(cmd.valid && !cmd.moving());
    CHECK(!follow.update(camera(1, 2, 2.98), 1.04, 1.04).moving());
    cmd = follow.update(camera(2, 2, 2.96), 1.08, 1.08);
    CHECK(cmd.moving() && cmd.forward == 1 && cmd.left == 0 && cmd.turn == 0 && cmd.speed_m_s == .15);
    cmd = follow.update(camera(3, 2, 2.96), 1.12, 1.12);
    CHECK(cmd.valid && !cmd.moving()); // still displaced, no further steps
    CHECK(!follow.update(camera(4, 1.996, 2.96), 1.16, 1.16).moving());
    cmd = follow.update(camera(5, 1.992, 2.96), 1.20, 1.20);
    CHECK(cmd.left == 1 && cmd.forward == 0 && std::abs(cmd.speed_m_s - .10) < 1e-6);
    CHECK(!follow.update(camera(6, 2, 2.97, -2), 1.24, 1.24).moving());
    cmd = follow.update(camera(7, 2.01, 2.98, -4), 1.28, 1.28);
    CHECK(cmd.forward == -1 && cmd.left == -1 && cmd.turn == -1 && cmd.turn_deg_s == 17.);
    CHECK(g1::Gait::valid_speed(cmd.speed_m_s, cmd.turn_deg_s));
    follow.disarm();
    CHECK(!follow.update(camera(8, 2.02, 2.99, -6), 1.32, 1.32).valid);

    // Starting with an arbitrary headset heading should still give body-forward.
    follow.arm(2);
    follow.update(camera(0, 0, 0, 90), 2, 2);
    follow.update(camera(1, -.01, 0, 90), 2.04, 2.04);
    cmd = follow.update(camera(2, -.02, 0, 90), 2.08, 2.08);
    CHECK(cmd.forward == 1 && cmd.left == 0 && cmd.turn == 0);
    follow.arm(3);
    follow.update(camera(0, 0, 0, 178), 3, 3);
    follow.update(camera(1, 0, 0, 179), 3.04, 3.04);
    cmd = follow.update(camera(2, 0, 0, -179), 3.08, 3.08);
    CHECK(cmd.turn == 1 && !cmd.forward && !cmd.left);
    cmd = follow.update(camera(3, 0, 0, -179), 3.12, 3.12);
    CHECK(cmd.valid && !cmd.moving());
}

void noise() {
    Follow follow;
    follow.arm(0);
    for (int i = 0; i < 60; ++i) {
        const int sign = (i % 2) ? -1 : 1;
        auto cmd = follow.update(camera(i, sign * .001, 0, sign * .14, 1.6 + sign * .01), i * .04, i * .04);
        CHECK(cmd.valid && !cmd.moving());
    }
    // A single spike, followed by a return, must not launch a new job.
    CHECK(!follow.update(camera(60, .02), 2.4, 2.4).moving());
    CHECK(!follow.update(camera(61), 2.44, 2.44).moving());
    CHECK(follow.enabled());
}

void faults() {
    Follow follow;
    auto reject = [&](const Json &event, double received = .04, double now = .04) {
        follow.arm(0);
        CHECK(follow.update(camera(0), 0, 0).valid);
        const auto out = follow.update(event, received, now);
        CHECK(!out.valid && !out.moving() && !follow.enabled());
        CHECK(!follow.update(camera(2), .08, .08).valid); // no automatic restart
    };
    reject(nullptr);
    reject(tracking_fixture::hands());
    reject(camera(0));
    reject(camera(-1));
    reject(camera(1, .4));
    reject(camera(1, 0, 0, 30));
    reject(camera(1, 0, 0, 0, 2.));
    reject(camera(1, NAN));
    reject(camera(1), .04, .2);
    reject(camera(1), .05, .04);
    reject(camera(1), -.01, .04);
    reject(camera(1), NAN, .04);
    reject(camera(1), .04, NAN);
    reject(camera(4));
    const auto pose = camera(1);
    auto invalid = pose;
    invalid["value"]["camera"]["matrix"][0] = 2;
    reject(invalid);
    invalid = pose;
    invalid["value"]["camera"]["matrix"] = {1, 0, 0, 0, 0, 0, 1, 0, 0, -1, 0, 0, 0, 1.6, 0, 1};
    reject(invalid);
    invalid = pose;
    invalid["return_epoch"] = 1;
    reject(invalid);
    invalid = pose;
    invalid["ts"] = "123";
    reject(invalid);

    follow.arm(1);
    CHECK(!follow.watchdog(1.16)); // no first frame
    follow.arm(2);
    CHECK(follow.update(camera(0), 2, 2).valid);
    CHECK(follow.watchdog(2.10) && !follow.watchdog(2.16));
    CHECK(!follow.update(camera(1), 2.17, 2.17).valid);
    follow.arm(3);
    CHECK(!follow.watchdog(2.9));
    follow.arm(4);
    CHECK(follow.update(camera(0), 4, 4).valid);
    CHECK(follow.update(camera(1), 4.10, 4.10).valid);
    CHECK(!follow.update(camera(2), 4.20, 4.20).valid); // client lags progressively
}
} // namespace

int main() {
    directions();
    noise();
    faults();
}
