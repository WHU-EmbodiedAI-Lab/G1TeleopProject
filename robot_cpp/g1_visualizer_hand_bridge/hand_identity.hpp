#pragma once

#include <cstdio>
#include <filesystem>
#include <fstream>
#include <string>

// The session recorder reads this sidecar. The bridge already has exclusive
// access to the serial device and has just obtained the identity from the SDK.
inline bool write_hand_identity(const std::filesystem::path& directory, const std::string& side,
                                const std::string& port, unsigned id, unsigned baud,
                                int hardware_type, int sku, const char* serial, const char* firmware) {
    auto single_line = [](const char* value) {
        std::string s(value ? value : "");
        for (char& c : s) if (static_cast<unsigned char>(c) < 32) c = ' ';
        return s;
    };
    const auto path = directory / (side + ".ini");
    const auto tmp = directory / (side + ".ini.tmp");
    std::ofstream output(tmp, std::ios::trunc);
    output << "[hand]\nside=" << side << "\nport=" << port << "\nmodbus_id=" << id
           << "\nbaud=" << baud << "\nhardware_type=" << hardware_type << "\nsku=" << sku
           << "\nserial=" << single_line(serial) << "\nfirmware=" << single_line(firmware) << '\n';
    output.close();
    return output.good() && std::rename(tmp.c_str(), path.c_str()) == 0;
}
