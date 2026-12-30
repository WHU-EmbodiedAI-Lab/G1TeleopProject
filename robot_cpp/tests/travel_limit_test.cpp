#include "g1/gait.hpp"
#include <cassert>
#include <limits>

using g1::Gait;
using g1::gait_detail::TravelLimit;
using g1::gait_detail::sdk_velocity;

int main() {
    constexpr auto nan = std::numeric_limits<double>::quiet_NaN();
    constexpr auto inf = std::numeric_limits<double>::infinity();
    // Validate before enqueueing. A diagonal move uses the vector norm.
    assert(TravelLimit::accepts(.3, -.4, 90, .5));
    assert(!TravelLimit::accepts(.3, -.4, 90, .49));
    assert(!TravelLimit::accepts(.8, .8, 0, {}));
    assert(!TravelLimit::accepts(0, 0, 0, .5));
    assert(!TravelLimit::accepts(0, 0, -91, .5));
    assert(TravelLimit::accepts(0, 0, -90, .05));
    assert(!TravelLimit::accepts(nan, 0, 0, .5));
    assert(!TravelLimit::accepts(0, 0, inf, .5));
    for (double cap : {-1., 0., 1.01, inf, nan}) {
        assert(!TravelLimit::accepts(0, 0, 30, cap));
        assert(!TravelLimit(cap).observe(0, 0));
    }

    // Returning to the start consumes the same budget as going forward.
    TravelLimit loop(.5, 10, -1);
    assert(loop.observe(10.125, -1));
    assert(loop.observe(10.125, -.875));
    assert(loop.observe(10.125, -.875)); // repeated pose
    assert(loop.observe(10, -.875));
    assert(!loop.observe(10, -1));
    assert(loop.travel_m() == .5);
    assert(!loop.observe(10, -1));  // latched, even when stationary
    assert(!loop.allow_pulse(1., 0, 0, .1, .12, .04));

    TravelLimit turn(.1);
    assert(turn.allow_pulse(1., 0, 0, .1, .12, .04));
    assert(turn.observe(.03, .04)); // planar drift during rotation
    assert(!turn.observe(-.03, .04));
    assert(std::abs(turn.travel_m() - .11) < 1.e-10);

    // Account for an in-flight command and stale odometry before the next
    // full pulse. A smaller velocity or a heartbeat cannot restart it.
    TravelLimit last(.1);
    assert(last.observe(.05, 0));
    assert(last.allow_pulse(1, 0, .2, .2, .12, .04));
    assert(last.observe(.06, 0));
    assert(!last.allow_pulse(1.05, .06, .2, .2, .12, .04));
    assert(!last.allow_pulse(1.4, 0, .06, .2, .12, .04));

    // A sequence of fresh but frozen positions cannot extend the command.
    TravelLimit frozen(.05);
    for (int i = 0; i < 7; ++i) {
        assert(frozen.observe(0, 0));
        assert(frozen.allow_pulse(1. + i * .05, 0, .1, .1, .12, .04));
    }
    assert(!frozen.allow_pulse(1.35, 0, .1, .1, .12, .04));
    TravelLimit ordinary;
    assert(ordinary.observe(1, 1));
    assert(ordinary.allow_pulse(5, 0, .3, .3, .12, .04));

    TravelLimit fault(.1);
    assert(!fault.observe(nan, 0));
    assert(!fault.observe(0, 0));
    assert(!TravelLimit(.1).allow_pulse(1., 0, .11, .1, .12, .04));
    assert(!TravelLimit(.1).allow_pulse(1., 0, nan, .1, .12, .04));
    assert(!TravelLimit(.1).allow_pulse(1., -1., .1, .1, .12, .04));
    assert(!Gait::valid_speed(.05, 20));
    assert(!Gait::valid_speed(.31, 20));
    assert(!Gait::valid_speed(.30, 36));
    assert(!Gait::valid_speed(.30, nan));
    assert(Gait::valid_speed(.06, 7));
    // Quantization at the SDK boundary must preserve both caps.
    for (double v : {0., .06, -.15, .3, 7. * std::acos(-1.) / 180., -35. * std::acos(-1.) / 180.}) {
        assert(std::abs(sdk_velocity(v)) <= std::abs(v));
        assert(std::abs(sdk_velocity(v) - v) < 1.e-7);
    }
}
