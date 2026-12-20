/**
 * @file tests/unit/test_video.cpp
 * @brief Test src/video.*.
 */
// test includes
#include "../tests_common.h"

// standard includes
#include <algorithm>
#include <array>
#include <functional>
#include <limits>
#include <optional>
#include <string>
#include <tuple>
#include <utility>
#include <vector>

// lib includes
#include <display_device/types.h>

// ffmpeg includes
extern "C" {
#include <libavutil/frame.h>
#include <libavutil/pixfmt.h>
}

// local includes
#include <src/config.h>
#include <src/manual_video_settings.h>
#include <src/nvenc/nvenc_config.h>
#include <src/rtsp.h>
#include <src/video.h>

using namespace std::literals;

TEST(ManualVideoSettings, KeepsOldSettingsUntilReplacementSucceeds) {
  const video::video_settings_t original {1920, 1080, 60, 12000};
  const video::video_settings_t requested {1280, 720, 30, 8500};
  video::manual_video_settings_t state {original};
  EXPECT_TRUE(state.request(requested));
  EXPECT_FALSE(state.request(original));
  EXPECT_EQ(state.snapshot().current, original);
  EXPECT_EQ(state.pending(), requested);
  state.finish(false);
  EXPECT_EQ(state.snapshot().current, original);
  EXPECT_EQ(state.snapshot().status, "rejected");
  EXPECT_TRUE(state.request(requested));
  state.finish(true);
  EXPECT_EQ(state.snapshot().current, requested);
  EXPECT_EQ(state.snapshot().status, "applied");
}

/**
 * @brief Packet replacement rules retain the original non-owning byte views.
 */
TEST(VideoPacketReplacementTest, CopiesViewsWithoutCopyingTheirBackingBytes) {
  std::string original = "__old__";
  std::string replacement = "__new__";
  const video::packet_raw_t::replace_t rule {std::string_view(original).substr(2, 3), std::string_view(replacement).substr(2, 3)};
  EXPECT_EQ(rule.old, "old");
  EXPECT_EQ(rule._new, "new");
  EXPECT_EQ(rule.old.data(), original.data() + 2);
  EXPECT_EQ(rule._new.data(), replacement.data() + 2);
  original[2] = 'O';
  replacement[2] = 'N';
  EXPECT_EQ(rule.old, "Old");
  EXPECT_EQ(rule._new, "New");
}

TEST(VideoEncoderProbingTest, AllowsProbingWhenNoDevicesAreEnumerated) {
  EXPECT_TRUE(video::allow_encoder_probing({}));
}

TEST(VideoEncoderProbingTest, AllowsProbingWithAnActiveDevice) {
  std::vector<display_device::EnumeratedDevice> devices(2);
  devices[1].m_info = display_device::EnumeratedDevice::Info {};
  EXPECT_TRUE(video::allow_encoder_probing(devices));
}

TEST(VideoEncoderProbingTest, InactiveDevicesBlockProbingOnlyOnWindows) {
  // A sleeping display enumerates without additional info, i.e. as inactive.
  const std::vector<display_device::EnumeratedDevice> devices(2);
#ifdef _WIN32
  EXPECT_FALSE(video::allow_encoder_probing(devices));
#else
  EXPECT_TRUE(video::allow_encoder_probing(devices));
#endif
}

TEST(VideoFormatMappingTest, MapsSupportedHardwareDevicesAndRejectsUnsupportedOnes) {
  using enum platf::mem_type_e;
  const std::array cases {
    std::pair {AV_HWDEVICE_TYPE_D3D11VA, dxgi},
    std::pair {AV_HWDEVICE_TYPE_VAAPI, vaapi},
    std::pair {AV_HWDEVICE_TYPE_CUDA, cuda},
    std::pair {AV_HWDEVICE_TYPE_NONE, system},
#ifdef SUNSHINE_BUILD_VULKAN
    std::pair {AV_HWDEVICE_TYPE_VULKAN, vulkan},
#else
    std::pair {AV_HWDEVICE_TYPE_VULKAN, unknown},
#endif
    std::pair {AV_HWDEVICE_TYPE_DXVA2, unknown},
    std::pair {AV_HWDEVICE_TYPE_VIDEOTOOLBOX, unknown},
  };

  for (const auto &[format, expected] : cases) {
    EXPECT_EQ(video::map_base_dev_type(format), expected) << format;
  }
}

TEST(VideoFormatMappingTest, MapsSupportedPixelFormatsAndRejectsUnsupportedOnes) {
  using enum platf::pix_fmt_e;
  const std::array cases {
    std::pair {AV_PIX_FMT_VUYX, ayuv},
    std::pair {AV_PIX_FMT_XV30, y410},
    std::pair {AV_PIX_FMT_YUV420P10, yuv420p10},
    std::pair {AV_PIX_FMT_YUV420P, yuv420p},
    std::pair {AV_PIX_FMT_NV12, nv12},
    std::pair {AV_PIX_FMT_P010, p010},
    std::pair {AV_PIX_FMT_YUV444P, yuv444p},
    std::pair {AV_PIX_FMT_YUV444P16, yuv444p16},
    std::pair {AV_PIX_FMT_NONE, unknown},
    std::pair {AV_PIX_FMT_RGB24, unknown},
  };

  for (const auto &[format, expected] : cases) {
    EXPECT_EQ(video::map_pix_fmt(format), expected) << format;
  }
}

struct EncoderTest: PlatformTestSuite, testing::WithParamInterface<video::encoder_t *> {
  void SetUp() override {
    BaseTest::SetUp();
    auto &encoder = *GetParam();
    if (!video::validate_encoder(encoder, false)) {
      // Encoder failed validation,
      // if it's software - fail, otherwise skip
      if (encoder.name == "software") {
        FAIL() << "Software encoder not available";
      } else {
        GTEST_SKIP() << "Encoder not available";
      }
    }
  }
};

/**
 * @brief Available encoder backends for this platform.
 */
const auto encoder_variants = std::to_array<video::encoder_t *>({
#if !defined(__APPLE__)
  &video::nvenc,
#endif
#ifdef _WIN32
  &video::amdvce,
  &video::quicksync,
#endif
#if defined(__linux__) || defined(__FreeBSD__)
  &video::vaapi,
#endif
#ifdef __APPLE__
  &video::videotoolbox,
#endif
  &video::software
});

INSTANTIATE_TEST_SUITE_P(
  EncoderVariants,
  EncoderTest,
  testing::ValuesIn(encoder_variants),
  [](const auto &info) {
    return std::string(info.param->name);
  }
);

#if !defined(_WIN32) && !defined(__APPLE__)
TEST(NvencAvcodecOptionsTest, UsesVersionStablePresetAndSpatialAqNames) {
  const std::array codecs {
    &video::nvenc.av1,
    &video::nvenc.hevc,
    &video::nvenc.h264,
  };

  for (const auto *codec : codecs) {
    const auto preset = std::ranges::find(codec->common_options, "preset"sv, &video::encoder_t::option_t::name);
    ASSERT_NE(codec->common_options.end(), preset);
    ASSERT_TRUE(std::holds_alternative<std::string *>(preset->value));
    EXPECT_EQ(&config::video.nv_legacy.preset, std::get<std::string *>(preset->value));

    const auto spatial_aq = std::ranges::find(codec->common_options, "spatial-aq"sv, &video::encoder_t::option_t::name);
    ASSERT_NE(codec->common_options.end(), spatial_aq);
    ASSERT_TRUE(std::holds_alternative<int *>(spatial_aq->value));
    EXPECT_EQ(&config::video.nv_legacy.spatial_aq, std::get<int *>(spatial_aq->value));

    EXPECT_EQ(
      codec->common_options.end(),
      std::ranges::find(codec->common_options, "aq"sv, &video::encoder_t::option_t::name)
    );
  }
}
#endif

TEST_P(EncoderTest, ValidateEncoder) {
  // todo:: test something besides fixture setup
}

/**
 * @brief Parameterized coverage for effective H.264 profile selection.
 */
struct H264ProfileTest: testing::TestWithParam<std::tuple<std::string_view, video::amf::coder_e, int, int>> {};

