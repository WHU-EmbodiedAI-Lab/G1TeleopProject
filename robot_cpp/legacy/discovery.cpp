#include "legacy.hpp"
#include <algorithm>
#include <arpa/inet.h>
#include <cerrno>
#include <fcntl.h>
#include <poll.h>
#include <sys/socket.h>
#include <thread>
#include <unistd.h>

namespace g1::legacy {
std::set<Peer> endpoints(const string &lines, const string &interface) {
    std::set<Peer> result;
    for (auto &line : split(lines, '\n')) {
        auto fields = split(line, ';');
        if (fields.size() < 9 || fields[0] != "=" || fields[2] != "IPv4" || fields[4] != "_g1-avp._tcp" ||
            (!interface.empty() && fields[1] != interface))
            continue;
        in_addr addr{};
        auto port = trim(fields[8]);
        if (inet_pton(AF_INET, fields[7].c_str(), &addr) != 1 || !addr.s_addr ||
            IN_MULTICAST(ntohl(addr.s_addr)) || port.empty() || port.size() > 5 ||
            port.find_first_not_of("0123456789") != string::npos)
            continue;
        auto p = std::stoi(port);
        if (p > 0 && p <= 65535)
            result.emplace(fields[7], static_cast<unsigned short>(p));
    }
    return result;
}

bool invite(const Peer &peer, const string &key, unsigned short panel, unsigned short capture) {
    int fd = socket(AF_INET, SOCK_STREAM, 0);
    if (fd < 0)
        return false;
    struct Close {
        int fd;
        ~Close() { close(fd); }
    } closer{fd};
    sockaddr_in addr{};
    addr.sin_family = AF_INET;
    addr.sin_port = htons(peer.second);
    if (inet_pton(AF_INET, peer.first.c_str(), &addr.sin_addr) != 1 || fcntl(fd, F_SETFL, O_NONBLOCK))
        return false;
    auto deadline = mono() + 3000000000;
    auto wait = [&](short events) {
        auto left = (deadline - mono()) / 1000000;
        if (left <= 0)
            return false;
        pollfd p{fd, events, 0};
        return poll(&p, 1, static_cast<int>(left)) > 0;
    };
    if (connect(fd, reinterpret_cast<sockaddr *>(&addr), sizeof addr) && errno != EINPROGRESS)
        return false;
    int error = 0;
    socklen_t len = sizeof error;
    if (!wait(POLLOUT) || getsockopt(fd, SOL_SOCKET, SO_ERROR, &error, &len) || error)
        return false;
    len = sizeof addr;
    char host[INET_ADDRSTRLEN];
    if (getsockname(fd, reinterpret_cast<sockaddr *>(&addr), &len) ||
        !inet_ntop(AF_INET, &addr.sin_addr, host, sizeof host))
        return false;
    auto line = [&](size_t limit) {
        string s;
        char c;
        while (s.size() < limit && wait(POLLIN) && recv(fd, &c, 1, 0) == 1) {
            if (c == '\n')
                return trim(s);
            s += c;
        }
        return string{};
    };
    auto nonce = line(96);
    if (nonce.size() != 32 || nonce.find_first_not_of("0123456789abcdef") != string::npos)
        return false;
    auto message =
        "g1-avp-v1 " + nonce + " " + host + " 8012 " + std::to_string(panel) + " " + std::to_string(capture);
    auto wire = message + " " + sign(key, message) + "\n";
    size_t offset = 0;
    while (offset < wire.size() && wait(POLLOUT)) {
        auto n = send(fd, wire.data() + offset, wire.size() - offset, 0);
        if (n <= 0)
            return false;
        offset += static_cast<size_t>(n);
    }
    return offset == wire.size() && same(line(80), sign(key, "accepted " + message));
}
void discover(const string &key, unsigned short panel, unsigned short capture,
              const std::function<bool()> &quit) {
    auto device = env("G1_DISCOVERY_INTERFACE", "");
    while (!quit()) {
        auto records = run({"avahi-browse", "-rptk", "_g1-avp._tcp"}, 5s);
        for (auto &peer : endpoints(records, device)) {
            if (quit())
                return;
            invite(peer, key, panel, capture);
        }
        for (int i = 0; i < 30 && !quit(); ++i)
            std::this_thread::sleep_for(100ms);
    }
}
} // namespace g1::legacy
