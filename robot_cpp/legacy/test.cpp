// No real camera, hardware topic, paired peer or user credential is accessed.
#include "legacy.hpp"
#include <arpa/inet.h>
#include <fstream>
#include <future>
#include <iostream>
#include <sys/socket.h>
#include <thread>
#include <unistd.h>
#include <zmq.h>

namespace {
using namespace g1::legacy;
#define CHECK(v)                                                                                             \
    do {                                                                                                     \
        if (!(v))                                                                                            \
            throw std::runtime_error("legacy test failed at " + std::to_string(__LINE__));                   \
    } while (false)
struct Tmp {
    fs::path root;
    Tmp() {
        char path[] = "/tmp/g1-legacy-XXXXXX";
        CHECK(mkdtemp(path));
        root = fs::canonical(path);
    }
    ~Tmp() { fs::remove_all(root); }
};
Json muted(const Tmp &tmp) {
    Json c = {{"hand_identity_dir", (tmp.root / "fake").string()}, {"read_hardware", false}};
    for (const string stream : {"body", "left_hand", "right_hand", "rgb", "depth", "lidar"})
        c[stream] = {{"enabled", false}};
    return c;
}
template <class F> void failure(int code, F fn) {
    try {
        fn();
    } catch (const Error &e) {
        CHECK(e.status == code);
        return;
    }
    throw std::runtime_error("expected legacy request failure");
}

void sessions() {
    Tmp tmp;
    auto base = (tmp.root / "records").string();
    Json cfg = {{"state_dir", (tmp.root / "state").string()},
                {"default_root", base},
                {"allowed_roots", {base}},
                {"min_free_bytes", 0},
                {"sensors", muted(tmp)}};
    const string id = "12345678-1111-2222-aaaa-aaaaaaaaaaaa";
    const string path = "/v1/sessions/" + id;
    Json request = {{"id", id}, {"name", "抓取 01"}, {"root", base + "/桌面"}, {"metadata", {{"clock", 1}}}};
    auto service = capture(cfg);
    failure(409, [&] { capture(cfg); });
    auto call = [&](const string &op, const string &target, const string &body = "") {
        return Json::parse(service->dispatch({op, target, body, true}).body);
    };
    auto start = [&](const Json &req) { return call("POST", "/v1/sessions", req.dump()); };
    CHECK(call("GET", "/v1/time")["unix_ns"] > 1000000000000000000LL);
    CHECK(call("GET", "/v1/status")["active"].is_null());
    auto wrong = request;
    wrong["root"] = tmp.root.string();
    failure(403, [&] { start(wrong); });
    fs::create_directory(base);
    fs::create_directory_symlink(tmp.root, base + "/escape");
    wrong["root"] = base + "/escape";
    failure(403, [&] { start(wrong); });
    wrong = request;
    wrong["name"] = "../invalid";
    failure(400, [&] { start(wrong); });
    Json first = start(request);
    CHECK(first["state"] == "recording" && first["sensors"]["streams"].size() == 6);
    CHECK(start(request)["path"] == first["path"]);
    wrong = request;
    wrong["id"] = string(32, 'b');
    failure(409, [&] { start(wrong); });
    CHECK(call("GET", "/v1/status")["active"]["id"] == id);
    CHECK(call("POST", path + "/heartbeat", "{}")["last_heartbeat_unix_ns"] >=
          first["last_heartbeat_unix_ns"]);
    service->checkpoint();
    const string file = path + "/files/hands.bin?offset=";
    CHECK(call("PUT", file + "0", "abcd")["size"] == 4);
    CHECK(call("PUT", file + "0", "abcd")["size"] == 4);
    CHECK(call("PUT", file + "2", "cdef")["size"] == 6);
    failure(409, [&] { call("PUT", file + "1", "oops"); });
    failure(409, [&] { call("PUT", file + "9", "x"); });
    failure(400, [&] { call("PUT", path + "/files/..%2Fx?offset=0", "x"); });
    CHECK(call("GET", path)["uploads"]["hands.bin"] == 6);
    failure(409, [&] { call("POST", path + "/finish", R"({"files":{}})"); });
    CHECK(call("POST", path + "/stop")["state"] == "uploading");
    CHECK(call("POST", path + "/stop", "{}")["state"] == "uploading");
    service.reset();
    service = capture(cfg);
    Json done = {{"files", {{"hands.bin", {{"size", 6}, {"sha256", string(64, '0')}}}}},
                 {"metadata", {{"capture_complete", true}}}};
    failure(409, [&] { call("POST", path + "/finish", done.dump()); });
    done["files"]["hands.bin"]["sha256"] = "bef57ec7f53a6d40beb640a780a639c83bc29ac8a9816f1fc6c5c6dcd93c4721";
    Json finish = call("POST", path + "/finish", done.dump());
    CHECK(finish["state"] == "finished" && finish["completeness"] == "partial");
    CHECK(call("POST", path + "/finish", done.dump())["finished_unix_ns"] == finish["finished_unix_ns"]);
    failure(409, [&] { call("PUT", file + "6", "x"); });
    fs::path actual = first["path"].get<string>();
    CHECK(readFile(actual / "vision_pro" / "hands.bin") == "abcdef");
    auto interrupted = start(wrong);
    service.reset();
    auto manifest = fs::path(interrupted["path"].get<string>()) / "manifest.json";
    std::ofstream(manifest) << interrupted.dump();
    service = capture(cfg);
    auto recovered = call("GET", "/v1/sessions/" + string(32, 'b'));
    CHECK(recovered["state"] == "uploading" && !recovered["issues"].empty());
}

void discovery() {
    string result = "=;br0;IPv4;capture;_g1-avp._tcp;local;vision.local;127.0.0.1;7654;\n";
    CHECK(endpoints(result + result, "br0").size() == 1);
    CHECK(endpoints(result, "wlan0").empty());
    const string key = "test-pairing-token", nonce = "0123456789abcdef0123456789abcdef";
    const string message = "g1-avp-v1 " + nonce + " 127.0.0.1 8012 8090 8091";
    CHECK(sign(key, message) == "fe74fd29a2503a2b8554c16d9e269b84afd711526c425d4d61a5a69eac8ba968");
    int listener = socket(AF_INET, SOCK_STREAM, 0);
    sockaddr_in addr{};
    addr.sin_family = AF_INET;
    addr.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
    socklen_t len = sizeof addr;
    CHECK(listener >= 0 && !bind(listener, reinterpret_cast<sockaddr *>(&addr), len) && !listen(listener, 1));
    CHECK(!getsockname(listener, reinterpret_cast<sockaddr *>(&addr), &len));
    auto answer = std::async(std::launch::async, [&] {
        int fd = accept(listener, nullptr, nullptr);
        CHECK(fd >= 0);
        timeval timeout{3, 0};
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, sizeof timeout);
        auto challenge = nonce + "\n";
        CHECK(write(fd, challenge.data(), challenge.size()) == ssize_t(challenge.size()));
        string request;
        char c;
        while (read(fd, &c, 1) == 1 && c != '\n')
            request += c;
        auto reply = sign(key, "accepted " + message) + "\n";
        CHECK(write(fd, reply.data(), reply.size()) == ssize_t(reply.size()));
        close(fd);
        return request;
    });
    CHECK(invite({"127.0.0.1", ntohs(addr.sin_port)}, key, 8090, 8091));
    CHECK(answer.get() == message + " " + sign(key, message));
    close(listener);
}
void camera() {
    const string jpeg = "\xff\xd8tiny\xff\xd9";
    const string meta = R"({"width":1,"height":1,"scale":0.001,"points":1,"rgb_bytes":8,"seq":5})";
    auto packet = "G1D2" + string(1, static_cast<char>(meta.size())) + string(3, '\0') + meta + "AB" +
                  string(12, 'x') + jpeg;
    auto frame = cameraFrame("depth", packet);
    CHECK(frame.first["depth_bytes"] == 2 && frame.first["paired_rgb_bytes"] == jpeg.size());
    CHECK(frame.second == "AB" + jpeg);
    failure(400, [&] { cameraFrame("depth", packet.substr(0, packet.size() - 1)); });
    failure(400, [&] { cameraFrame("rgb", "bad"); });
    Tmp tmp;
    auto ctx = zmq_ctx_new();
    auto pub = zmq_socket(ctx, ZMQ_PUB);
    string addr = "ipc://" + (tmp.root / "pub").string();
    CHECK(!zmq_bind(pub, addr.c_str()));
    auto cfg = muted(tmp);
    cfg["rgb"] = {{"enabled", true}, {"endpoint", addr}};
    auto recorder = sensors(tmp.root, cfg);
    for (int i = 0; i < 100; ++i) {
        zmq_send(pub, jpeg.data(), jpeg.size(), 0);
        std::this_thread::sleep_for(10ms);
        if (recorder->status()["streams"]["rgb"]["samples"] > 0)
            break;
    }
    auto result = recorder->stop();
    zmq_close(pub);
    zmq_ctx_term(ctx);
    CHECK(result["streams"]["rgb"]["state"] == "complete");
    CHECK(readFile(tmp.root / "rgb" / "frames.bin").substr(0, jpeg.size()) == jpeg);
    auto row = Json::parse(split(readFile(tmp.root / "rgb" / "index.jsonl"), '\n').at(0));
    CHECK(row["length"] == jpeg.size() && row["offset"] == 0 && row["robot_unix_ns"].is_number_integer());
    auto testPanel =
        panel({{"ipc_hb", "ipc://" + (tmp.root / "heartbeat").string()}, {"episode_dir", tmp.root.string()}});
    CHECK(testPanel->dispatch({"GET", "/", {}, false}).body.find("G1 遥操控制台") != string::npos);
    CHECK(testPanel->dispatch({"GET", "/cmd?c=bad", {}, false}).code == 400);
    CHECK(Json::parse(testPanel->dispatch({"GET", "/state", {}, false}).body)["episodes"] == 0);
}
} // namespace
int main() {
    try {
        sessions();
        discovery();
        camera();
        std::cout << "Legacy session, SHA-256, HMAC, depth and local ZeroMQ recording passed\n";
    } catch (const std::exception &e) {
        std::cerr << e.what() << '\n';
        return 1;
    }
}