TEST_P(H264ProfileTest, SelectProfile) {
  const auto &[encoder_name, coder, chroma_sampling_type, expected_profile] = GetParam();
  video::config_t config {};
  config.chromaSamplingType = chroma_sampling_type;

  EXPECT_EQ(expected_profile, video::select_h264_profile(encoder_name, config, std::to_underlying(coder)));
}

INSTANTIATE_TEST_SUITE_P(
  H264ProfileTests,
  H264ProfileTest,
  testing::Values(
    std::make_tuple("h264_amf"sv, video::amf::coder_e::auto_, 0, AV_PROFILE_H264_HIGH),
    std::make_tuple("h264_amf"sv, video::amf::coder_e::cabac, 0, AV_PROFILE_H264_HIGH),
    std::make_tuple("h264_amf"sv, video::amf::coder_e::cavlc, 0, AV_PROFILE_H264_CONSTRAINED_BASELINE),
    std::make_tuple("h264_amf"sv, video::amf::coder_e::cavlc, 1, AV_PROFILE_H264_HIGH_444_PREDICTIVE),
    std::make_tuple("h264_nvenc"sv, video::amf::coder_e::cavlc, 0, AV_PROFILE_H264_HIGH)
  )
);

/**
 * @brief Parameterized coverage for resolving requested dynamic range against encoder capabilities.
 */
struct DynamicRangeTest: testing::TestWithParam<std::tuple<int, int, int, bool, bool, int>> {};

TEST_P(DynamicRangeTest, Resolve) {
  const auto &[video_format, chroma_sampling_type, requested_dynamic_range, supports_hdr, supports_hdr_yuv444, expected_dynamic_range] = GetParam();

  video::encoder_t encoder {
    "test"sv,
    {},
    {},
    {},
    {},
    0,
  };
  encoder.h264.name = "h264_test";
  encoder.hevc.name = "hevc_test";
  encoder.av1.name = "av1_test";

  video::config_t config {};
  config.videoFormat = video_format;
  config.dynamicRange = requested_dynamic_range;
  config.chromaSamplingType = chroma_sampling_type;

  auto *codec = &encoder.h264;
  if (video_format == 1) {
    codec = &encoder.hevc;
  } else if (video_format == 2) {
    codec = &encoder.av1;
  }
  (*codec)[video::encoder_t::DYNAMIC_RANGE] = supports_hdr;
  (*codec)[video::encoder_t::DYNAMIC_RANGE_YUV444] = supports_hdr_yuv444;

  const auto effective_config = video::resolve_dynamic_range(encoder, config);

  EXPECT_EQ(expected_dynamic_range, effective_config.dynamicRange);
  EXPECT_EQ(requested_dynamic_range, config.dynamicRange);
  EXPECT_EQ(video_format, effective_config.videoFormat);
  EXPECT_EQ(chroma_sampling_type, effective_config.chromaSamplingType);
}

INSTANTIATE_TEST_SUITE_P(
  DynamicRangeTests,
  DynamicRangeTest,
  testing::Values(
    std::make_tuple(0, 0, 1, false, true, 0),
    std::make_tuple(1, 0, 1, false, true, 0),
    std::make_tuple(1, 0, 1, true, false, 1),
    std::make_tuple(2, 1, 1, true, false, 0),
    std::make_tuple(2, 1, 1, false, true, 1),
    std::make_tuple(1, 0, 0, false, false, 0)
  )
);

/**
 * @brief Reset the published probe results before and after each test.
 */
struct EncoderProbeResultsTest: testing::Test {
  /**
   * @brief Start from an empty published state.
   */
  void SetUp() override {
    video::reset_encoder_probe_results();
  }

  /**
   * @brief Leave no published state behind for other tests.
   */
  void TearDown() override {
    video::reset_encoder_probe_results();
  }
};

TEST_F(EncoderProbeResultsTest, FailedCodecProbeDoesNotPublishCapabilities) {
  video::encoder_t encoder {"test"sv, {}, {}, {}, {}, 0};
  for (auto *codec : {&encoder.h264, &encoder.hevc, &encoder.av1}) {
    (*codec)[video::encoder_t::PASSED] = false;
    (*codec)[video::encoder_t::YUV444] = true;
    (*codec)[video::encoder_t::DYNAMIC_RANGE] = true;
    (*codec)[video::encoder_t::DYNAMIC_RANGE_YUV444] = true;
  }

  video::record_encoder_probe_results(encoder);

  for (std::size_t i = 0; i < 3; ++i) {
    EXPECT_FALSE(video::last_encoder_probe_supported_yuv444_for_codec[i]) << i;
    EXPECT_FALSE(video::last_encoder_probe_supported_dynamic_range_for_codec[i]) << i;
    EXPECT_FALSE(video::last_encoder_probe_supported_dynamic_range_yuv444_for_codec[i]) << i;
  }
}

TEST_F(EncoderProbeResultsTest, SubsequentProbeReplacesPriorResults) {
  constexpr uint32_t ref_frames_invalidation = 1 << 8;  // Mirrors REF_FRAMES_INVALIDATION in video.cpp.
  video::encoder_t first {"first"sv, {}, {}, {}, {}, ref_frames_invalidation};
  for (auto *codec : {&first.h264, &first.hevc, &first.av1}) {
    (*codec)[video::encoder_t::PASSED] = true;
    (*codec)[video::encoder_t::YUV444] = true;
    (*codec)[video::encoder_t::DYNAMIC_RANGE] = true;
    (*codec)[video::encoder_t::DYNAMIC_RANGE_YUV444] = true;
  }

  // The second encoder only supports plain 8-bit 4:2:0 H.264.
  video::encoder_t second {"second"sv, {}, {}, {}, {}, 0};
  second.h264[video::encoder_t::PASSED] = true;

  video::record_encoder_probe_results(first);
  ASSERT_TRUE(video::last_encoder_probe_supported_ref_frames_invalidation);
  ASSERT_TRUE(video::last_encoder_probe_supported_yuv444_for_codec[1]);
  ASSERT_TRUE(video::last_encoder_probe_supported_dynamic_range_for_codec[2]);
  ASSERT_TRUE(video::last_encoder_probe_supported_dynamic_range_yuv444_for_codec[2]);

  video::record_encoder_probe_results(second);

  EXPECT_FALSE(video::last_encoder_probe_supported_ref_frames_invalidation);
  for (std::size_t i = 0; i < 3; ++i) {
    EXPECT_FALSE(video::last_encoder_probe_supported_yuv444_for_codec[i]) << i;
    EXPECT_FALSE(video::last_encoder_probe_supported_dynamic_range_for_codec[i]) << i;
    EXPECT_FALSE(video::last_encoder_probe_supported_dynamic_range_yuv444_for_codec[i]) << i;
  }
}

#ifdef _WIN32
TEST(AmfH264OptionsTest, CoderUsesConfiguredValue) {
  const auto coder_option = std::ranges::find(video::amdvce.h264.common_options, "coder"sv, &video::encoder_t::option_t::name);

  ASSERT_NE(video::amdvce.h264.common_options.end(), coder_option);
  ASSERT_TRUE(std::holds_alternative<int *>(coder_option->value));
  EXPECT_EQ(&config::video.amd.amd_coder, std::get<int *>(coder_option->value));
}

/**
 * @brief Parameterized coverage for the AMF maximum access-unit-size option mappings.
 */
struct AmfMaxAuSizeOptionsTest: testing::TestWithParam<std::tuple<const video::encoder_t::codec_t *, bool>> {};

TEST_P(AmfMaxAuSizeOptionsTest, UsesConfiguredValueForSupportedCodecsOnly) {
  const auto &[codec, supported] = GetParam();
  const auto option = std::ranges::find(codec->common_options, "max_au_size"sv, &video::encoder_t::option_t::name);

  if (!supported) {
    EXPECT_EQ(codec->common_options.end(), option);
    return;
  }

  ASSERT_NE(codec->common_options.end(), option);
  ASSERT_TRUE(std::holds_alternative<std::optional<int> *>(option->value));
  EXPECT_EQ(&config::video.amd.amd_max_au_size, std::get<std::optional<int> *>(option->value));
}

INSTANTIATE_TEST_SUITE_P(
  AmfCodecOptions,
  AmfMaxAuSizeOptionsTest,
  testing::Values(
    std::make_tuple(&video::amdvce.h264, true),
    std::make_tuple(&video::amdvce.hevc, true),
    std::make_tuple(&video::amdvce.av1, false)
  )
);
#endif

