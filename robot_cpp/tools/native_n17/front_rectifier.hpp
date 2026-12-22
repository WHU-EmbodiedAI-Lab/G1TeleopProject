#pragma once
#include <nlohmann/json.hpp>
#include <algorithm>
#include <array>
#include <cmath>
#include <cstdint>
#include <stdexcept>
#include <string>
#include <vector>

namespace retina {
using Bytes = std::vector<unsigned char>;

// All three USB cameras use the OpenCV fisheye convention. The virtual pinhole camera
// has the same optical center and orientation (R = I). No depth is assumed.
struct FrontRectifier {
    static constexpr int width = 1920, height = 1080;
    enum class View { legacy_square, training_wide };

    FrontRectifier(const nlohmann::json &intrinsics, const nlohmann::json &extrinsics,
                   const std::string &camera = "front", View view = View::legacy_square) {
        const char *error = badExtrinsics;
        try {
            readPose(extrinsics, camera);
            error = badIntrinsics;
            buildMap(intrinsics, view);
        } catch (const nlohmann::json::exception &) {
            throw std::runtime_error(error);
        }
    }

    // Camera center in its parent link (meters).
    std::array<double, 3> origin() const {
        return {pose[0][3], pose[1][3], pose[2][3]};
    }

    // Full-resolution rectified pixel -> unit direction in its parent link.
    std::array<double, 3> ray(double u, double v) const {
        if (!(u >= 0 && u < width && v >= 0 && v < height))
            throw std::runtime_error("invalid_rectified_pixel");
        const double x = (u - projection[0][2]) / projection[0][0];
        const double y = (v - projection[1][2]) / projection[1][1];
        std::array<double, 3> direction{};
        for (int i = 0; i < 3; ++i)
            direction[i] = pose[i][0] * x + pose[i][1] * y + pose[i][2];
        const double norm = std::hypot(direction[0], direction[1], direction[2]);
        for (auto &component : direction)
            component /= norm;
        return direction;
    }

    // Always read the full source. Legacy models use the central square
    // while the three-view checkpoint was trained with full-width images.
    Bytes rectifiedSquare(const Bytes &full) const {
        return remap(full, height * height);
    }
    Bytes trainingView(const Bytes &full) const {
        return remap(full, (width / 3) * (height / 3));
    }

  private:
    Bytes remap(const Bytes &full, size_t pixels) const {
        if (full.size() != width * height * 3 || mapping.size() != pixels)
            throw std::runtime_error("invalid_camera_frame");
        Bytes result(pixels * 3);
        auto *out = result.data();
        for (auto pos : mapping) {
            const int x = std::min(pos.u / 32, width - 2), y = std::min(pos.v / 32, height - 2);
            const int dx = pos.u - x * 32, dy = pos.v - y * 32;
            const auto *a = full.data() + (y * width + x) * 3;
            const auto *b = a + width * 3;
            for (int c = 0; c < 3; ++c) {
                const int top = a[c] * (32 - dx) + a[c + 3] * dx;
                const int bottom = b[c] * (32 - dx) + b[c + 3] * dx;
                *out++ = static_cast<unsigned char>((top * (32 - dy) + bottom * dy + 512) >> 10);
            }
        }
        return result;
    }

    using Json = nlohmann::json;
    template <size_t N> using Matrix = std::array<std::array<double, N>, N>;
    static constexpr auto badIntrinsics = "invalid_camera_intrinsics";
    static constexpr auto badExtrinsics = "invalid_camera_extrinsics";
    Matrix<4> pose{};
    Matrix<3> projection{};
    struct Pixel {
        uint16_t u, v;
    };
    std::vector<Pixel> mapping;

    template <size_t N> static std::array<double, N> row(const Json &values, const char *error) {
        if (!values.is_array() || values.size() != N)
            throw std::runtime_error(error);
        std::array<double, N> result{};
        for (size_t i = 0; i < N; ++i) {
            if (!values[i].is_number() || !std::isfinite(values[i].get<double>()))
                throw std::runtime_error(error);
            result[i] = values[i].get<double>();
        }
        return result;
    }

    template <size_t N> static Matrix<N> matrix(const Json &values, const char *error) {
        if (!values.is_array() || values.size() != N)
            throw std::runtime_error(error);
        Matrix<N> result{};
        for (size_t i = 0; i < N; ++i)
            result[i] = row<N>(values[i], error);
        return result;
    }

