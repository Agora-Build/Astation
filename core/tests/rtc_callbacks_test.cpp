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

    struct People { std::vector<std::vector<uint32_t>> speaking; std::vector<std::pair<uint32_t, int>> pictures; } people;
    callbacks.on_speaking = [](const uint32_t* uids, int count, void* ctx) { static_cast<People*>(ctx)->speaking.emplace_back(uids, uids + count); };
    callbacks.on_user_picture = [](uint32_t uid, int is_on, void* ctx) { static_cast<People*>(ctx)->pictures.emplace_back(uid, is_on); };
    {
        AStationRtcEngineImpl engine(AStationRtcConfig{}, callbacks, &people);
        agora::rtc::IRtcEngineEventHandler& sdk = engine;
        agora::rtc::AudioVolumeInfo volumes[3];
        volumes[0].volume = 200;
        sdk.onAudioVolumeIndication(volumes, 1, 200);  // this user's own
        volumes[0].uid = 1301;
        volumes[1].uid = 1302;
        volumes[1].volume = 5;
        volumes[2].uid = 1303;
        volumes[2].volume = 90;
        sdk.onAudioVolumeIndication(volumes, 3, 295);
        sdk.onAudioVolumeIndication(nullptr, 0, 0);
        const auto reason = agora::rtc::REMOTE_VIDEO_STATE_REASON_INTERNAL;
        for (auto state : {agora::rtc::REMOTE_VIDEO_STATE_STARTING, agora::rtc::REMOTE_VIDEO_STATE_DECODING, agora::rtc::REMOTE_VIDEO_STATE_FROZEN, agora::rtc::REMOTE_VIDEO_STATE_STOPPED}) {
            sdk.onRemoteVideoStateChanged(1201, state, reason, 0);
        }
        auto* c = reinterpret_cast<AStationRtcEngine*>(&engine);
        const uint32_t uids[] = {1201};
        assert(astation_rtc_hear_only(c, uids, 1) < 0 && astation_rtc_hear_only(nullptr, uids, 1) < 0);
        assert(astation_rtc_see_only(c, uids, 1) < 0 && astation_rtc_report_speaking(c) < 0 && astation_rtc_show_user(c, 1201, nullptr) < 0);  // no SDK here
        assert(astation_rtc_see_only(nullptr, uids, 1) < 0 && astation_rtc_report_speaking(nullptr) < 0 && astation_rtc_show_user(nullptr, 1201, nullptr) < 0);
    }
    assert((people.speaking == std::vector<std::vector<uint32_t>>{{1301, 1303}, {}}));
    assert((people.pictures == std::vector<std::pair<uint32_t, int>>{{1201, 1}, {1201, 0}}));

    assert(heard.size() == 2);
    assert(heard[0].uid == 9001 && heard[0].stream == 3);
    // By its length, not up to the first zero.
    assert(heard[0].data == std::string("a|\0|b", 5));
    assert(heard[1].data.empty());

    // Nobody listens.
    AStationRtcEngineImpl silent(AStationRtcConfig{}, AStationRtcCallbacks{}, nullptr);
    silent.onStreamMessage(1, 1, "x", 1, 0);
    silent.onAudioVolumeIndication(nullptr, 0, 0);
    silent.onRemoteVideoStateChanged(1, agora::rtc::REMOTE_VIDEO_STATE_DECODING, agora::rtc::REMOTE_VIDEO_STATE_REASON_INTERNAL, 0);
    return 0;
}