using AmfMaxAuSizeConfigParam = std::tuple<std::string_view, std::optional<int>>;

/**
 * @brief Parameterized coverage for parsing and validating the AMF maximum access-unit size.
 */
struct AmfMaxAuSizeConfigTest: BaseTest, testing::WithParamInterface<AmfMaxAuSizeConfigParam> {
  void SetUp() override {
    BaseTest::SetUp();
    config::video.amd.amd_max_au_size.reset();
    config::stream.file_apps = SUNSHINE_SOURCE_DIR "/tests/unit/test_video.cpp";
  }

  void TearDown() override {
    config::video = original_video;
    config::audio = original_audio;
    config::stream = original_stream;
    config::nvhttp = original_nvhttp;
    config::input = original_input;
    config::sunshine = original_sunshine;
    config::modified_config_settings = original_modified_config_settings;
    BaseTest::TearDown();
  }

  config::video_t original_video {config::video};  ///< Video configuration restored after each parameterized test.
  config::audio_t original_audio {config::audio};  ///< Audio configuration restored after each parameterized test.
  config::stream_t original_stream {config::stream};  ///< Stream configuration restored after each parameterized test.
  config::nvhttp_t original_nvhttp {config::nvhttp};  ///< HTTP configuration restored after each parameterized test.
  config::input_t original_input {config::input};  ///< Input configuration restored after each parameterized test.
  config::sunshine_t original_sunshine {config::sunshine};  ///< Core configuration restored after each parameterized test.
  decltype(config::modified_config_settings) original_modified_config_settings {config::modified_config_settings};  ///< Modified settings restored after each parameterized test.
};

TEST_P(AmfMaxAuSizeConfigTest, AcceptsOnlyFfmpegSupportedRange) {
  const auto &[setting, expected] = GetParam();
  config::apply_config_for_test(setting);

  EXPECT_EQ(expected, config::video.amd.amd_max_au_size);
}

INSTANTIATE_TEST_SUITE_P(
  AmfMaxAuSizeValues,
  AmfMaxAuSizeConfigTest,
  testing::Values(
    AmfMaxAuSizeConfigParam {""sv, std::nullopt},
    AmfMaxAuSizeConfigParam {"amd_max_au_size = -2\n"sv, std::nullopt},
    AmfMaxAuSizeConfigParam {"amd_max_au_size = -1\n"sv, -1},
    AmfMaxAuSizeConfigParam {"amd_max_au_size = 0\n"sv, 0},
    AmfMaxAuSizeConfigParam {"amd_max_au_size = 800000\n"sv, 800000},
    AmfMaxAuSizeConfigParam {"amd_max_au_size = 2147483647\n"sv, std::numeric_limits<int>::max()}
  )
);

struct FramerateX100Test: BaseTest, testing::WithParamInterface<std::tuple<std::int32_t, AVRational>> {};

TEST_P(FramerateX100Test, Run) {
  const auto &[x100, expected] = GetParam();
  auto res = video::framerateX100_to_rational(x100);
  ASSERT_EQ(0, av_cmp_q(res, expected)) << "expected "
                                        << expected.num << "/" << expected.den
                                        << ", got "
                                        << res.num << "/" << res.den;
}

INSTANTIATE_TEST_SUITE_P(
  FramerateX100Tests,
  FramerateX100Test,
  testing::Values(
    std::make_tuple(2397, AVRational {24000, 1001}),
    std::make_tuple(2398, AVRational {24000, 1001}),
    std::make_tuple(2500, AVRational {25, 1}),
    std::make_tuple(2997, AVRational {30000, 1001}),
    std::make_tuple(3000, AVRational {30, 1}),
    std::make_tuple(5994, AVRational {60000, 1001}),
    std::make_tuple(6000, AVRational {60, 1}),
    std::make_tuple(11988, AVRational {120000, 1001}),
    std::make_tuple(23976, AVRational {240000, 1001}),  // future NTSC 240hz?
    std::make_tuple(9498, AVRational {4749, 50})  // from my LG 27GN950
  )
);

struct FramerateToRationalTest: testing::TestWithParam<std::tuple<int, int, AVRational>> {};

TEST_P(FramerateToRationalTest, Run) {
  const auto &[framerate, framerateX100, expected] = GetParam();
  video::config_t config {};
  config.framerate = framerate;
  config.framerateX100 = framerateX100;
  auto res = video::framerate_to_rational(config);
  ASSERT_EQ(0, av_cmp_q(res, expected)) << "expected "
                                        << expected.num << "/" << expected.den
                                        << ", got "
                                        << res.num << "/" << res.den;
}

INSTANTIATE_TEST_SUITE_P(
  FramerateToRationalTests,
  FramerateToRationalTest,
  testing::Values(
    std::make_tuple(60, 0, AVRational {60, 1}),  // no X100 value, fall back to integer framerate
    std::make_tuple(60, 5994, AVRational {60000, 1001}),
    std::make_tuple(120, 11988, AVRational {120000, 1001}),
    std::make_tuple(24, 2398, AVRational {24000, 1001})
  )
);

struct CaptureFrameIntervalTest: testing::TestWithParam<std::tuple<int, int, std::chrono::nanoseconds>> {};

TEST_P(CaptureFrameIntervalTest, Run) {
  const auto &[framerate, framerateX100, expected] = GetParam();
  video::config_t config {};
  config.framerate = framerate;
  config.framerateX100 = framerateX100;
  ASSERT_EQ(expected, video::capture_frame_interval(config));
}

INSTANTIATE_TEST_SUITE_P(
  CaptureFrameIntervalTests,
  CaptureFrameIntervalTest,
  testing::Values(
    std::make_tuple(60, 0, std::chrono::nanoseconds {16666666}),
    std::make_tuple(60, 5994, std::chrono::nanoseconds {16683333}),  // 1e9 * 1001 / 60000
    std::make_tuple(120, 11988, std::chrono::nanoseconds {8341666})  // 1e9 * 1001 / 120000
  )
);

/**
 * @brief Software encoder converts BGR0 and NV12 frames, including padded strides and
 *        backends that don't report the pixel pitch.
 */
TEST(SoftwareEncoderConversion, Bgr0AndNv12) {
  constexpr int w = 320;
  constexpr int h = 240;

  AVFrame *frame = av_frame_alloc();
  ASSERT_NE(frame, nullptr);
  frame->width = w;
  frame->height = h;
  frame->format = AV_PIX_FMT_YUV420P;

  video::avcodec_software_encode_device_t device;
  ASSERT_EQ(device.init(w, h, frame, AV_PIX_FMT_YUV420P, false), 0);
  // set_frame() takes ownership of the frame; the device frees it on destruction.
  ASSERT_EQ(device.set_frame(frame, nullptr), 0);

  // BGR0 frame (4 bytes per pixel) -- the classic KMS/DMABUF capture layout.
  std::vector<uint8_t> bgr0_buffer(static_cast<size_t>(w) * h * 4);
  platf::img_t bgr0_img {};
  bgr0_img.data = bgr0_buffer.data();
  bgr0_img.width = w;
  bgr0_img.height = h;
  bgr0_img.row_pitch = w * 4;
  bgr0_img.pixel_pitch = 4;
  EXPECT_EQ(device.convert(bgr0_img), 0);

  // NV12 frame (1 byte per pixel row pitch, Y plane + interleaved UV) -- the
  // layout delivered by PipeWire-based captures (KWin screencast / portal).
  std::vector<uint8_t> nv12_buffer(static_cast<size_t>(w) * h + static_cast<size_t>(w) * h / 2);
  platf::img_t nv12_img {};
  nv12_img.data = nv12_buffer.data();
  nv12_img.width = w;
  nv12_img.height = h;
  nv12_img.row_pitch = w;
  nv12_img.pixel_pitch = 1;
  EXPECT_EQ(device.convert(nv12_img), 0);

  // Padded-stride NV12 (alignment padding) -- the case the old row_pitch ==
  // width heuristic misdetected as BGR0, causing out-of-bounds reads.
  constexpr int padded_stride = w + 32;
  std::vector<uint8_t> padded_nv12_buffer(static_cast<size_t>(padded_stride) * h + static_cast<size_t>(padded_stride) * h / 2);
  platf::img_t padded_nv12_img {};
  padded_nv12_img.data = padded_nv12_buffer.data();
  padded_nv12_img.width = w;
  padded_nv12_img.height = h;
  padded_nv12_img.row_pitch = padded_stride;
  padded_nv12_img.pixel_pitch = 1;
  EXPECT_EQ(device.convert(padded_nv12_img), 0);

  // Capture backends that don't report pixel_pitch fall back to deriving it
  // from the row pitch (1 byte per pixel = NV12, 4 = BGR0).
  platf::img_t fallback_bgr0_img {};
  fallback_bgr0_img.data = bgr0_buffer.data();
  fallback_bgr0_img.width = w;
  fallback_bgr0_img.height = h;
  fallback_bgr0_img.row_pitch = w * 4;
  EXPECT_EQ(device.convert(fallback_bgr0_img), 0);

  platf::img_t fallback_nv12_img {};
  fallback_nv12_img.data = nv12_buffer.data();
  fallback_nv12_img.width = w;
  fallback_nv12_img.height = h;
  fallback_nv12_img.row_pitch = w;
  EXPECT_EQ(device.convert(fallback_nv12_img), 0);
}

