// The engine's own source, so its SDK callbacks can be called without the SDK, a device or a channel.
#include "../src/astation_rtc.cpp"

agora::rtc::IRtcEngine* AGORA_CALL createAgoraRtcEngine() { return nullptr; }
void agora::rtc::IRtcEngine::release(agora::rtc::RtcEngineReleaseCallback) {}

#undef NDEBUG
#include <cassert>

namespace {
struct Heard {
    uint32_t uid;
    int stream;
    std::string data;
};
}

int main() {
    std::vector<Heard> heard;
    AStationRtcCallbacks callbacks{};
    callbacks.on_stream_message = [](uint32_t uid, int stream, const char* data, size_t length, void* ctx) {
        static_cast<std::vector<Heard>*>(ctx)->push_back({uid, stream, std::string(data, length)});
    };
    {
        AStationRtcEngineImpl engine(AStationRtcConfig{}, callbacks, &heard);
        agora::rtc::IRtcEngineEventHandler& sdk = engine;
        const char bytes[] = {'a', '|', '\0', '|', 'b'};
        sdk.onStreamMessage(9001, 3, bytes, sizeof(bytes), 0);
        sdk.onStreamMessage(9001, 3, bytes, 0, 0);
        sdk.onStreamMessage(9001, 3, nullptr, 0, 0);
    }
    assert(heard.size() == 2);
    assert(heard[0].uid == 9001 && heard[0].stream == 3);
    // By its length, not up to the first zero.
    assert(heard[0].data == std::string("a|\0|b", 5));
    assert(heard[1].data.empty());

    // Nobody listens.
    AStationRtcEngineImpl silent(AStationRtcConfig{}, AStationRtcCallbacks{}, nullptr);
    silent.onStreamMessage(1, 1, "x", 1, 0);
    return 0;
}
