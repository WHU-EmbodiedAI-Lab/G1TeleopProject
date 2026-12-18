#pragma once
#include <stdexcept>
#include <string_view>
#include <utility>

namespace g1 {
// Dimensions only. Entropy-coded data is left intact for the downstream decoder.
inline std::pair<int, int> jpeg_size(std::string_view bytes) {
    auto u8 = [&](std::size_t i) { return static_cast<unsigned char>(bytes[i]); };
    auto u16 = [&](std::size_t i) { return (int(u8(i)) << 8) | u8(i + 1); };
    if (bytes.size() < 4 || u16(0) != 0xffd8)
        throw std::invalid_argument("not_jpeg");
    std::size_t pos = 2;
    while (pos < bytes.size() && u8(pos) == 0xff) {
        while (pos < bytes.size() && u8(pos) == 0xff)
            ++pos;
        if (pos + 3 > bytes.size())
            break;
        const auto code = u8(pos++);
        if (code == 0xda || code == 0xd9)
            break;
        if (code == 1 || (code >= 0xd0 && code <= 0xd7))
            continue;
        const auto length = static_cast<std::size_t>(u16(pos));
        if (length < 2 || length > bytes.size() - pos)
            break;
        if (code >= 0xc0 && code <= 0xcf && code != 0xc4 && code != 0xc8 && code != 0xcc) {
            if (length < 11 || !u16(pos + 5) || !u16(pos + 3))
                break;
            return {u16(pos + 5), u16(pos + 3)};
        }
        pos += length;
    }
    throw std::invalid_argument("missing_jpeg_dimensions");
}
} // namespace g1