/**
 * @brief Fixture for the frame timestamp bookkeeping helpers.
 */
struct FrameTimestampQueueTest: testing::Test {
  /**
   * @brief Produce a distinct timestamp for a frame number.
   *
   * @param frame_nr Frame number to derive the timestamp from.
   * @return Timestamp unique to the frame number.
   */
  static std::chrono::steady_clock::time_point ts(int64_t frame_nr) {
    return std::chrono::steady_clock::time_point {std::chrono::milliseconds {frame_nr}};
  }

  video::frame_timestamp_queue_t queue;
};

TEST_F(FrameTimestampQueueTest, MatchesInOrder) {
  for (int64_t frame = 1; frame <= 4; ++frame) {
    video::remember_frame_timestamp(queue, frame, ts(frame));
    EXPECT_EQ(ts(frame), video::match_frame_timestamp(queue, frame));
  }
  EXPECT_TRUE(queue.empty());
}

TEST_F(FrameTimestampQueueTest, MatchesDelayedPackets) {
  // Encoders may deliver packets several frames behind submission.
  video::remember_frame_timestamp(queue, 1, ts(1));
  video::remember_frame_timestamp(queue, 2, ts(2));
  video::remember_frame_timestamp(queue, 3, ts(3));

  EXPECT_EQ(ts(1), video::match_frame_timestamp(queue, 1));

  video::remember_frame_timestamp(queue, 4, ts(4));

  EXPECT_EQ(ts(2), video::match_frame_timestamp(queue, 2));
  EXPECT_EQ(ts(3), video::match_frame_timestamp(queue, 3));
  EXPECT_EQ(ts(4), video::match_frame_timestamp(queue, 4));
}

TEST_F(FrameTimestampQueueTest, DiscardsDroppedPts) {
  // Frames whose packets never surface must be discarded, and a stale pts
  // must never be paired with another frame's timestamp.
  video::remember_frame_timestamp(queue, 1, ts(1));
  video::remember_frame_timestamp(queue, 2, ts(2));
  video::remember_frame_timestamp(queue, 3, ts(3));

  EXPECT_EQ(ts(3), video::match_frame_timestamp(queue, 3));
  EXPECT_EQ(std::nullopt, video::match_frame_timestamp(queue, 1));
  EXPECT_EQ(std::nullopt, video::match_frame_timestamp(queue, 2));
}

TEST_F(FrameTimestampQueueTest, IgnoresUnknownPts) {
  video::remember_frame_timestamp(queue, 5, ts(5));

  EXPECT_EQ(std::nullopt, video::match_frame_timestamp(queue, 6));
  EXPECT_TRUE(queue.empty());
}

TEST_F(FrameTimestampQueueTest, SkipsMissingTimestamps) {
  // Duplicate or synthesized frames carry no capture timestamp; they must not
  // enqueue anything or disturb their neighbors.
  video::remember_frame_timestamp(queue, 1, std::nullopt);
  video::remember_frame_timestamp(queue, 2, ts(2));

  EXPECT_EQ(std::nullopt, video::match_frame_timestamp(queue, 1));
  EXPECT_EQ(ts(2), video::match_frame_timestamp(queue, 2));
}

TEST_F(FrameTimestampQueueTest, EvictsOldestBeyondCap) {
  // A wedged encoder must not grow the queue without bound.
  for (int64_t frame = 1; frame <= 200; ++frame) {
    video::remember_frame_timestamp(queue, frame, ts(frame));
  }

  EXPECT_EQ(128u, queue.size());
  EXPECT_EQ(std::nullopt, video::match_frame_timestamp(queue, 1));  // evicted
  EXPECT_EQ(ts(73), video::match_frame_timestamp(queue, 73));  // oldest survivor
  EXPECT_EQ(ts(200), video::match_frame_timestamp(queue, 200));
}

TEST_F(FrameTimestampQueueTest, EmptyQueueYieldsNothing) {
  EXPECT_EQ(std::nullopt, video::match_frame_timestamp(queue, 1));
}

TEST_F(FrameTimestampQueueTest, ConsumesEntriesOnce) {
  video::remember_frame_timestamp(queue, 1, ts(1));

  EXPECT_EQ(ts(1), video::match_frame_timestamp(queue, 1));
  EXPECT_EQ(std::nullopt, video::match_frame_timestamp(queue, 1));
}

TEST(RequiredDisplaySelectionTest, SelectsRequestedDisplayWhenAvailable) {
  std::vector<std::string> display_names;
  int display_index = -1;

  EXPECT_TRUE(video::test_support::select_required_display("\\\\.\\DISPLAY2", {"\\\\.\\DISPLAY1", "\\\\.\\DISPLAY2"}, display_names, display_index));
  EXPECT_EQ(display_names, std::vector<std::string> {"\\\\.\\DISPLAY2"});
  EXPECT_EQ(display_index, 0);
}

TEST(RequiredDisplaySelectionTest, PreservesRequestedDisplayWhenReenumerationIsEmpty) {
  std::vector<std::string> display_names {"\\\\.\\DISPLAY1"};
  int display_index = -1;

  EXPECT_TRUE(video::test_support::select_required_display("\\\\.\\DISPLAY2", {}, display_names, display_index));
  EXPECT_EQ(display_names, std::vector<std::string> {"\\\\.\\DISPLAY2"});
  EXPECT_EQ(display_index, 0);
}

TEST(RequiredDisplaySelectionTest, RetainsPreviousDisplayWhenEmptyReenumerationAndUnmappedRequest) {
  std::vector<std::string> display_names {"\\\\.\\DISPLAY2"};
  int display_index = -1;

  EXPECT_TRUE(video::test_support::select_required_display("", {}, display_names, display_index));
  EXPECT_EQ(display_names, std::vector<std::string> {"\\\\.\\DISPLAY2"});
  EXPECT_EQ(display_index, 0);
}

TEST(RequiredDisplaySelectionTest, RejectsWhenEmptyReenumerationHasNoKnownDisplay) {
  std::vector<std::string> display_names;
  int display_index = -1;

  EXPECT_FALSE(video::test_support::select_required_display("", {}, display_names, display_index));
  EXPECT_TRUE(display_names.empty());
  EXPECT_EQ(display_index, -1);
}

TEST(RequiredDisplaySelectionTest, RejectsMissingRequiredDisplayWhenOtherDisplaysAreAvailable) {
  std::vector<std::string> display_names {"\\\\.\\DISPLAY2"};
  int display_index = 0;

  EXPECT_FALSE(video::test_support::select_required_display("\\\\.\\DISPLAY2", {"\\\\.\\DISPLAY1"}, display_names, display_index));
}

#ifdef __APPLE__
TEST(VideoToolboxEncoderTest, SupportsParallelEncodingForManualVideoSettings) {
  EXPECT_TRUE(video::test_support::supports_manual_video_settings(video::videotoolbox));
  EXPECT_TRUE(video::test_support::supports_manual_video_settings(video::software));
}
#endif