    void readPose(const Json &config, const std::string &camera) {
        if (camera != "front" && camera != "left" && camera != "right")
            throw std::runtime_error(badExtrinsics);
        const auto &mount = config.at("mounts").at(camera);
        const auto parent = camera == "front" ? "torso_link" : camera + "_wrist_yaw_link";
        constexpr auto convention = "p_parent_h = T_parent_camera @ [x_camera, y_camera, z_camera, 1]. "
                                    "Column vectors. Matrices stored by row.";
        if (config.at("translation_unit") != "m" || config.at("body_reference") != "torso_link" ||
            (config.contains("convention") && config.at("convention") != convention) ||
            config.at("optical_axes") != Json::array({"right", "down", "forward"}) ||
            mount.at("parent") != parent || mount.at("optical_frame") != camera + "_usb_optical")
            throw std::runtime_error(badExtrinsics);
        pose = matrix<4>(mount.at("T_parent_camera"), badExtrinsics);
        const auto inverse = matrix<4>(mount.at("T_camera_parent"), badExtrinsics);
        constexpr std::array<double, 4> last{0, 0, 0, 1};
        if (pose[3] != last || inverse[3] != last)
            throw std::runtime_error(badExtrinsics);
        // Require a proper rotation and the supplied reverse transformation
        // [R^T | -R^T t]. A reflection can pass an orthogonality test alone.
        auto check = [](double residual) {
            if (!(std::abs(residual) <= 1e-6))
                throw std::runtime_error(badExtrinsics);
        };
        for (int i = 0; i < 3; ++i) {
            double translation = inverse[i][3];
            for (int j = 0; j < 3; ++j) {
                check(inverse[i][j] - pose[j][i]);
                translation += pose[j][i] * pose[j][3];
                double dot = 0;
                for (int k = 0; k < 3; ++k)
                    dot += pose[i][k] * pose[j][k];
                check(dot - (i == j ? 1 : 0));
            }
            check(translation);
            const int j = (i + 1) % 3, k = (i + 2) % 3;
            check(pose[0][j] * pose[1][k] - pose[0][k] * pose[1][j] - pose[2][i]);
        }
    }

    static Matrix<3> cameraMatrix(const Json &config) {
        const auto k = matrix<3>(config.at("K"), badIntrinsics);
        if (!(k[0][0] > 0 && k[1][1] > 0 && k[0][2] >= 0 && k[0][2] < width && k[1][2] >= 0 &&
              k[1][2] < height && k[0][1] == 0 && k[1][0] == 0 && k[2] == std::array<double, 3>{0, 0, 1}))
            throw std::runtime_error(badIntrinsics);
        return k;
    }

    // OpenCV CV_32FC1 maps and INTER_LINEAR use 1/32-pixel interpolation
    // phases. Require the model's entire input to come from actual pixels.
    static uint16_t coordinate(double value, int size) {
        if (!(value >= 0 && value <= size - 1))
            throw std::runtime_error(badIntrinsics);
        return static_cast<uint16_t>(std::lrint(float(value) * 32.f));
    }

    void buildMap(const Json &config, View view) {
        const auto &preview = config.at("rectified_preview");
        if (config.at("distortion_order") != Json::array({"k1", "k2", "k3", "k4"}) ||
            preview.at("model") != "pinhole" || preview.at("image_size") != Json::array({width, height}) ||
            preview.at("D") != Json::array({0, 0, 0, 0, 0}))
            throw std::runtime_error(badIntrinsics);
        const auto k = cameraMatrix(config);
        const auto d = row<4>(config.at("D"), badIntrinsics);
        projection = cameraMatrix(preview);
        const bool wide = view == View::training_wide;
        const int cols = wide ? width / 3 : height, rows = wide ? height / 3 : height;
        mapping.reserve(cols * rows);
        // Map each 640x360 pixel centre directly into the calibrated source.
        // The preview principal point (959.5,539.5) becomes (319.5,179.5).
        for (int v = 0; v < rows; ++v) {
            const int py = wide ? 3 * v + 1 : v;
            const double y = (py - projection[1][2]) / projection[1][1];
            for (int u = 0; u < cols; ++u) {
                const int px = wide ? 3 * u + 1 : u + (width - height) / 2;
                const double x = (px - projection[0][2]) / projection[0][0];
                const double radius = std::sqrt(x * x + y * y);
                const double theta = std::atan(radius);
                const double t2 = theta * theta, t4 = t2 * t2, t6 = t4 * t2, t8 = t4 * t4;
                // A nonmonotonic radial curve would fold the image onto itself.
                if (!(1 + 3 * d[0] * t2 + 5 * d[1] * t4 + 7 * d[2] * t6 + 9 * d[3] * t8 > 0))
                    throw std::runtime_error(badIntrinsics);
                const double distorted = theta * (1 + d[0] * t2 + d[1] * t4 + d[2] * t6 + d[3] * t8);
                const double scale = radius == 0 ? 1 : distorted / radius;
                mapping.push_back({coordinate(k[0][0] * x * scale + k[0][2], width),
                                   coordinate(k[1][1] * y * scale + k[1][2], height)});
            }
        }
        // Positive but degenerate focal lengths can collapse a complete
        // destination axis into a single source pixel after quantization.
        const int midRow = (rows / 2) * cols, midColumn = cols / 2;
        if (mapping[midRow + cols - 1].u - mapping[midRow].u < 32 ||
            mapping[midColumn + (rows - 1) * cols].v - mapping[midColumn].v < 32)
            throw std::runtime_error(badIntrinsics);
    }
};
} // namespace retina
