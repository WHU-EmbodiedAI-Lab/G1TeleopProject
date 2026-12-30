#include "g1/motion.hpp"

#include <Eigen/Geometry>
#include <libxml/parser.h>
#include <algorithm>
#include <array>
#include <cmath>
#include <deque>
#include <map>
#include <sstream>
#include <stdexcept>
#include <vector>

namespace g1 {
namespace {
using Json = nlohmann::json;
using V = Eigen::Vector3d;
using R = Eigen::Matrix3d;
using Pose = Eigen::Isometry3d;
using Q = Eigen::VectorXd;
using Mat = Eigen::MatrixXd;
using Points = std::array<V, 6>; // wrist followed by five fingertips

void require(bool valid, const std::string &message) {
    if (!valid)
        throw std::invalid_argument(message);
}
Q numbers(const Json &data, int n) {
    require(data.is_array() && data.size() == static_cast<size_t>(n), "unexpected vector size");
    Q values(n);
    for (int i = 0; i < n; ++i) {
        if (!data.at(i).is_number())
            throw std::invalid_argument("nonnumeric vector element");
        values[i] = data.at(i).get<double>();
    }
    require(values.allFinite(), "invalid vector element");
    return values;
}
Json as_json(const Q &vector) {
    require(vector.allFinite(), "nonfinite motion result");
    return std::vector<double>(vector.data(), vector.data() + vector.size());
}

xmlNode *element(xmlNode *parent, const char *name) {
    for (auto *node = parent ? parent->children : nullptr; node; node = node->next)
        if (node->type == XML_ELEMENT_NODE && xmlStrEqual(node->name, BAD_CAST name))
            return node;
    return nullptr;
}
std::string attr(xmlNode *node, const char *key, const std::string &fallback = "") {
    auto *text = node ? xmlGetProp(node, BAD_CAST key) : nullptr;
    if (!text)
        return fallback;
    std::string value(reinterpret_cast<const char *>(text));
    xmlFree(text);
    return value;
}
double scalar(xmlNode *node, const char *key, const std::string &fallback = "") {
    std::istringstream in(attr(node, key, fallback));
    double value = 0;
    std::string tail;
    require((in >> value) && !(in >> tail) && std::isfinite(value), std::string("invalid URDF ") + key);
    return value;
}
V xyz(xmlNode *node, const char *key, const std::string &fallback = "0 0 0") {
    std::istringstream in(attr(node, key, fallback));
    V p;
    std::string tail;
    require((in >> p.x() >> p.y() >> p.z()) && !(in >> tail) && p.allFinite(), "invalid URDF vector");
    return p;
}
Pose origin(xmlNode *link) {
    xmlNode *p = element(link, "origin");
    const V a = xyz(p, "rpy");
    Pose tf = Pose::Identity();
    tf.translation() = xyz(p, "xyz");
    tf.linear() = (Eigen::AngleAxisd(a.z(), V::UnitZ()) * Eigen::AngleAxisd(a.y(), V::UnitY()) *
                   Eigen::AngleAxisd(a.x(), V::UnitX()))
                      .toRotationMatrix();
    return tf;
}

struct Joint {
    int parent = -1, index = -1;
    Pose fixed = Pose::Identity();
    V axis = V::Zero(), com = V::Zero();
    double scale = 1, offset = 0, mass = 0;
};
struct Model {
    std::vector<Joint> joints;
    std::map<std::string, int> links;
    Q lower, upper, effort;
    Model(const std::string &file, const std::string &root, const std::vector<std::string> &axes) {
        // Use only link masses, COMs and joint geometry. No visual meshes, external
        // resources, Python pickle, plug-ins or full-body locomotion model.
        std::unique_ptr<xmlDoc, decltype(&xmlFreeDoc)> doc(
            xmlReadFile(file.c_str(), nullptr,
                        XML_PARSE_NONET | XML_PARSE_NOBLANKS | XML_PARSE_NOERROR | XML_PARSE_NOWARNING),
            xmlFreeDoc);
        require(doc && !doc->intSubset && !doc->extSubset, "cannot load URDF " + file);
        auto *robot = xmlDocGetRootElement(doc.get());
        require(robot && xmlStrEqual(robot->name, BAD_CAST "robot"), "invalid URDF root");
        std::map<std::string, xmlNode *> children, body;
        for (auto *n = robot->children; n; n = n->next) {
            if (n->type != XML_ELEMENT_NODE)
                continue;
            if (xmlStrEqual(n->name, BAD_CAST "link")) {
                auto link = attr(n, "name");
                require(!link.empty() && body.emplace(link, n).second, "duplicate URDF link");
            } else if (xmlStrEqual(n->name, BAD_CAST "joint")) {
                auto link = attr(element(n, "child"), "link");
                require(!link.empty() && children.emplace(link, n).second, "duplicate incoming joint");
            }
        }
        require(body.count(root) && !children.count(root) && body.size() == children.size() + 1,
                "unexpected URDF topology");
        links[root] = 0;
        joints.emplace_back();
        lower = upper = effort = Q::Zero(axes.size());
        while (!children.empty()) {
            const auto before = children.size();
            for (auto it = children.begin(); it != children.end();) {
                auto *node = it->second;
                const auto parent = links.find(attr(element(node, "parent"), "link"));
                if (parent == links.end()) {
                    ++it;
                    continue;
                }
                const std::string link = it->first;
                auto *inertial = element(body.at(link), "inertial");
                Joint joint;
                joint.parent = parent->second;
                joint.fixed = origin(node);
                if (inertial) {
                    joint.mass = scalar(element(inertial, "mass"), "value");
                    joint.com = xyz(element(inertial, "origin"), "xyz");
                    require(joint.mass >= 0, "negative mass");
                }
                auto *mimic = element(node, "mimic");
                const auto name = mimic ? attr(mimic, "joint") : attr(node, "name");
                auto index = std::find(axes.begin(), axes.end(), name);
                // The same reduced G1 model locks all waist, leg and built-in
                // hand joints at zero while retaining their subordinate mass.
                if (index != axes.end()) {
                    require(attr(node, "type") == "revolute", "unsupported active joint");
                    const int k = static_cast<int>(index - axes.begin());
                    joint.index = k;
                    joint.axis = xyz(element(node, "axis"), "xyz", "1 0 0");
                    require(joint.axis.norm() > 1e-9, "invalid joint axis");
                    joint.axis.normalize();
                    if (mimic) {
                        joint.scale = scalar(mimic, "multiplier", "1");
                        joint.offset = scalar(mimic, "offset", "0");
                    } else {
                        auto *limit = element(node, "limit");
                        require(effort[k] == 0, "duplicate active joint");
                        lower[k] = scalar(limit, "lower");
                        upper[k] = scalar(limit, "upper");
                        effort[k] = scalar(limit, "effort");
                        require(lower[k] < upper[k] && effort[k] > 0, "invalid joint limit");
                    }
                } else
                    require(!mimic, "unknown mimic joint");
                links[link] = static_cast<int>(joints.size());
                joints.push_back(joint);
                it = children.erase(it);
            }
            require(children.size() != before, "disconnected URDF");
        }
        require((effort.array() > 0).all(), "required joint missing");
    }
};

// A workspace is local to the caller. In particular gravity() never accesses
// the tracking worker's scratch buffers or filter state.
struct FK {
    const Model &model;
    std::vector<Pose> T;
    std::vector<V> axes;
    explicit FK(const Model &m) : model(m), T(m.joints.size()), axes(m.joints.size()) {
        T[0] = Pose::Identity();
    }
    void update(const Q &q) {
        for (size_t i = 1; i < T.size(); ++i) {
            const auto &joint = model.joints[i];
            T[i] = T[joint.parent] * joint.fixed;
            if (joint.index < 0)
                continue;
            axes[i] = T[i].linear() * (joint.axis * joint.scale);
            T[i].rotate(Eigen::AngleAxisd(joint.scale * q[joint.index] + joint.offset, joint.axis));
        }
    }
    // Accumulate the point and angular Jacobian transpose times a world-frame wrench.
    void backward(Q &gradient, int index, const V &point, const V &force, const V &torque = V::Zero()) const {
        for (int i = index; i > 0; i = model.joints[i].parent) {
            const int j = model.joints[i].index;
            if (j >= 0)
                gradient[j] += axes[i].dot((point - T[i].translation()).cross(force) + torque);
        }
    }
};
Q compensate(const Model &model, const Q &q) {
    FK fk(model);
    fk.update(q);
    Q tau = Q::Zero(q.size());
    for (size_t i = 1; i < model.joints.size(); ++i) {
        const auto &body = model.joints[i];
        if (body.mass > 0)
            fk.backward(tau, static_cast<int>(i), fk.T[i] * body.com, V(0, 0, 9.81 * body.mass));
    }
    require(tau.allFinite() && (tau.cwiseAbs().array() <= model.effort.array()).all(),
            "invalid gravity effort");
    return tau;
}

// Box-constrained inverse BFGS with an Armijo search. Limited to the 14-arm
// and 6-finger objectives below. Never return a partial, non-finite iterate.
template <class Objective>
Q minimize(const Model &m, Q x, double scale, double tolerance, Objective objective) {
    const auto n = x.size();
    x = x.cwiseMax(m.lower).cwiseMin(m.upper);
    Mat H = Mat::Identity(n, n) * scale;
    Q g(n), next(n), d(n), trial(n);
    double cost = objective(x, g);
    for (int step = 0; step < 96; ++step) {
        require(std::isfinite(cost) && g.allFinite(), "invalid IK cost");
        Q projected = g;
        for (int i = 0; i < n; ++i)
            if ((x[i] <= m.lower[i] && g[i] > 0) || (x[i] >= m.upper[i] && g[i] < 0))
                projected[i] = 0;
        if (projected.cwiseAbs().maxCoeff() < tolerance)
            return x;
        d.noalias() = -H * projected;
        for (int i = 0; i < n; ++i)
            if ((x[i] <= m.lower[i] && d[i] < 0) || (x[i] >= m.upper[i] && d[i] > 0) || projected[i] != g[i])
                d[i] = 0;
        bool accepted = false;
        double candidate = 0;
        for (int retry = 0; retry < 2 && !accepted; ++retry) {
            if (retry) {
                H = Mat::Identity(n, n) * scale;
                d = -scale * projected;
            }
            for (double a = 1; a >= 1e-7; a *= 0.5) {
                trial = (x + a * d).cwiseMax(m.lower).cwiseMin(m.upper);
                const double descent = g.dot(trial - x);
                if (descent >= 0)
                    continue;
                candidate = objective(trial, next);
                if (std::isfinite(candidate) && candidate <= cost + 1e-4 * descent) {
                    accepted = true;
                    break;
                }
            }
        }
        if (!accepted)
            throw std::runtime_error("IK line search failed");
        const Q s = trial - x, y = next - g;
        const double sy = s.dot(y);
        if (sy > 1e-13) {
            const Q Hy = H * y;
            H.noalias() += ((sy + y.dot(Hy)) / (sy * sy)) * (s * s.transpose()) -
                           (Hy * s.transpose() + s * Hy.transpose()) / sy;
        }
        x = trial;
        g = next;
        cost = candidate;
    }
    throw std::runtime_error("IK iteration limit");
}

const std::array<std::string, 2> sides{"left", "right"};
std::vector<std::string> arm_names() {
    std::vector<std::string> names;
    for (const auto &side : sides)
        for (const auto *joint : {"shoulder_pitch", "shoulder_roll", "shoulder_yaw", "elbow", "wrist_roll",
                                  "wrist_pitch", "wrist_yaw"})
            names.push_back(side + "_" + joint + "_joint");
    return names;
}
std::vector<std::string> hand_names(const std::string &side) {
    std::vector<std::string> names;
    for (const auto *joint : {"thumb_metacarpal", "thumb_proximal", "index_proximal", "middle_proximal",
                              "ring_proximal", "pinky_proximal"})
        names.push_back(side + "_" + joint + "_joint");
    return names;
}

Pose matrix(const Q &values) {
    Pose p;
    p.matrix() = Eigen::Map<const Eigen::Matrix4d>(values.data());
    require((p.matrix().row(3) - Eigen::RowVector4d(0, 0, 0, 1)).cwiseAbs().maxCoeff() <= .001 &&
                (p.linear().transpose() * p.linear() - R::Identity()).cwiseAbs().maxCoeff() < .005 &&
                std::abs(p.linear().determinant() - 1) < .005,
            "invalid OpenXR transform");
    return p;
}
struct HandGeometry {
    Pose wrist;
    Points offsets;
};
HandGeometry hand_geometry(const Json &values, bool left) {
    const auto points = numbers(values, 400);
    HandGeometry hand;
    hand.wrist = matrix(points);
    // A native ARKit wrist is a valid rotation but has the wrong axes for
    // both arm IK and DexPilot. Check the palm, independent of finger curl.
    const V forward = points.segment<3>(16 * 11 + 12) - hand.wrist.translation();
    const V radial = points.segment<3>(16 * 6 + 12) - points.segment<3>(16 * 21 + 12);
    const auto &rotation = hand.wrist.linear();
    require(forward.norm() >= .03 && forward.norm() <= .18 &&
                -rotation.col(2).dot(forward) > .5 * forward.norm() &&
                radial.norm() >= .015 && radial.norm() <= .13 &&
                (left ? 1 : -1) * rotation.col(0).dot(radial) > .5 * radial.norm(),
            "inconsistent OpenXR wrist axes");
    constexpr std::array<int, 6> selected{0, 4, 9, 14, 19, 24};
    bool distinct = false;
    for (size_t j = 0; j < selected.size(); ++j) {
        hand.offsets[j] = points.segment<3>(16 * selected[j] + 12) - hand.wrist.translation();
        if (j == 0)
            continue;
        const double length = hand.offsets[j].norm();
        require(length >= .015 && length <= .30, "invalid fingertip");
        distinct |= (hand.offsets[j] - hand.offsets[1]).norm() >= .001;
    }
    require(distinct, "collapsed fingertips");
    return hand;
}
Pose camera_pose(const Json &head) { return matrix(numbers(head.at("value").at("camera").at("matrix"), 16)); }
struct Tracking {
    std::array<Pose, 2> target;
    std::array<Points, 2> fingers;
};
Tracking transform(const Json &head, const Json &hands) {
    require(head.at("etype") == "CAMERA_MOVE" && hands.at("etype") == "HAND_MOVE", "wrong XR event");
    const auto camera = camera_pose(head);
    R basis, hand_axes;
    basis << 0, 0, -1, -1, 0, 0, 0, 1, 0;
    hand_axes << 0, 0, 1, -1, 0, 0, 0, -1, 0;
    V forward = (basis * camera.linear() * basis.transpose()).col(0);
    forward.z() = 0;
    R yaw = R::Identity();
    if (forward.norm() > 1e-6) {
        yaw.col(0) = forward.normalized();
        yaw.col(1) = V::UnitZ().cross(yaw.col(0));
    }
    Tracking result;
    for (int k = 0; k < 2; ++k) {
        const auto hand = hand_geometry(hands.at("value").at(sides[k]), k == 0);
        const auto &wrist = hand.wrist;
        const R world = basis * wrist.linear() * basis.transpose();
        const R align = Eigen::AngleAxisd((k ? -1 : 1) * std::acos(-1.0) / 2, V::UnitX()).toRotationMatrix();
        Pose &target = result.target[k];
        target = Pose::Identity();
        target.linear() = yaw.transpose() * world * align;
        target.translation() =
            yaw.transpose() * basis * (wrist.translation() - camera.translation()) + V(.15, 0, .45);
        const R local = hand_axes * world.transpose() * basis;
        for (size_t j = 0; j < hand.offsets.size(); ++j)
            result.fingers[k][j] = local * hand.offsets[j];
    }
    return result;
}

Q arm_solution(const Model &model, const Q &measured, const std::array<Pose, 2> &targets) {
    FK fk(model);
    const int end[2] = {model.links.at("left_wrist_yaw_link"), model.links.at("right_wrist_yaw_link")};
    return minimize(model, measured, .04, 5e-5, [&](const Q &q, Q &grad) {
        fk.update(q);
        double cost = .02 * q.squaredNorm() + .10 * (q - measured).squaredNorm();
        grad = .04 * q + .20 * (q - measured);
        for (int k = 0; k < 2; ++k) {
            const Pose &link = fk.T[end[k]];
            const V point = link * V(.05, 0, 0);
            const V error = point - targets[k].translation();
            Eigen::AngleAxisd delta(link.linear() * targets[k].linear().transpose());
            const V rotation = delta.axis() * delta.angle();
            cost += 50 * error.squaredNorm() + rotation.squaredNorm();
            fk.backward(grad, end[k], point, 100 * error, 2 * rotation);
        }
        return cost;
    });
}

struct HandMemory {
    Q previous, filtered;
    std::array<bool, 4> projected{};
};
struct Pair {
    int from, to;
    double weight;
    V target;
};
Q hand_solution(const Model &hand, const std::string &side, const Points &user, HandMemory &state) {
    // DexPilot: first the 10 fingertip differences, then the 5 wrist rays.
    std::array<Pair, 15> pairs;
    size_t index = 0;
    for (int to = 1; to < 5; ++to)
        for (int from = to + 1; from <= 5; ++from) {
            const V delta = user[to] - user[from];
            const double norm = delta.norm();
            bool project;
            if (to == 1) {
                bool &was = state.projected[from - 2];
                if (norm < .03)
                    was = true;
                if (norm > .05)
                    was = false;
                project = was;
            } else
                project = state.projected[to - 2] && state.projected[from - 2] && norm <= .03;
            const double length = to == 1 ? .0001 : .03;
            const double weight = project ? (to == 1 ? 200 : 400) : 1;
            pairs[index++] = {from, to, weight, project ? V(delta * (length / (norm + 1e-6))) : delta};
        }
    for (int to = 1; to <= 5; ++to)
        pairs[index++] = {0, to, 15, user[to] - user[0]};
    int tips[6] = {0};
    const std::array<std::string, 5> names = {"thumb", "index", "middle", "ring", "pinky"};
    for (int i = 0; i < 5; ++i)
        tips[i + 1] = hand.links.at(side + "_" + names[i] + "_tip");
    if (state.previous.size() == 0)
        state.previous = .5 * (hand.lower + hand.upper);
    FK fk(hand);
    Q result = minimize(hand, state.previous, 2.0, 1e-5, [&](const Q &q, Q &g) {
        fk.update(q);
        Points forces;
        for (auto &f : forces)
            f.setZero();
        double cost = .004 * (q - state.previous).squaredNorm();
        g = .008 * (q - state.previous);
        for (const auto &pair : pairs) {
            const V e = fk.T[tips[pair.to]].translation() - fk.T[tips[pair.from]].translation() - pair.target;
            const double norm = e.norm(), w = pair.weight / 15.0;
            cost += w * (norm < .03 ? norm * norm / .06 : norm - .015);
            const V d = e * (w / std::max(norm, .03));
            forces[pair.to] += d;
            forces[pair.from] -= d;
        }
        for (int j = 1; j <= 5; ++j)
            fk.backward(g, tips[j], fk.T[tips[j]].translation(), forces[j]);
        return cost;
    });
    state.previous = result;
    if (state.filtered.size() == 0)
        state.filtered = result;
    else
        state.filtered = .5 * (state.filtered + result);
    Q output = state.filtered;
    for (int j = 0; j < 6; ++j) {
        const double range = (j == 0 ? 1.52 : j == 1 ? 1.05 : 1.47);
        output[j] = std::clamp(output[j] / range, 0.0, 1.0);
    }
    return output;
}
struct Filters {
    std::array<HandMemory, 2> hands;
    std::deque<Q> recent;
    Q filter(const Q &q) {
        if (recent.empty() || (recent.back().array() != q.array()).any()) {
            if (recent.size() == 4)
                recent.pop_front();
            recent.push_back(q);
        }
        if (recent.size() < 4)
            return q;
        Q result = .1 * recent[0] + .2 * recent[1] + .3 * recent[2] + .4 * recent[3];
        require(result.allFinite(), "nonfinite filtered arm pose");
        // A convex average cannot leave the input interval. On ARM64 a fused
        // multiply-add can overshoot a saturated wrist by one ULP.
        for (Eigen::Index i = 0; i < result.size(); ++i) {
            const auto [lo, hi] = std::minmax({recent[0][i], recent[1][i], recent[2][i], recent[3][i]});
            result[i] = std::clamp(result[i], lo, hi);
        }
        return result;
    }
};
} // namespace

struct Motion::Impl {
    Model body;
    std::array<Model, 2> hands;
    Filters filters;
    explicit Impl(const std::string &path)
        : body(path + "/g1/g1_body29_hand14.urdf", "pelvis", arm_names()),
          hands{Model(path + "/brainco_hand/brainco_left.urdf", "base_link", hand_names("left")),
                Model(path + "/brainco_hand/brainco_right.urdf", "base_link", hand_names("right"))} {}
};
Motion::Motion(const std::string &assets) : impl_(std::make_unique<Impl>(assets)) {}
Motion::~Motion() = default;
void Motion::reset() { impl_->filters = Filters{}; }
bool Motion::valid_event(const Json &event) {
    try {
        const auto &type = event.at("etype");
        if (type == "CAMERA_MOVE") {
            camera_pose(event);
        } else if (type == "HAND_MOVE") {
            for (size_t k = 0; k < sides.size(); ++k)
                hand_geometry(event.at("value").at(sides[k]), k == 0);
        } else {
            return false;
        }
        return true;
    } catch (const std::invalid_argument &) {
        return false;
    } catch (const Json::exception &) {
        return false;
    }
}
Json Motion::gravity(const Json &q) const { return as_json(compensate(impl_->body, numbers(q, 14))); }
Json Motion::solve(const Json &head, const Json &hands, const Json &q, const Json &dq) {
    const auto xr = transform(head, hands);
    const auto measured = numbers(q, 14);
    (void)numbers(dq, 14); // the reference uses static (zero-velocity) compensation
    // A failed second hand must not advance the other filters.
    auto next = impl_->filters;
    const Q target = next.filter(arm_solution(impl_->body, measured, xr.target));
    Json result = {{"q", as_json(target)}, {"effort", as_json(compensate(impl_->body, target))}};
    for (int i = 0; i < 2; ++i)
        result["hand_" + sides[i]] =
            as_json(hand_solution(impl_->hands[i], sides[i], xr.fingers[i], next.hands[i]));
    impl_->filters = std::move(next);
    return result;
}
} // namespace g1