namespace {
  /**
   * @brief Minimal encode session stub used to verify manual video reconfiguration paths.
   */
  class fake_encode_session_t final: public video::encode_session_t {
  public:
    /**
     * @brief Configure whether in-place bitrate reconfiguration should succeed.
     *
     * @param allow_in_place True to accept `reconfigure_bitrate()` calls.
     */
    explicit fake_encode_session_t(bool allow_in_place):
        allow_in_place(allow_in_place) {
    }

    int convert(platf::img_t &) override {
      return 0;
    }

    void request_idr_frame() override {
      ++idr_requests;
    }

    void request_normal_frame() override {
      // No-op for unit tests.
    }

    void invalidate_ref_frames(int64_t, int64_t) override {
      // No-op for unit tests.
    }

    bool reconfigure_bitrate(int bitrate_kbps, bool force_idr = false) override {
      (void) force_idr;
      ++reconfigure_calls;
      last_bitrate_kbps = bitrate_kbps;
      return allow_in_place;
    }

    bool allow_in_place = false;  ///< Result returned by reconfigure_bitrate().
    int reconfigure_calls = 0;  ///< Number of in-place bitrate reconfiguration calls.
    int last_bitrate_kbps = 0;  ///< Last bitrate requested via reconfigure_bitrate().
    int idr_requests = 0;  ///< Number of IDR requests received.
  };
}  // namespace

TEST(NvencRateControlTest, ClampsBitrateAgainstHostMaxBitrate) {
  EXPECT_EQ(nvenc::clamp_bitrate_kbps(80000, 0), 80000);
  EXPECT_EQ(nvenc::clamp_bitrate_kbps(80000, -100), 80000);
  EXPECT_EQ(nvenc::clamp_bitrate_kbps(80000, 30000), 30000);
  EXPECT_EQ(nvenc::clamp_bitrate_kbps(15000, 30000), 15000);
  EXPECT_EQ(nvenc::clamp_bitrate_kbps(-5000, 30000), 0);
}

TEST(NvencRateControlTest, ComputesAverageBitrateAndCustomVbvBuffer) {
  const auto clamped = nvenc::compute_rate_control(80000, 30000, 60, 0, true);
  EXPECT_EQ(clamped.effective_bitrate_kbps, 30000);
  EXPECT_EQ(clamped.average_bitrate_bps, 30000000U);
  EXPECT_EQ(clamped.vbv_buffer_size_bits, 500000U);

  const auto with_vbv_boost = nvenc::compute_rate_control(24000, 0, 60, 25, true);
  EXPECT_EQ(with_vbv_boost.effective_bitrate_kbps, 24000);
  EXPECT_EQ(with_vbv_boost.average_bitrate_bps, 24000000U);
  EXPECT_EQ(with_vbv_boost.vbv_buffer_size_bits, 500000U);

  const auto no_custom_vbv = nvenc::compute_rate_control(24000, 0, 60, 25, false);
  EXPECT_EQ(no_custom_vbv.average_bitrate_bps, 24000000U);
  EXPECT_EQ(no_custom_vbv.vbv_buffer_size_bits, 0U);

  const auto invalid_fps = nvenc::compute_rate_control(24000, 0, 0, 25, true);
  EXPECT_EQ(invalid_fps.average_bitrate_bps, 24000000U);
  EXPECT_EQ(invalid_fps.vbv_buffer_size_bits, 0U);

  const auto huge_bitrate = nvenc::compute_rate_control(std::numeric_limits<int>::max(), 0, 60, 50, true);
  EXPECT_EQ(huge_bitrate.average_bitrate_bps, std::numeric_limits<std::uint32_t>::max());
  EXPECT_GT(huge_bitrate.vbv_buffer_size_bits, 0U);
}

TEST(ManualVideoSessionSetupTest, AllocatesSettingsWithoutDisplayClaimAndClampsInitialBitrate) {
  video::config_t monitor {};
  monitor.width = 1920;
  monitor.height = 1080;
  monitor.framerate = 60;
  monitor.bitrate = 80000;

  rtsp_stream::test_support::configure_manual_video_settings(monitor, true, true, 30000);
  ASSERT_NE(monitor.manual_settings, nullptr);
  EXPECT_EQ(monitor.bitrate, 30000);
  const auto snapshot = monitor.manual_settings->snapshot();
  EXPECT_EQ(snapshot.current, (video::video_settings_t {1920, 1080, 60, 30000}));
  EXPECT_EQ(snapshot.status, "idle");

  video::config_t uncapped {};
  uncapped.width = 2560;
  uncapped.height = 1440;
  uncapped.framerate = 120;
  uncapped.bitrate = 50000;
  rtsp_stream::test_support::configure_manual_video_settings(uncapped, true, true, 0);
  ASSERT_NE(uncapped.manual_settings, nullptr);
  EXPECT_EQ(uncapped.bitrate, 50000);
  EXPECT_EQ(uncapped.manual_settings->snapshot().current.bitrate_kbps, 50000);
}

TEST(ManualVideoSessionSetupTest, SkipsAllocationWhenOptOutUnsupportedOrInvalidGeometry) {
  const auto run_case = [](bool opt_in, bool supported, int width, int height, int fps) {
    video::config_t monitor {};
    monitor.width = width;
    monitor.height = height;
    monitor.framerate = fps;
    monitor.bitrate = 20000;
    rtsp_stream::test_support::configure_manual_video_settings(monitor, opt_in, supported, 10000);
    EXPECT_EQ(monitor.manual_settings, nullptr);
    EXPECT_EQ(monitor.bitrate, 20000);
  };

  run_case(false, true, 1920, 1080, 60);
  run_case(true, false, 1920, 1080, 60);
  run_case(true, true, 0, 1080, 60);
  run_case(true, true, 1920, 0, 60);
  run_case(true, true, 1920, 1080, 0);
}

TEST(ManualVideoReconfigureTest, ReconfiguresBitrateInPlaceWithoutRebuildingEncoder) {
  video::config_t config {};
  config.width = 1920;
  config.height = 1080;
  config.framerate = 60;
  config.framerateX100 = 5994;
  config.bitrate = 60000;
  config.manual_settings = std::make_shared<video::manual_video_settings_t>(video::video_settings_t {1920, 1080, 60, 60000});
  ASSERT_TRUE(config.manual_settings->request({1920, 1080, 60, 15000}));

  auto raw_session = std::make_unique<fake_encode_session_t>(true);
  auto *session_ptr = raw_session.get();
  std::unique_ptr<video::encode_session_t> session = std::move(raw_session);

  int build_calls = 0;
  int prime_calls = 0;
  int release_calls = 0;
  int rebuild_notifications = 0;
  bool requested_idr = false;

  const bool applied = video::test_support::apply_manual_video_change(
    session,
    config,
    [&](const video::config_t &) -> std::unique_ptr<video::encode_session_t> {
      ++build_calls;
      return std::make_unique<fake_encode_session_t>(false);
    },
    [&](video::encode_session_t &) {
      ++prime_calls;
      return true;
    },
    [&](std::unique_ptr<video::encode_session_t>) {
      ++release_calls;
    },
    [&](const video::config_t &) {
      ++rebuild_notifications;
    },
    requested_idr
  );

  EXPECT_TRUE(applied);
  EXPECT_EQ(session.get(), session_ptr);
  EXPECT_EQ(session_ptr->reconfigure_calls, 1);
  EXPECT_EQ(session_ptr->last_bitrate_kbps, 15000);
  EXPECT_EQ(build_calls, 0);
  EXPECT_EQ(prime_calls, 0);
  EXPECT_EQ(release_calls, 0);
  EXPECT_EQ(rebuild_notifications, 0);
  EXPECT_TRUE(requested_idr);
  EXPECT_EQ(config.bitrate, 15000);
  EXPECT_EQ(config.framerateX100, 5994);
  EXPECT_EQ(config.manual_settings->snapshot().current, (video::video_settings_t {1920, 1080, 60, 15000}));
  EXPECT_EQ(config.manual_settings->snapshot().status, "applied");
}

TEST(ManualVideoReconfigureTest, FallsBackToFullRebuildWhenInPlaceReconfigureFails) {
  video::config_t config {};
  config.width = 1920;
  config.height = 1080;
  config.framerate = 60;
  config.bitrate = 60000;
  config.manual_settings = std::make_shared<video::manual_video_settings_t>(video::video_settings_t {1920, 1080, 60, 60000});
  ASSERT_TRUE(config.manual_settings->request({1920, 1080, 60, 20000}));

  auto initial = std::make_unique<fake_encode_session_t>(false);
  auto *initial_ptr = initial.get();
  std::unique_ptr<video::encode_session_t> session = std::move(initial);
  video::encode_session_t *replacement_ptr = nullptr;
  video::encode_session_t *released_ptr = nullptr;
  int rebuild_notifications = 0;
  bool requested_idr = false;

  const bool applied = video::test_support::apply_manual_video_change(
    session,
    config,
    [&](const video::config_t &updated) -> std::unique_ptr<video::encode_session_t> {
      EXPECT_EQ(updated.bitrate, 20000);
      auto next = std::make_unique<fake_encode_session_t>(true);
      replacement_ptr = next.get();
      return next;
    },
    [&](video::encode_session_t &candidate) {
      EXPECT_EQ(&candidate, replacement_ptr);
      return true;
    },
    [&](std::unique_ptr<video::encode_session_t> previous) {
      released_ptr = previous.get();
    },
    [&](const video::config_t &applied_config) {
      ++rebuild_notifications;
      EXPECT_EQ(applied_config.bitrate, 20000);
    },
    requested_idr
  );

  EXPECT_TRUE(applied);
  EXPECT_EQ(session.get(), replacement_ptr);
  EXPECT_EQ(released_ptr, initial_ptr);
  EXPECT_EQ(rebuild_notifications, 1);
  EXPECT_TRUE(requested_idr);
  EXPECT_EQ(config.bitrate, 20000);
  EXPECT_EQ(config.manual_settings->snapshot().current.bitrate_kbps, 20000);
  EXPECT_EQ(config.manual_settings->snapshot().status, "applied");
}

TEST(ManualVideoReconfigureTest, PreservesSessionAndMarksRejectedWhenFallbackPrimeFails) {
  video::config_t config {};
  config.width = 1920;
  config.height = 1080;
  config.framerate = 60;
  config.bitrate = 60000;
  config.manual_settings = std::make_shared<video::manual_video_settings_t>(video::video_settings_t {1920, 1080, 60, 60000});
  ASSERT_TRUE(config.manual_settings->request({1920, 1080, 60, 20000}));

  auto initial = std::make_unique<fake_encode_session_t>(false);
  auto *initial_ptr = initial.get();
  std::unique_ptr<video::encode_session_t> session = std::move(initial);
  video::encode_session_t *failed_replacement_ptr = nullptr;
  video::encode_session_t *released_ptr = nullptr;
  int rebuild_notifications = 0;
  bool requested_idr = false;

  const bool applied = video::test_support::apply_manual_video_change(
    session,
    config,
    [&](const video::config_t &) -> std::unique_ptr<video::encode_session_t> {
      auto next = std::make_unique<fake_encode_session_t>(true);
      failed_replacement_ptr = next.get();
      return next;
    },
    [&](video::encode_session_t &) {
      return false;
    },
    [&](std::unique_ptr<video::encode_session_t> discarded) {
      released_ptr = discarded.get();
    },
    [&](const video::config_t &) {
      ++rebuild_notifications;
    },
    requested_idr
  );

  EXPECT_FALSE(applied);
  EXPECT_EQ(session.get(), initial_ptr);
  EXPECT_EQ(released_ptr, failed_replacement_ptr);
  EXPECT_EQ(rebuild_notifications, 0);
  EXPECT_FALSE(requested_idr);
  EXPECT_EQ(config.bitrate, 60000);
  EXPECT_EQ(config.manual_settings->snapshot().current.bitrate_kbps, 60000);
  EXPECT_EQ(config.manual_settings->snapshot().status, "rejected");
}

TEST(ManualVideoReconfigureTest, RebuildsEncoderDirectlyWhenResolutionOrFpsChanges) {
  video::config_t config {};
  config.width = 1920;
  config.height = 1080;
  config.framerate = 60;
  config.framerateX100 = 5994;
  config.bitrate = 30000;
  config.manual_settings = std::make_shared<video::manual_video_settings_t>(video::video_settings_t {1920, 1080, 60, 30000});
  ASSERT_TRUE(config.manual_settings->request({1280, 720, 30, 12000}));

  auto initial = std::make_unique<fake_encode_session_t>(true);
  int initial_reconfigure_calls = 0;
  std::unique_ptr<video::encode_session_t> session = std::move(initial);
  video::encode_session_t *replacement_ptr = nullptr;
  bool requested_idr = false;
  int rebuild_notifications = 0;

  const bool applied = video::test_support::apply_manual_video_change(
    session,
    config,
    [&](const video::config_t &updated) -> std::unique_ptr<video::encode_session_t> {
      EXPECT_EQ(updated.width, 1280);
      EXPECT_EQ(updated.height, 720);
      EXPECT_EQ(updated.framerate, 30);
      EXPECT_EQ(updated.framerateX100, 0);
      EXPECT_EQ(updated.bitrate, 12000);
      auto next = std::make_unique<fake_encode_session_t>(true);
      replacement_ptr = next.get();
      return next;
    },
    [&](video::encode_session_t &) {
      return true;
    },
    [&](std::unique_ptr<video::encode_session_t> previous) {
      if (auto *fake = dynamic_cast<fake_encode_session_t *>(previous.get())) {
        initial_reconfigure_calls = fake->reconfigure_calls;
      }
    },
    [&](const video::config_t &) {
      ++rebuild_notifications;
    },
    requested_idr
  );

  EXPECT_TRUE(applied);
  EXPECT_EQ(initial_reconfigure_calls, 0);
  EXPECT_EQ(session.get(), replacement_ptr);
  EXPECT_EQ(rebuild_notifications, 1);
  EXPECT_TRUE(requested_idr);
  EXPECT_EQ(config.width, 1280);
  EXPECT_EQ(config.height, 720);
  EXPECT_EQ(config.framerate, 30);
  EXPECT_EQ(config.framerateX100, 0);
  EXPECT_EQ(config.bitrate, 12000);
  EXPECT_EQ(config.manual_settings->snapshot().current, (video::video_settings_t {1280, 720, 30, 12000}));
  EXPECT_EQ(config.manual_settings->snapshot().status, "applied");
}

TEST(ManualVideoReconfigureTest, ReturnsFalseWhenNoPendingChange) {
  video::config_t config {};
  std::unique_ptr<video::encode_session_t> session = std::make_unique<fake_encode_session_t>(true);
  bool requested_idr = false;
  auto noop_build = [](const video::config_t &) -> std::unique_ptr<video::encode_session_t> {
    ADD_FAILURE() << "Unexpected encoder rebuild";
    return nullptr;
  };
  auto noop_prime = [](video::encode_session_t &) {
    ADD_FAILURE() << "Unexpected encoder prime";
    return false;
  };
  auto noop_release = [](std::unique_ptr<video::encode_session_t>) {
    ADD_FAILURE() << "Unexpected encoder release";
  };
  auto noop_rebuild = [](const video::config_t &) {
    ADD_FAILURE() << "Unexpected rebuild callback";
  };

  EXPECT_FALSE(video::test_support::apply_manual_video_change(session, config, noop_build, noop_prime, noop_release, noop_rebuild, requested_idr));
  EXPECT_FALSE(requested_idr);

  config.manual_settings = std::make_shared<video::manual_video_settings_t>(video::video_settings_t {1920, 1080, 60, 20000});
  EXPECT_FALSE(video::test_support::apply_manual_video_change(session, config, noop_build, noop_prime, noop_release, noop_rebuild, requested_idr));
  EXPECT_FALSE(requested_idr);
}

TEST(ManualVideoReconfigureTest, SyncsVirtualDisplayOnlyForNonBitrateChangesWhenToggleEnabled) {
  const bool original_sync = config::video.virtual_display_sync_resolution.load();
  auto cleanup = util::fail_guard([&] {
    config::video.virtual_display_sync_resolution.store(original_sync);
  });

  std::vector<std::tuple<int, int, int>> synced_modes;
  std::vector<std::tuple<int, int, int>> display_synced_events;
  bool sync_should_fail = false;
  auto sync_cb = [&](int w, int h, int fps) {
    synced_modes.emplace_back(w, h, fps);
    return !sync_should_fail;
  };
  auto on_display_synced = [&](const video::config_t &cfg) {
    EXPECT_EQ(display_synced_events.size() + 1, synced_modes.size());
    display_synced_events.emplace_back(cfg.width, cfg.height, cfg.framerate);
  };
  auto build_ok = [](const video::config_t &) -> std::unique_ptr<video::encode_session_t> {
    return std::make_unique<fake_encode_session_t>(false);
  };
  auto prime_ok = [](video::encode_session_t &) {
    return true;
  };
  auto release_noop = [](std::unique_ptr<video::encode_session_t>) {};
  auto rebuild_noop = [](const video::config_t &) {};

  video::config_t config {};
  config.width = 1920;
  config.height = 1080;
  config.framerate = 60;
  config.bitrate = 20000;
  config.manual_settings = std::make_shared<video::manual_video_settings_t>(video::video_settings_t {1920, 1080, 60, 20000});
  std::unique_ptr<video::encode_session_t> session = std::make_unique<fake_encode_session_t>(false);
  bool requested_idr = false;

  // 1. Toggle ON + bitrate-only change falling back to full rebuild -> must NOT sync virtual display.
  config::video.virtual_display_sync_resolution.store(true);
  ASSERT_TRUE(config.manual_settings->request({1920, 1080, 60, 15000}));
  EXPECT_TRUE(video::test_support::apply_manual_video_change(session, config, build_ok, prime_ok, release_noop, rebuild_noop, requested_idr, sync_cb, on_display_synced));
  EXPECT_TRUE(synced_modes.empty());
  EXPECT_TRUE(display_synced_events.empty());

  // 2. Toggle OFF + resolution change -> must NOT sync virtual display.
  config::video.virtual_display_sync_resolution.store(false);
  ASSERT_TRUE(config.manual_settings->request({1280, 720, 60, 15000}));
  EXPECT_TRUE(video::test_support::apply_manual_video_change(session, config, build_ok, prime_ok, release_noop, rebuild_noop, requested_idr, sync_cb, on_display_synced));
  EXPECT_TRUE(synced_modes.empty());
  EXPECT_TRUE(display_synced_events.empty());

  // 3. Toggle ON + resolution change -> syncs virtual display and refreshes display geometry/touch port.
  config::video.virtual_display_sync_resolution.store(true);
  ASSERT_TRUE(config.manual_settings->request({2560, 1440, 60, 15000}));
  EXPECT_TRUE(video::test_support::apply_manual_video_change(session, config, build_ok, prime_ok, release_noop, rebuild_noop, requested_idr, sync_cb, on_display_synced));
  ASSERT_EQ(synced_modes.size(), 1U);
  EXPECT_EQ(synced_modes.back(), (std::tuple {2560, 1440, 60}));
  ASSERT_EQ(display_synced_events.size(), 1U);
  EXPECT_EQ(display_synced_events.back(), (std::tuple {2560, 1440, 60}));

  // 4. Toggle ON + FPS-only change where sync fails transiently -> still succeeds encoder rebuild and skips on_display_synced.
  sync_should_fail = true;
  ASSERT_TRUE(config.manual_settings->request({2560, 1440, 120, 15000}));
  EXPECT_TRUE(video::test_support::apply_manual_video_change(session, config, build_ok, prime_ok, release_noop, rebuild_noop, requested_idr, sync_cb, on_display_synced));
  ASSERT_EQ(synced_modes.size(), 2U);
  EXPECT_EQ(synced_modes.back(), (std::tuple {2560, 1440, 120}));
  EXPECT_EQ(display_synced_events.size(), 1U);
  EXPECT_EQ(config.manual_settings->snapshot().status, "applied");
}

namespace {
  /**
   * @brief Minimal image fixture tracking whether an image is a real capture or dummy frame.
   */
  struct vt_test_img_t final: platf::img_t {
    int tag = 0;  ///< Nonzero for real captured frames; 0 for dummy_img frames.
  };

  /**
   * @brief Minimal display stub counting dummy_img() allocations and priming calls.
   */
  class vt_test_display_t final: public platf::display_t {
  public:
    vt_test_display_t() {
      width = 1920;
      height = 1080;
    }

    platf::capture_e capture(const push_captured_image_cb_t &, const pull_free_image_cb_t &, bool *) override {
      return platf::capture_e::ok;
    }

    std::shared_ptr<platf::img_t> alloc_img() override {
      auto img = std::make_shared<vt_test_img_t>();
      img->width = width;
      img->height = height;
      return img;
    }

    int dummy_img(platf::img_t *img) override {
      ++dummy_img_calls;
      if (auto *typed = dynamic_cast<vt_test_img_t *>(img)) {
        typed->tag = 0;
      }
      return 0;
    }

    int dummy_img_calls = 0;  ///< Number of times dummy_img() was invoked to synthesize a blank frame.
  };

  /**
   * @brief Scripted VideoToolbox encode device used to test encode_run drop and restart behavior.
   */
  class scripted_vt_encode_device_t final: public platf::vt_encode_device_t {
  public:
    /**
     * @brief Record of one encode_frame() invocation observed by the device.
     */
    struct call_record_t {
      uint64_t frame_index = 0;  ///< Frame index passed by encode_run.
      bool force_idr = false;  ///< Whether an IDR frame was requested.
      int image_tag = -1;  ///< Tag of the most recently converted image.
    };

    /**
     * @brief Scripted response returned by encode_frame().
     */
    struct scripted_result_t {
      bool dropped = false;  ///< Return a rate-controller dropped frame.
      bool fatal_error = false;  ///< Return an empty non-dropped frame (fatal error).
      bool request_shutdown_after = false;  ///< Raise shutdown_event after returning this frame.
    };

    scripted_vt_encode_device_t(
      std::vector<scripted_result_t> script_in,
      safe::mail_raw_t::event_t<bool> shutdown_in,
      std::vector<call_record_t> &calls_out_in,
      std::function<void(int)> on_convert_in = nullptr,
      bool fail_nonzero_tag_convert_in = false
    ):
        script(std::move(script_in)),
        shutdown_event(std::move(shutdown_in)),
        calls_out(calls_out_in),
        on_convert(std::move(on_convert_in)),
        fail_nonzero_tag_convert(fail_nonzero_tag_convert_in) {}

    bool init_encoder(const video::config_t &, const video::sunshine_colorspace_t &) override {
      return true;
    }

    int convert(platf::img_t &img) override {
      int tag = -1;
      if (const auto *typed = dynamic_cast<const vt_test_img_t *>(&img)) {
        tag = typed->tag;
      }
      if (fail_nonzero_tag_convert && tag != 0) {
        return -1;
      }
      last_converted_tag = tag;
      if (on_convert) {
        on_convert(tag);
      }
      return 0;
    }

    platf::vt_encoded_frame encode_frame(uint64_t frame_index, bool force_idr) override {
      calls_out.push_back({frame_index, force_idr, last_converted_tag});
      scripted_result_t action {};
      if (step < script.size()) {
        action = script[step++];
      } else {
        action.request_shutdown_after = true;
      }
      if (action.request_shutdown_after && shutdown_event) {
        shutdown_event->raise(true);
      }
      if (action.fatal_error) {
        return {};
      }
      if (action.dropped) {
        platf::vt_encoded_frame dropped_frame;
        dropped_frame.frame_index = frame_index;
        dropped_frame.dropped = true;
        return dropped_frame;
      }
      platf::vt_encoded_frame encoded;
      encoded.data = {0x00, 0x00, 0x00, 0x01, 0x26, 0x01};
      encoded.frame_index = frame_index;
      encoded.idr = force_idr;
      return encoded;
    }

  private:
    std::vector<scripted_result_t> script;  ///< Scripted per-call outcomes.
    std::size_t step = 0;  ///< Next script index.
    safe::mail_raw_t::event_t<bool> shutdown_event;  ///< Shutdown event triggered when the script ends.
    std::vector<call_record_t> &calls_out;  ///< Caller-owned sink recording encode_frame() invocations.
    std::function<void(int)> on_convert;  ///< Optional observer invoked on convert().
    bool fail_nonzero_tag_convert = false;  ///< Whether convert() should reject real (non-dummy) images.
    int last_converted_tag = -1;  ///< Tag of the last image passed to convert().
  };

  /**
   * @brief Drain any leftover packets from the global video packet queue before/after a test.
   */
  void drain_video_packets() {
    auto packets = mail::man->queue<video::packet_t>(mail::video_packets);
    while (packets->peek()) {
      (void) packets->pop(0ms);
    }
  }
}  // namespace

TEST(VideoToolboxEncodeLoopTest, DroppedFramePreservesFrameNumberSessionAndPendingIdr) {
  drain_video_packets();
  auto cleanup = util::fail_guard([] {
    drain_video_packets();
  });

  auto mail = std::make_shared<safe::mail_raw_t>();
  auto shutdown_event = mail->event<bool>(mail::shutdown);
  auto idr_events = mail->event<bool>(mail::idr);
  auto packets = mail::man->queue<video::packet_t>(mail::video_packets);
  auto images = std::make_shared<video::img_event_t::element_type>();
  auto disp = std::make_shared<vt_test_display_t>();
  safe::signal_t reinit_event;

  // Attempt 0 drops while IDR is requested; Attempt 1 retries with frame_nr=1 and preserved IDR=true;
  // Attempt 2 encodes normally with frame_nr=2 and IDR=false.
  std::vector<scripted_vt_encode_device_t::call_record_t> calls;
  auto device = std::make_unique<scripted_vt_encode_device_t>(
    std::vector<scripted_vt_encode_device_t::scripted_result_t> {
      {.dropped = true, .fatal_error = false, .request_shutdown_after = false},
      {.dropped = false, .fatal_error = false, .request_shutdown_after = false},
      {.dropped = false, .fatal_error = false, .request_shutdown_after = true},
    },
    shutdown_event,
    calls
  );
  idr_events->raise(true);

  video::config_t config {};
  config.width = 1920;
  config.height = 1080;
  config.framerate = 60;
  config.bitrate = 10000;
  config.videoFormat = 1;

  int frame_nr = 1;
  std::shared_ptr<platf::img_t> last_image;
  video::encoder_t encoder {};
  encoder.name = "videotoolbox_test";
  encoder.flags = 0;

  // Push one real image so pop() doesn't wait for max_frametime on the first non-IDR iteration.
  auto real_img = std::make_shared<vt_test_img_t>();
  real_img->width = 1920;
  real_img->height = 1080;
  real_img->tag = 42;
  images->raise(real_img);

  video::test_support::run_encode_loop(
    frame_nr,
    mail,
    images,
    config,
    disp,
    std::move(device),
    reinit_event,
    encoder,
    last_image
  );

  ASSERT_EQ(calls.size(), 3u);
  EXPECT_EQ(calls[0].frame_index, 1u);
  EXPECT_TRUE(calls[0].force_idr);
  EXPECT_EQ(calls[1].frame_index, 1u);
  EXPECT_TRUE(calls[1].force_idr);
  EXPECT_EQ(calls[2].frame_index, 2u);
  EXPECT_FALSE(calls[2].force_idr);
  EXPECT_EQ(frame_nr, 3);

  std::vector<video::packet_t> emitted;
  while (packets->peek()) {
    emitted.push_back(packets->pop(0ms));
  }
  ASSERT_EQ(emitted.size(), 2u);
  EXPECT_EQ(emitted[0]->frame_index(), 1);
  EXPECT_TRUE(emitted[0]->is_idr());
  EXPECT_EQ(emitted[1]->frame_index(), 2);
  EXPECT_FALSE(emitted[1]->is_idr());
}

TEST(VideoToolboxEncodeLoopTest, PreservesLastImageAcrossRestartsAvoidsBlackDummyPrime) {
  drain_video_packets();
  auto cleanup = util::fail_guard([] {
    drain_video_packets();
  });

  auto mail = std::make_shared<safe::mail_raw_t>();
  auto shutdown_event = mail->event<bool>(mail::shutdown);
  auto images = std::make_shared<video::img_event_t::element_type>();
  auto disp = std::make_shared<vt_test_display_t>();
  safe::signal_t reinit_event;

  video::config_t config {};
  config.width = 1920;
  config.height = 1080;
  config.framerate = 60;
  config.bitrate = 10000;
  config.videoFormat = 1;
  // Explicitly verify preservation works without manual_settings enabled.
  config.manual_settings = nullptr;

  video::encoder_t encoder {};
  encoder.name = "videotoolbox_test";
  encoder.flags = 0;

  int frame_nr = 1;
  std::shared_ptr<platf::img_t> last_image;

  // Run 1: capture real frame (tag=77), then encounter a fatal encode error to force encode_run() exit.
  auto real_img = std::make_shared<vt_test_img_t>();
  real_img->width = 1920;
  real_img->height = 1080;
  real_img->tag = 77;
  images->raise(real_img);

  std::vector<scripted_vt_encode_device_t::call_record_t> run1_calls;
  auto device1 = std::make_unique<scripted_vt_encode_device_t>(
    std::vector<scripted_vt_encode_device_t::scripted_result_t> {
      {.dropped = false, .fatal_error = true, .request_shutdown_after = false},
    },
    shutdown_event,
    run1_calls
  );

  video::test_support::run_encode_loop(
    frame_nr,
    mail,
    images,
    config,
    disp,
    std::move(device1),
    reinit_event,
    encoder,
    last_image
  );

  EXPECT_EQ(disp->dummy_img_calls, 1);  // Only for initial prime before any real frame arrived.
  ASSERT_NE(last_image, nullptr);
  EXPECT_EQ(frame_nr, 1);  // Fatal error did not advance frame_nr.

  // Run 2: restart encode_run() with preserved last_image and an immediate IDR request (no new image queued).
  // Must prime with last_image (tag=77) and NOT call disp->dummy_img() again!
  std::vector<int> run2_converted_tags;
  std::vector<scripted_vt_encode_device_t::call_record_t> run2_calls;
  auto device2 = std::make_unique<scripted_vt_encode_device_t>(
    std::vector<scripted_vt_encode_device_t::scripted_result_t> {
      {.dropped = false, .fatal_error = false, .request_shutdown_after = true},
    },
    shutdown_event,
    run2_calls,
    [&](int tag) {
      run2_converted_tags.push_back(tag);
    }
  );
  auto idr2 = mail->event<bool>(mail::idr);
  idr2->raise(true);

  video::test_support::run_encode_loop(
    frame_nr,
    mail,
    images,
    config,
    disp,
    std::move(device2),
    reinit_event,
    encoder,
    last_image
  );

  EXPECT_EQ(disp->dummy_img_calls, 1);
  ASSERT_EQ(run2_converted_tags.size(), 1u);
  EXPECT_EQ(run2_converted_tags[0], 77);
  ASSERT_EQ(run2_calls.size(), 1u);
  EXPECT_EQ(run2_calls[0].image_tag, 77);
  EXPECT_TRUE(run2_calls[0].force_idr);

  // Run 3: if last_image is incompatible (convert() fails), prime_encoder falls back to dummy_img().
  auto mail3 = std::make_shared<safe::mail_raw_t>();
  auto shutdown3 = mail3->event<bool>(mail::shutdown);
  auto idr3 = mail3->event<bool>(mail::idr);
  idr3->raise(true);
  std::vector<scripted_vt_encode_device_t::call_record_t> run3_calls;
  auto device3 = std::make_unique<scripted_vt_encode_device_t>(
    std::vector<scripted_vt_encode_device_t::scripted_result_t> {
      {.dropped = false, .fatal_error = false, .request_shutdown_after = true},
    },
    shutdown3,
    run3_calls,
    nullptr,
    /*fail_nonzero_tag_convert_in=*/true
  );

  video::test_support::run_encode_loop(
    frame_nr,
    mail3,
    images,
    config,
    disp,
    std::move(device3),
    reinit_event,
    encoder,
    last_image
  );

  EXPECT_EQ(disp->dummy_img_calls, 2);
  EXPECT_EQ(last_image, nullptr);
  ASSERT_EQ(run3_calls.size(), 1u);
  EXPECT_EQ(run3_calls[0].image_tag, 0);
}
