/**
 * @file tests/unit/test_display_device.cpp
 * @brief Test src/display_device.*.
 */

// test includes
#include "../tests_common.h"

// standard includes
#include <array>
#include <chrono>
#include <condition_variable>
#include <filesystem>
#include <format>
#include <fstream>
#include <mutex>
#include <sstream>
#include <thread>

// lib includes
#include <display_device/settings_manager_interface.h>
#include <display_device/settings_persistence_interface.h>

// local includes
#include <src/config.h>
#include <src/display_device.h>
#include <src/rtsp.h>

#ifdef __APPLE__
  #include <src/platform/macos/virtual_display.h>
#endif

namespace {
  using config_option_e = config::video_t::dd_t::config_option_e;
  using device_prep_t = display_device::SingleDisplayConfiguration::DevicePreparation;

  /** @brief Model an active Windows display with a distinct stable ID and desktop position.
   * @param id Device and capture output identifier.
   * @param primary Whether Windows marks the display as primary.
   * @param x Horizontal desktop origin.
   * @return Active display for stream mode and layout tests.
   */
  display_device::EnumeratedDevice active_display(std::string id, bool primary, int x) {
    return {.m_device_id = id, .m_display_name = id, .m_info = display_device::EnumeratedDevice::Info {.m_primary = primary, .m_origin_point = {x, 0}}};
  }

  using hdr_option_e = config::video_t::dd_t::hdr_option_e;
  using hdr_state_e = display_device::HdrState;

  using resolution_option_e = config::video_t::dd_t::resolution_option_e;
  using resolution_t = display_device::Resolution;

  using refresh_rate_option_e = config::video_t::dd_t::refresh_rate_option_e;
  using rational_t = display_device::Rational;

  struct failed_to_parse_resolution_tag_t {};

  struct failed_to_parse_refresh_rate_tag_t {};

  struct no_refresh_rate_tag_t {};

  struct no_resolution_tag_t {};

  struct client_resolution_t {
    int width;
    int height;
  };

  using client_fps_t = int;
  using sops_enabled_t = bool;
  using client_wants_hdr_t = bool;

  constexpr unsigned int max_uint {std::numeric_limits<unsigned int>::max()};
  const std::string max_uint_string {std::to_string(std::numeric_limits<unsigned int>::max())};

  template<class T>
  struct DisplayDeviceConfigTest: BaseTest, testing::WithParamInterface<T> {};
}  // namespace

using ParseDeviceId = DisplayDeviceConfigTest<std::pair<std::string, std::string>>;
INSTANTIATE_TEST_SUITE_P(
  DisplayDeviceConfigTest,
  ParseDeviceId,
  testing::Values(
    std::make_pair(""s, ""s),
    std::make_pair("SomeId"s, "SomeId"s),
    std::make_pair("{daeac860-f4db-5208-b1f5-cf59444fb768}"s, "{daeac860-f4db-5208-b1f5-cf59444fb768}"s)
  )
);

TEST_P(ParseDeviceId, IntegrationTest) {
  const auto &[input_value, expected_value] = GetParam();

  config::video_t video_config {};
  video_config.dd.configuration_option = config_option_e::verify_only;
  video_config.output_name = input_value;

  const auto result {display_device::parse_configuration(video_config, {})};
  EXPECT_EQ(std::get<display_device::SingleDisplayConfiguration>(result).m_device_id, expected_value);
}

using ParseConfigOption = DisplayDeviceConfigTest<std::pair<config_option_e, std::optional<device_prep_t>>>;
INSTANTIATE_TEST_SUITE_P(
  DisplayDeviceConfigTest,
  ParseConfigOption,
  testing::Values(
    std::make_pair(config_option_e::disabled, std::nullopt),
    std::make_pair(config_option_e::verify_only, device_prep_t::VerifyOnly),
    std::make_pair(config_option_e::ensure_active, device_prep_t::EnsureActive),
    std::make_pair(config_option_e::ensure_primary, device_prep_t::EnsurePrimary),
    std::make_pair(config_option_e::ensure_only_display, device_prep_t::EnsureOnlyDisplay)
  )
);

TEST_P(ParseConfigOption, IntegrationTest) {
  const auto &[input_value, expected_value] = GetParam();

  config::video_t video_config {};
  video_config.dd.configuration_option = input_value;

  const auto result {display_device::parse_configuration(video_config, {})};
  if (const auto *parsed_config {std::get_if<display_device::SingleDisplayConfiguration>(&result)}; parsed_config) {
    ASSERT_EQ(parsed_config->m_device_prep, expected_value);
  } else {
    ASSERT_EQ(std::get_if<display_device::configuration_disabled_tag_t>(&result) != nullptr, !expected_value);
  }
}

using ParseHdrOption = DisplayDeviceConfigTest<std::pair<std::pair<hdr_option_e, client_wants_hdr_t>, std::optional<hdr_state_e>>>;
/**
 * @brief HDR parsing cases, including the platform-specific automatic policy.
 */
const auto hdr_option_cases = std::to_array<ParseHdrOption::ParamType>({std::make_pair(std::make_pair(hdr_option_e::disabled, client_wants_hdr_t {true}), std::nullopt), std::make_pair(std::make_pair(hdr_option_e::disabled, client_wants_hdr_t {false}), std::nullopt),
#ifdef __APPLE__
                                                                        std::make_pair(std::make_pair(hdr_option_e::automatic, client_wants_hdr_t {true}), std::nullopt),
                                                                        std::make_pair(std::make_pair(hdr_option_e::automatic, client_wants_hdr_t {false}), std::nullopt)
#else
                                                                        std::make_pair(std::make_pair(hdr_option_e::automatic, client_wants_hdr_t {true}), hdr_state_e::Enabled),
                                                                        std::make_pair(std::make_pair(hdr_option_e::automatic, client_wants_hdr_t {false}), hdr_state_e::Disabled)
#endif
});

INSTANTIATE_TEST_SUITE_P(
  DisplayDeviceConfigTest,
  ParseHdrOption,
  testing::ValuesIn(hdr_option_cases)
);

TEST_P(ParseHdrOption, IntegrationTest) {
  const auto &[input_value, expected_value] = GetParam();
  const auto &[input_hdr_option, input_enable_hdr] = input_value;

  config::video_t video_config {};
  video_config.dd.configuration_option = config_option_e::verify_only;
  video_config.dd.hdr_option = input_hdr_option;

  rtsp_stream::launch_session_t session {};
  session.enable_hdr = input_enable_hdr;

  const auto result {display_device::parse_configuration(video_config, session)};
  EXPECT_EQ(std::get<display_device::SingleDisplayConfiguration>(result).m_hdr_state, expected_value);
}

using ParseResolutionOption = DisplayDeviceConfigTest<std::pair<std::tuple<resolution_option_e, sops_enabled_t, std::variant<client_resolution_t, std::string>>, std::variant<failed_to_parse_resolution_tag_t, no_resolution_tag_t, resolution_t>>>;
INSTANTIATE_TEST_SUITE_P(
  DisplayDeviceConfigTest,
  ParseResolutionOption,
  testing::Values(
    //---- Disabled cases ----
    std::make_pair(std::make_tuple(resolution_option_e::disabled, sops_enabled_t {true}, client_resolution_t {1920, 1080}), no_resolution_tag_t {}),
    std::make_pair(std::make_tuple(resolution_option_e::disabled, sops_enabled_t {true}, "1920x1080"s), no_resolution_tag_t {}),
    std::make_pair(std::make_tuple(resolution_option_e::disabled, sops_enabled_t {true}, client_resolution_t {-1, -1}), no_resolution_tag_t {}),
    std::make_pair(std::make_tuple(resolution_option_e::disabled, sops_enabled_t {true}, "invalid_res"s), no_resolution_tag_t {}),
    std::make_pair(std::make_tuple(resolution_option_e::disabled, sops_enabled_t {false}, client_resolution_t {1920, 1080}), no_resolution_tag_t {}),
    std::make_pair(std::make_tuple(resolution_option_e::disabled, sops_enabled_t {false}, "1920x1080"s), no_resolution_tag_t {}),
    std::make_pair(std::make_tuple(resolution_option_e::disabled, sops_enabled_t {false}, client_resolution_t {-1, -1}), no_resolution_tag_t {}),
    std::make_pair(std::make_tuple(resolution_option_e::disabled, sops_enabled_t {false}, "invalid_res"s), no_resolution_tag_t {}),
    //---- Automatic cases ----
    std::make_pair(std::make_tuple(resolution_option_e::automatic, sops_enabled_t {true}, client_resolution_t {1920, 1080}), resolution_t {1920, 1080}),
    std::make_pair(std::make_tuple(resolution_option_e::automatic, sops_enabled_t {true}, "1920x1080"s), resolution_t {}),
    std::make_pair(std::make_tuple(resolution_option_e::automatic, sops_enabled_t {true}, client_resolution_t {-1, -1}), failed_to_parse_resolution_tag_t {}),
    std::make_pair(std::make_tuple(resolution_option_e::automatic, sops_enabled_t {true}, "invalid_res"s), resolution_t {}),
    std::make_pair(std::make_tuple(resolution_option_e::automatic, sops_enabled_t {false}, client_resolution_t {1920, 1080}), no_resolution_tag_t {}),
    std::make_pair(std::make_tuple(resolution_option_e::automatic, sops_enabled_t {false}, "1920x1080"s), no_resolution_tag_t {}),
    std::make_pair(std::make_tuple(resolution_option_e::automatic, sops_enabled_t {false}, client_resolution_t {-1, -1}), no_resolution_tag_t {}),
    std::make_pair(std::make_tuple(resolution_option_e::automatic, sops_enabled_t {false}, "invalid_res"s), no_resolution_tag_t {}),
    //---- Manual cases ----
    std::make_pair(std::make_tuple(resolution_option_e::manual, sops_enabled_t {true}, client_resolution_t {1920, 1080}), failed_to_parse_resolution_tag_t {}),
    std::make_pair(std::make_tuple(resolution_option_e::manual, sops_enabled_t {true}, "1920x1080"s), resolution_t {1920, 1080}),
    std::make_pair(std::make_tuple(resolution_option_e::manual, sops_enabled_t {true}, client_resolution_t {-1, -1}), failed_to_parse_resolution_tag_t {}),
    std::make_pair(std::make_tuple(resolution_option_e::manual, sops_enabled_t {true}, "invalid_res"s), failed_to_parse_resolution_tag_t {}),
    std::make_pair(std::make_tuple(resolution_option_e::manual, sops_enabled_t {false}, client_resolution_t {1920, 1080}), no_resolution_tag_t {}),
    std::make_pair(std::make_tuple(resolution_option_e::manual, sops_enabled_t {false}, "1920x1080"s), no_resolution_tag_t {}),
    std::make_pair(std::make_tuple(resolution_option_e::manual, sops_enabled_t {false}, client_resolution_t {-1, -1}), no_resolution_tag_t {}),
    std::make_pair(std::make_tuple(resolution_option_e::manual, sops_enabled_t {false}, "invalid_res"s), no_resolution_tag_t {}),
    //---- Both negative values from client are checked ----
    std::make_pair(std::make_tuple(resolution_option_e::automatic, sops_enabled_t {true}, client_resolution_t {0, 0}), resolution_t {0, 0}),
    std::make_pair(std::make_tuple(resolution_option_e::automatic, sops_enabled_t {true}, client_resolution_t {-1, 0}), failed_to_parse_resolution_tag_t {}),
    std::make_pair(std::make_tuple(resolution_option_e::automatic, sops_enabled_t {true}, client_resolution_t {0, -1}), failed_to_parse_resolution_tag_t {}),
    //---- Resolution string format validation ----
    std::make_pair(std::make_tuple(resolution_option_e::manual, sops_enabled_t {true}, "0x0"s), resolution_t {0, 0}),
    std::make_pair(std::make_tuple(resolution_option_e::manual, sops_enabled_t {true}, "0x"s), failed_to_parse_resolution_tag_t {}),
    std::make_pair(std::make_tuple(resolution_option_e::manual, sops_enabled_t {true}, "x0"s), failed_to_parse_resolution_tag_t {}),
    std::make_pair(std::make_tuple(resolution_option_e::manual, sops_enabled_t {true}, "-1x1"s), failed_to_parse_resolution_tag_t {}),
    std::make_pair(std::make_tuple(resolution_option_e::manual, sops_enabled_t {true}, "1x-1"s), failed_to_parse_resolution_tag_t {}),
    std::make_pair(std::make_tuple(resolution_option_e::manual, sops_enabled_t {true}, "x0x0"s), failed_to_parse_resolution_tag_t {}),
    std::make_pair(std::make_tuple(resolution_option_e::manual, sops_enabled_t {true}, "0x0x"s), failed_to_parse_resolution_tag_t {}),
    //---- String number is out of bounds ----
    std::make_pair(std::make_tuple(resolution_option_e::manual, sops_enabled_t {true}, max_uint_string + "x"s + max_uint_string), resolution_t {max_uint, max_uint}),
    std::make_pair(std::make_tuple(resolution_option_e::manual, sops_enabled_t {true}, max_uint_string + "0"s + "x"s + max_uint_string), failed_to_parse_resolution_tag_t {}),
    std::make_pair(std::make_tuple(resolution_option_e::manual, sops_enabled_t {true}, max_uint_string + "x"s + max_uint_string + "0"s), failed_to_parse_resolution_tag_t {})
  )
);

TEST_P(ParseResolutionOption, IntegrationTest) {
  const auto &[input_value, expected_value] = GetParam();
  const auto &[input_resolution_option, input_enable_sops, input_resolution] = input_value;

  config::video_t video_config {};
  video_config.dd.configuration_option = config_option_e::verify_only;
  video_config.dd.resolution_option = input_resolution_option;

  rtsp_stream::launch_session_t session {};
  session.enable_sops = input_enable_sops;

  if (const auto *client_res {std::get_if<client_resolution_t>(&input_resolution)}; client_res) {
    video_config.dd.manual_resolution = {};
    session.width = client_res->width;
    session.height = client_res->height;
  } else {
    video_config.dd.manual_resolution = std::get<std::string>(input_resolution);
    session.width = {};
    session.height = {};
  }

  const auto result {display_device::parse_configuration(video_config, session)};
  if (const auto *failed_option {std::get_if<failed_to_parse_resolution_tag_t>(&expected_value)}; failed_option) {
    EXPECT_NO_THROW((void) std::get<display_device::failed_to_parse_tag_t>(result));
  } else {
    std::optional<resolution_t> expected_resolution;
    if (const auto *valid_resolution_option {std::get_if<resolution_t>(&expected_value)}; valid_resolution_option) {
      expected_resolution = *valid_resolution_option;
    }

    EXPECT_EQ(std::get<display_device::SingleDisplayConfiguration>(result).m_resolution, expected_resolution);
  }
}

using ParseRefreshRateOption = DisplayDeviceConfigTest<std::pair<std::tuple<refresh_rate_option_e, std::variant<client_fps_t, std::string>>, std::variant<failed_to_parse_refresh_rate_tag_t, no_refresh_rate_tag_t, rational_t>>>;
INSTANTIATE_TEST_SUITE_P(
  DisplayDeviceConfigTest,
  ParseRefreshRateOption,
  testing::Values(
    //---- Disabled cases ----
    std::make_pair(std::make_tuple(refresh_rate_option_e::disabled, client_fps_t {60}), no_refresh_rate_tag_t {}),
    std::make_pair(std::make_tuple(refresh_rate_option_e::disabled, "60"s), no_refresh_rate_tag_t {}),
    std::make_pair(std::make_tuple(refresh_rate_option_e::disabled, "59.9885"s), no_refresh_rate_tag_t {}),
    std::make_pair(std::make_tuple(refresh_rate_option_e::disabled, client_fps_t {-1}), no_refresh_rate_tag_t {}),
    std::make_pair(std::make_tuple(refresh_rate_option_e::disabled, "invalid_refresh_rate"s), no_refresh_rate_tag_t {}),
    //---- Automatic cases ----
    std::make_pair(std::make_tuple(refresh_rate_option_e::automatic, client_fps_t {60}), rational_t {60, 1}),
    std::make_pair(std::make_tuple(refresh_rate_option_e::automatic, "60"s), rational_t {0, 1}),
    std::make_pair(std::make_tuple(refresh_rate_option_e::automatic, "59.9885"s), rational_t {0, 1}),
    std::make_pair(std::make_tuple(refresh_rate_option_e::automatic, client_fps_t {-1}), failed_to_parse_refresh_rate_tag_t {}),
    std::make_pair(std::make_tuple(refresh_rate_option_e::automatic, "invalid_refresh_rate"s), rational_t {0, 1}),
    //---- Manual cases ----
    std::make_pair(std::make_tuple(refresh_rate_option_e::manual, client_fps_t {60}), failed_to_parse_refresh_rate_tag_t {}),
    std::make_pair(std::make_tuple(refresh_rate_option_e::manual, "60"s), rational_t {60, 1}),
    std::make_pair(std::make_tuple(refresh_rate_option_e::manual, "59.9885"s), rational_t {599885, 10000}),
    std::make_pair(std::make_tuple(refresh_rate_option_e::manual, client_fps_t {-1}), failed_to_parse_refresh_rate_tag_t {}),
    std::make_pair(std::make_tuple(refresh_rate_option_e::manual, "invalid_refresh_rate"s), failed_to_parse_refresh_rate_tag_t {}),
    //---- Refresh rate string format validation ----
    std::make_pair(std::make_tuple(refresh_rate_option_e::manual, "0000000000000"s), rational_t {0, 1}),
    std::make_pair(std::make_tuple(refresh_rate_option_e::manual, "0"s), rational_t {0, 1}),
    std::make_pair(std::make_tuple(refresh_rate_option_e::manual, "00000000.0000000"s), rational_t {0, 1}),
    std::make_pair(std::make_tuple(refresh_rate_option_e::manual, "0.0"s), rational_t {0, 1}),
    std::make_pair(std::make_tuple(refresh_rate_option_e::manual, "000000000000010"s), rational_t {10, 1}),
    std::make_pair(std::make_tuple(refresh_rate_option_e::manual, "00000010.0000000"s), rational_t {10, 1}),
    std::make_pair(std::make_tuple(refresh_rate_option_e::manual, "00000010.1000000"s), rational_t {101, 10}),
    std::make_pair(std::make_tuple(refresh_rate_option_e::manual, "00000010.0100000"s), rational_t {1001, 100}),
    std::make_pair(std::make_tuple(refresh_rate_option_e::manual, "00000000.1000000"s), rational_t {1, 10}),
    std::make_pair(std::make_tuple(refresh_rate_option_e::manual, "60,0"s), failed_to_parse_refresh_rate_tag_t {}),
    std::make_pair(std::make_tuple(refresh_rate_option_e::manual, "-60.0"s), failed_to_parse_refresh_rate_tag_t {}),
    std::make_pair(std::make_tuple(refresh_rate_option_e::manual, "60.-0"s), failed_to_parse_refresh_rate_tag_t {}),
    std::make_pair(std::make_tuple(refresh_rate_option_e::manual, "a60.0"s), failed_to_parse_refresh_rate_tag_t {}),
    std::make_pair(std::make_tuple(refresh_rate_option_e::manual, "60.0b"s), failed_to_parse_refresh_rate_tag_t {}),
    std::make_pair(std::make_tuple(refresh_rate_option_e::manual, "a60"s), failed_to_parse_refresh_rate_tag_t {}),
    std::make_pair(std::make_tuple(refresh_rate_option_e::manual, "60b"s), failed_to_parse_refresh_rate_tag_t {}),
    std::make_pair(std::make_tuple(refresh_rate_option_e::manual, "-60"s), failed_to_parse_refresh_rate_tag_t {}),
    //---- String number is out of bounds ----
    std::make_pair(std::make_tuple(refresh_rate_option_e::manual, max_uint_string), rational_t {max_uint, 1}),
    std::make_pair(std::make_tuple(refresh_rate_option_e::manual, max_uint_string + "0"s), failed_to_parse_refresh_rate_tag_t {}),
    std::make_pair(std::make_tuple(refresh_rate_option_e::manual, max_uint_string.substr(0, 1) + "."s + max_uint_string.substr(1)), rational_t {max_uint, static_cast<unsigned int>(std::pow(10, max_uint_string.size() - 1))}),
    std::make_pair(std::make_tuple(refresh_rate_option_e::manual, max_uint_string.substr(0, 1) + "0"s + "."s + max_uint_string.substr(1)), failed_to_parse_refresh_rate_tag_t {}),
    std::make_pair(std::make_tuple(refresh_rate_option_e::manual, max_uint_string.substr(0, 1) + "."s + "0"s + max_uint_string.substr(1)), failed_to_parse_refresh_rate_tag_t {})
  )
);

TEST_P(ParseRefreshRateOption, IntegrationTest) {
  const auto &[input_value, expected_value] = GetParam();
  const auto &[input_refresh_rate_option, input_refresh_rate] = input_value;

  config::video_t video_config {};
  video_config.dd.configuration_option = config_option_e::verify_only;
  video_config.dd.refresh_rate_option = input_refresh_rate_option;

  rtsp_stream::launch_session_t session {};
  if (const auto *client_refresh_rate {std::get_if<client_fps_t>(&input_refresh_rate)}; client_refresh_rate) {
    video_config.dd.manual_refresh_rate = {};
    session.fps = *client_refresh_rate;
  } else {
    video_config.dd.manual_refresh_rate = std::get<std::string>(input_refresh_rate);
    session.fps = {};
  }

  const auto result {display_device::parse_configuration(video_config, session)};
  if (const auto *failed_option {std::get_if<failed_to_parse_refresh_rate_tag_t>(&expected_value)}; failed_option) {
    EXPECT_NO_THROW((void) std::get<display_device::failed_to_parse_tag_t>(result));
  } else {
    std::optional<display_device::FloatingPoint> expected_refresh_rate;
    if (const auto *valid_refresh_rate_option {std::get_if<rational_t>(&expected_value)}; valid_refresh_rate_option) {
      expected_refresh_rate = *valid_refresh_rate_option;
    }

    EXPECT_EQ(std::get<display_device::SingleDisplayConfiguration>(result).m_refresh_rate, expected_refresh_rate);
  }
}

namespace {
  using res_t = resolution_t;
  using fps_t = client_fps_t;
  using remap_entries_t = config::video_t::dd_t::mode_remapping_t;

  struct no_value_t {};

  template<class T>
  struct auto_value_t {
    T value;
  };

  template<class T>
  struct manual_value_t {
    T value;
  };

  using resolution_variant_t = std::variant<no_value_t, auto_value_t<res_t>, manual_value_t<res_t>>;
  using rational_variant_t = std::variant<no_value_t, auto_value_t<fps_t>, manual_value_t<fps_t>>;

  struct failed_to_remap_t {};

  struct final_values_t {
    std::optional<resolution_t> resolution;
    std::optional<rational_t> refresh_rate;
  };

  const std::string INVALID_RES {"INVALID"};
  const std::string INVALID_FPS {"1.23"};
  const std::string INVALID_REFRESH_RATE {"INVALID"};
  const remap_entries_t VALID_ENTRIES {
    .mixed = {
      {"1920x1080", "11", "1024x720", "1.11"},
      {"1920x1080", "", "1024x720", "2"},
      {"", "33", "1024x720", "3"},
      {"1920x720", "44", "1024x720", ""},
      {"1920x720", "55", "", "5"},
      {"1920x720", "", "1024x720", ""},
      {"", "11", "", "7.77"}
    },
    .resolution_only = {{"1920x1080", "", "720x720", ""}, {"1024x720", "", "1920x1920", ""}},
    .refresh_rate_only = {{"", "11", "", "1.23"}, {"", "22", "", "2.34"}}
  };
  const remap_entries_t INVALID_REQ_RES {
    .mixed = {{INVALID_RES, "11", "1024x720", "1.11"}},
    .resolution_only = {{INVALID_RES, "", "720x720", ""}},
    .refresh_rate_only = {{INVALID_RES, "11", "", "1.23"}}
  };
  const remap_entries_t INVALID_REQ_FPS {
    .mixed = {{"1920x1080", INVALID_FPS, "1024x720", "1.11"}},
    .resolution_only = {{"1920x1080", INVALID_FPS, "720x720", ""}},
    .refresh_rate_only = {{"", INVALID_FPS, "", "1.23"}}
  };
  const remap_entries_t INVALID_FINAL_RES {
    .mixed = {{"1920x1080", "11", INVALID_RES, "1.11"}},
    .resolution_only = {{"1920x1080", "", INVALID_RES, ""}},
    .refresh_rate_only = {{"", "11", INVALID_RES, "1.23"}}
  };
  const remap_entries_t INVALID_FINAL_REFRESH_RATE {
    .mixed = {{"1920x1080", "11", "1024x720", INVALID_REFRESH_RATE}},
    .resolution_only = {{"1920x1080", "", "720x720", INVALID_REFRESH_RATE}},
    .refresh_rate_only = {{"", "11", "", INVALID_REFRESH_RATE}}
  };
  const remap_entries_t EMPTY_REQ_ENTRIES {
    .mixed = {{"", "", "1024x720", "1.11"}},
    .resolution_only = {{"", "", "720x720", ""}},
    .refresh_rate_only = {{"", "", "", "1.23"}}
  };
  const remap_entries_t EMPTY_FINAL_ENTRIES {
    .mixed = {{"1920x1080", "11", "", ""}},
    .resolution_only = {{"1920x1080", "", "", ""}},
    .refresh_rate_only = {{"", "11", "", ""}}
  };

  using DisplayModeRemapping = DisplayDeviceConfigTest<std::pair<std::tuple<resolution_variant_t, rational_variant_t, sops_enabled_t, remap_entries_t>, std::variant<failed_to_remap_t, final_values_t>>>;
  INSTANTIATE_TEST_SUITE_P(
    DisplayDeviceConfigTest,
    DisplayModeRemapping,
    testing::Values(
      //---- Mixed (valid), SOPS enabled ----
      std::make_pair(std::make_tuple(auto_value_t<res_t> {1920, 1080}, auto_value_t<fps_t> {11}, sops_enabled_t {true}, VALID_ENTRIES), final_values_t {{{1024, 720}}, {{111, 100}}}),
      std::make_pair(std::make_tuple(auto_value_t<res_t> {1920, 1080}, auto_value_t<fps_t> {120}, sops_enabled_t {true}, VALID_ENTRIES), final_values_t {{{1024, 720}}, {{2, 1}}}),
      std::make_pair(std::make_tuple(auto_value_t<res_t> {1, 1}, auto_value_t<fps_t> {33}, sops_enabled_t {true}, VALID_ENTRIES), final_values_t {{{1024, 720}}, {{3, 1}}}),
      std::make_pair(std::make_tuple(auto_value_t<res_t> {1920, 720}, auto_value_t<fps_t> {44}, sops_enabled_t {true}, VALID_ENTRIES), final_values_t {{{1024, 720}}, {{44, 1}}}),
      std::make_pair(std::make_tuple(auto_value_t<res_t> {1920, 720}, auto_value_t<fps_t> {55}, sops_enabled_t {true}, VALID_ENTRIES), final_values_t {{{1920, 720}}, {{5, 1}}}),
      std::make_pair(std::make_tuple(auto_value_t<res_t> {1920, 720}, auto_value_t<fps_t> {60}, sops_enabled_t {true}, VALID_ENTRIES), final_values_t {{{1024, 720}}, {{60, 1}}}),
      std::make_pair(std::make_tuple(auto_value_t<res_t> {1, 1}, auto_value_t<fps_t> {123}, sops_enabled_t {true}, VALID_ENTRIES), final_values_t {{{1, 1}}, {{123, 1}}}),
      //---- Mixed (valid), SOPS disabled ----
      std::make_pair(std::make_tuple(auto_value_t<res_t> {1920, 1080}, auto_value_t<fps_t> {11}, sops_enabled_t {false}, VALID_ENTRIES), final_values_t {std::nullopt, {{777, 100}}}),
      std::make_pair(std::make_tuple(auto_value_t<res_t> {1920, 1080}, auto_value_t<fps_t> {120}, sops_enabled_t {false}, VALID_ENTRIES), final_values_t {std::nullopt, {{120, 1}}}),
      std::make_pair(std::make_tuple(auto_value_t<res_t> {1, 1}, auto_value_t<fps_t> {33}, sops_enabled_t {false}, VALID_ENTRIES), final_values_t {std::nullopt, {{33, 1}}}),
      std::make_pair(std::make_tuple(auto_value_t<res_t> {1920, 720}, auto_value_t<fps_t> {44}, sops_enabled_t {false}, VALID_ENTRIES), final_values_t {std::nullopt, {{44, 1}}}),
      std::make_pair(std::make_tuple(auto_value_t<res_t> {1920, 720}, auto_value_t<fps_t> {55}, sops_enabled_t {false}, VALID_ENTRIES), final_values_t {std::nullopt, {{55, 1}}}),
      std::make_pair(std::make_tuple(auto_value_t<res_t> {1920, 720}, auto_value_t<fps_t> {60}, sops_enabled_t {false}, VALID_ENTRIES), final_values_t {std::nullopt, {{60, 1}}}),
      std::make_pair(std::make_tuple(auto_value_t<res_t> {1, 1}, auto_value_t<fps_t> {123}, sops_enabled_t {false}, VALID_ENTRIES), final_values_t {std::nullopt, {{123, 1}}}),
      //---- Resolution only (valid), SOPS enabled ----
      std::make_pair(std::make_tuple(auto_value_t<res_t> {1920, 1080}, manual_value_t<fps_t> {11}, sops_enabled_t {true}, VALID_ENTRIES), final_values_t {{{720, 720}}, {{11, 1}}}),
      std::make_pair(std::make_tuple(auto_value_t<res_t> {1024, 720}, no_value_t {}, sops_enabled_t {true}, VALID_ENTRIES), final_values_t {{{1920, 1920}}, std::nullopt}),
      std::make_pair(std::make_tuple(auto_value_t<res_t> {11, 11}, manual_value_t<fps_t> {33}, sops_enabled_t {true}, VALID_ENTRIES), final_values_t {{{11, 11}}, {{33, 1}}}),
      //---- Resolution only (valid), SOPS disabled ----
      std::make_pair(std::make_tuple(auto_value_t<res_t> {1920, 1080}, manual_value_t<fps_t> {11}, sops_enabled_t {false}, VALID_ENTRIES), final_values_t {std::nullopt, {{11, 1}}}),
      std::make_pair(std::make_tuple(auto_value_t<res_t> {1024, 720}, no_value_t {}, sops_enabled_t {false}, VALID_ENTRIES), final_values_t {std::nullopt, std::nullopt}),
      std::make_pair(std::make_tuple(auto_value_t<res_t> {11, 11}, manual_value_t<fps_t> {33}, sops_enabled_t {false}, VALID_ENTRIES), final_values_t {std::nullopt, {{33, 1}}}),
      //---- Refresh rate only (valid), SOPS enabled ----
      std::make_pair(std::make_tuple(manual_value_t<res_t> {1920, 1080}, auto_value_t<fps_t> {11}, sops_enabled_t {true}, VALID_ENTRIES), final_values_t {{{1920, 1080}}, {{123, 100}}}),
      std::make_pair(std::make_tuple(no_value_t {}, auto_value_t<fps_t> {22}, sops_enabled_t {true}, VALID_ENTRIES), final_values_t {std::nullopt, {{234, 100}}}),
      std::make_pair(std::make_tuple(manual_value_t<res_t> {11, 11}, auto_value_t<fps_t> {33}, sops_enabled_t {true}, VALID_ENTRIES), final_values_t {{{11, 11}}, {{33, 1}}}),
      //---- Refresh rate only (valid), SOPS disabled ----
      std::make_pair(std::make_tuple(manual_value_t<res_t> {1920, 1080}, auto_value_t<fps_t> {11}, sops_enabled_t {false}, VALID_ENTRIES), final_values_t {std::nullopt, {{123, 100}}}),
      std::make_pair(std::make_tuple(no_value_t {}, auto_value_t<fps_t> {22}, sops_enabled_t {false}, VALID_ENTRIES), final_values_t {std::nullopt, {{234, 100}}}),
      std::make_pair(std::make_tuple(manual_value_t<res_t> {11, 11}, auto_value_t<fps_t> {33}, sops_enabled_t {false}, VALID_ENTRIES), final_values_t {std::nullopt, {{33, 1}}}),
      //---- No mapping (valid), SOPS enabled ----
      std::make_pair(std::make_tuple(manual_value_t<res_t> {1920, 1080}, manual_value_t<fps_t> {11}, sops_enabled_t {true}, VALID_ENTRIES), final_values_t {{{1920, 1080}}, {{11, 1}}}),
      std::make_pair(std::make_tuple(no_value_t {}, no_value_t {}, sops_enabled_t {true}, VALID_ENTRIES), final_values_t {std::nullopt, std::nullopt}),
      //---- No mapping (valid), SOPS disabled ----
      std::make_pair(std::make_tuple(manual_value_t<res_t> {1920, 1080}, manual_value_t<fps_t> {11}, sops_enabled_t {false}, VALID_ENTRIES), final_values_t {std::nullopt, {{11, 1}}}),
      std::make_pair(std::make_tuple(no_value_t {}, no_value_t {}, sops_enabled_t {false}, VALID_ENTRIES), final_values_t {std::nullopt, std::nullopt}),
      // ---- Invalid requested resolution, SOPS enabled ----
      std::make_pair(std::make_tuple(auto_value_t<res_t> {1920, 1080}, auto_value_t<fps_t> {11}, sops_enabled_t {true}, INVALID_REQ_RES), failed_to_remap_t {}),
      std::make_pair(std::make_tuple(auto_value_t<res_t> {1920, 1080}, manual_value_t<fps_t> {11}, sops_enabled_t {true}, INVALID_REQ_RES), failed_to_remap_t {}),
      std::make_pair(std::make_tuple(manual_value_t<res_t> {1920, 1080}, auto_value_t<fps_t> {11}, sops_enabled_t {true}, INVALID_REQ_RES), final_values_t {{{1920, 1080}}, {{123, 100}}}),
      // ---- Invalid requested resolution, SOPS disabled ----
      std::make_pair(std::make_tuple(auto_value_t<res_t> {1920, 1080}, auto_value_t<fps_t> {11}, sops_enabled_t {false}, INVALID_REQ_RES), failed_to_remap_t {}),
      std::make_pair(std::make_tuple(auto_value_t<res_t> {1920, 1080}, manual_value_t<fps_t> {11}, sops_enabled_t {false}, INVALID_REQ_RES), failed_to_remap_t {}),
      std::make_pair(std::make_tuple(manual_value_t<res_t> {1920, 1080}, auto_value_t<fps_t> {11}, sops_enabled_t {false}, INVALID_REQ_RES), final_values_t {std::nullopt, {{123, 100}}}),
      // ---- Invalid requested FPS, SOPS enabled ----
      std::make_pair(std::make_tuple(auto_value_t<res_t> {1920, 1080}, auto_value_t<fps_t> {11}, sops_enabled_t {true}, INVALID_REQ_FPS), failed_to_remap_t {}),
      std::make_pair(std::make_tuple(auto_value_t<res_t> {1920, 1080}, manual_value_t<fps_t> {11}, sops_enabled_t {true}, INVALID_REQ_FPS), final_values_t {{{720, 720}}, {{11, 1}}}),
      std::make_pair(std::make_tuple(manual_value_t<res_t> {1920, 1080}, auto_value_t<fps_t> {11}, sops_enabled_t {true}, INVALID_REQ_FPS), failed_to_remap_t {}),
      // ---- Invalid requested FPS, SOPS disabled ----
      std::make_pair(std::make_tuple(auto_value_t<res_t> {1920, 1080}, auto_value_t<fps_t> {11}, sops_enabled_t {false}, INVALID_REQ_FPS), failed_to_remap_t {}),
      std::make_pair(std::make_tuple(auto_value_t<res_t> {1920, 1080}, manual_value_t<fps_t> {11}, sops_enabled_t {false}, INVALID_REQ_FPS), final_values_t {std::nullopt, {{11, 1}}}),
      std::make_pair(std::make_tuple(manual_value_t<res_t> {1920, 1080}, auto_value_t<fps_t> {11}, sops_enabled_t {false}, INVALID_REQ_FPS), failed_to_remap_t {}),
      // ---- Invalid final resolution, SOPS enabled ----
      std::make_pair(std::make_tuple(auto_value_t<res_t> {1920, 1080}, auto_value_t<fps_t> {11}, sops_enabled_t {true}, INVALID_FINAL_RES), failed_to_remap_t {}),
      std::make_pair(std::make_tuple(auto_value_t<res_t> {1920, 1080}, manual_value_t<fps_t> {11}, sops_enabled_t {true}, INVALID_FINAL_RES), failed_to_remap_t {}),
      std::make_pair(std::make_tuple(manual_value_t<res_t> {1920, 1080}, auto_value_t<fps_t> {11}, sops_enabled_t {true}, INVALID_FINAL_RES), final_values_t {{{1920, 1080}}, {{123, 100}}}),
      // ---- Invalid final resolution, SOPS disabled ----
      std::make_pair(std::make_tuple(auto_value_t<res_t> {1920, 1080}, auto_value_t<fps_t> {11}, sops_enabled_t {false}, INVALID_FINAL_RES), failed_to_remap_t {}),
      std::make_pair(std::make_tuple(auto_value_t<res_t> {1920, 1080}, manual_value_t<fps_t> {11}, sops_enabled_t {false}, INVALID_FINAL_RES), failed_to_remap_t {}),
      std::make_pair(std::make_tuple(manual_value_t<res_t> {1920, 1080}, auto_value_t<fps_t> {11}, sops_enabled_t {false}, INVALID_FINAL_RES), final_values_t {std::nullopt, {{123, 100}}}),
      // ---- Invalid final refresh rate, SOPS enabled ----
      std::make_pair(std::make_tuple(auto_value_t<res_t> {1920, 1080}, auto_value_t<fps_t> {11}, sops_enabled_t {true}, INVALID_FINAL_REFRESH_RATE), failed_to_remap_t {}),
      std::make_pair(std::make_tuple(auto_value_t<res_t> {1920, 1080}, manual_value_t<fps_t> {11}, sops_enabled_t {true}, INVALID_FINAL_REFRESH_RATE), final_values_t {{{720, 720}}, {{11, 1}}}),
      std::make_pair(std::make_tuple(manual_value_t<res_t> {1920, 1080}, auto_value_t<fps_t> {11}, sops_enabled_t {true}, INVALID_FINAL_REFRESH_RATE), failed_to_remap_t {}),
      // ---- Invalid final refresh rate, SOPS disabled ----
      std::make_pair(std::make_tuple(auto_value_t<res_t> {1920, 1080}, auto_value_t<fps_t> {11}, sops_enabled_t {false}, INVALID_FINAL_REFRESH_RATE), failed_to_remap_t {}),
      std::make_pair(std::make_tuple(auto_value_t<res_t> {1920, 1080}, manual_value_t<fps_t> {11}, sops_enabled_t {false}, INVALID_FINAL_REFRESH_RATE), final_values_t {std::nullopt, {{11, 1}}}),
      std::make_pair(std::make_tuple(manual_value_t<res_t> {1920, 1080}, auto_value_t<fps_t> {11}, sops_enabled_t {false}, INVALID_FINAL_REFRESH_RATE), failed_to_remap_t {}),
      // ---- Empty req entries, SOPS enabled ----
      std::make_pair(std::make_tuple(auto_value_t<res_t> {1920, 1080}, auto_value_t<fps_t> {11}, sops_enabled_t {true}, EMPTY_REQ_ENTRIES), final_values_t {{{1024, 720}}, {{111, 100}}}),
      std::make_pair(std::make_tuple(auto_value_t<res_t> {1920, 1080}, manual_value_t<fps_t> {11}, sops_enabled_t {true}, EMPTY_REQ_ENTRIES), final_values_t {{{720, 720}}, {{11, 1}}}),
      std::make_pair(std::make_tuple(manual_value_t<res_t> {1920, 1080}, auto_value_t<fps_t> {11}, sops_enabled_t {true}, EMPTY_REQ_ENTRIES), final_values_t {{{1920, 1080}}, {{123, 100}}}),
      // ---- Empty req entries, SOPS disabled ----
      std::make_pair(std::make_tuple(auto_value_t<res_t> {1920, 1080}, auto_value_t<fps_t> {11}, sops_enabled_t {false}, EMPTY_REQ_ENTRIES), final_values_t {std::nullopt, {{11, 1}}}),
      std::make_pair(std::make_tuple(auto_value_t<res_t> {1920, 1080}, manual_value_t<fps_t> {11}, sops_enabled_t {false}, EMPTY_REQ_ENTRIES), final_values_t {std::nullopt, {{11, 1}}}),
      std::make_pair(std::make_tuple(manual_value_t<res_t> {1920, 1080}, auto_value_t<fps_t> {11}, sops_enabled_t {false}, EMPTY_REQ_ENTRIES), final_values_t {std::nullopt, {{123, 100}}}),
      // ---- Empty final entries, SOPS enabled ----
      std::make_pair(std::make_tuple(auto_value_t<res_t> {1920, 1080}, auto_value_t<fps_t> {11}, sops_enabled_t {true}, EMPTY_FINAL_ENTRIES), failed_to_remap_t {}),
      std::make_pair(std::make_tuple(auto_value_t<res_t> {1920, 1080}, manual_value_t<fps_t> {11}, sops_enabled_t {true}, EMPTY_FINAL_ENTRIES), failed_to_remap_t {}),
      std::make_pair(std::make_tuple(manual_value_t<res_t> {1920, 1080}, auto_value_t<fps_t> {11}, sops_enabled_t {true}, EMPTY_FINAL_ENTRIES), failed_to_remap_t {}),
      // ---- Empty final entries, SOPS disabled ----
      std::make_pair(std::make_tuple(auto_value_t<res_t> {1920, 1080}, auto_value_t<fps_t> {11}, sops_enabled_t {false}, EMPTY_FINAL_ENTRIES), failed_to_remap_t {}),
      std::make_pair(std::make_tuple(auto_value_t<res_t> {1920, 1080}, manual_value_t<fps_t> {11}, sops_enabled_t {false}, EMPTY_FINAL_ENTRIES), failed_to_remap_t {}),
      std::make_pair(std::make_tuple(manual_value_t<res_t> {1920, 1080}, auto_value_t<fps_t> {11}, sops_enabled_t {false}, EMPTY_FINAL_ENTRIES), failed_to_remap_t {})
    )
  );

  TEST_P(DisplayModeRemapping, IntegrationTest) {
    const auto &[input_value, expected_value] = GetParam();
    const auto &[input_res, input_fps, input_enable_sops, input_entries] = input_value;

    config::video_t video_config {};
    rtsp_stream::launch_session_t session {};

    {  // resolution
      using enum resolution_option_e;

      if (const auto *no_res {std::get_if<no_value_t>(&input_res)}; no_res) {
        video_config.dd.resolution_option = disabled;
      } else if (const auto *auto_res {std::get_if<auto_value_t<res_t>>(&input_res)}; auto_res) {
        video_config.dd.resolution_option = automatic;
        session.width = static_cast<int>(auto_res->value.m_width);
        session.height = static_cast<int>(auto_res->value.m_height);
      } else {
        const auto [manual_res] = std::get<manual_value_t<res_t>>(input_res);
        video_config.dd.resolution_option = manual;
        video_config.dd.manual_resolution = std::format("{}x{}", static_cast<int>(manual_res.m_width), static_cast<int>(manual_res.m_height));
      }
    }

    {  // fps
      using enum refresh_rate_option_e;

      if (const auto *no_fps {std::get_if<no_value_t>(&input_fps)}; no_fps) {
        video_config.dd.refresh_rate_option = disabled;
      } else if (const auto *auto_fps {std::get_if<auto_value_t<fps_t>>(&input_fps)}; auto_fps) {
        video_config.dd.refresh_rate_option = automatic;
        session.fps = auto_fps->value;
      } else {
        const auto [manual_fps] = std::get<manual_value_t<fps_t>>(input_fps);
        video_config.dd.refresh_rate_option = manual;
        video_config.dd.manual_refresh_rate = std::to_string(manual_fps);
      }
    }

    video_config.dd.configuration_option = config_option_e::verify_only;
    video_config.dd.mode_remapping = input_entries;
    session.enable_sops = input_enable_sops;

    const auto result {display_device::parse_configuration(video_config, session)};
    if (const auto *failed_option {std::get_if<failed_to_remap_t>(&expected_value)}; failed_option) {
      EXPECT_NO_THROW((void) std::get<display_device::failed_to_parse_tag_t>(result));
    } else {
      const auto &[expected_resolution, expected_refresh_rate] = std::get<final_values_t>(expected_value);
      const auto &parsed_config = std::get<display_device::SingleDisplayConfiguration>(result);

      EXPECT_EQ(parsed_config.m_resolution, expected_resolution);
      EXPECT_EQ(parsed_config.m_refresh_rate, expected_refresh_rate ? std::make_optional(display_device::FloatingPoint {*expected_refresh_rate}) : std::nullopt);
    }
  }
}  // namespace

namespace {
  /**
   * @brief Settings manager that reports success while a dock display's original settings are still saved.
   *
   * The first revert, while the dock is unplugged, stores the pending record and returns success.
   * Redocking makes the next revert clear that record, which is the library's signal that the restore finished.
   */
  class redock_settings_manager_t: public display_device::SettingsManagerInterface {
  public:
    /**
     * @brief Remember the persistence object the revert loop watches.
     * @param persistence Persistence object updated when a revert keeps or finishes pending settings.
     */
    explicit redock_settings_manager_t(std::shared_ptr<display_device::SettingsPersistenceInterface> persistence):
        persistence {std::move(persistence)} {}

    [[nodiscard]] display_device::EnumeratedDeviceList enumAvailableDevices() const override {
      std::lock_guard lock {mutex};
      return devices;
    }

    [[nodiscard]] std::string getDisplayName(const std::string &device_id) const override {
      return device_id;
    }

    [[nodiscard]] ApplyResult applySettings(const display_device::SingleDisplayConfiguration &config) override {
      using enum device_prep_t;
      if (config.m_device_prep == EnsureOnlyDisplay || config.m_device_prep == EnsureActive) {
        int call_number = 0;
        std::function<std::optional<ApplyResult>(int, const display_device::SingleDisplayConfiguration &)> callback;
        {
          std::lock_guard lock {mutex};
          call_number = ++apply_calls;
          callback = on_apply;
        }
        if (callback) {
          if (const auto override_result = callback(call_number, config)) {
            return *override_result;
          }
        }
        std::lock_guard lock {mutex};
        if (apply_unavailable) {
          return ApplyResult::ApiTemporarilyUnavailable;
        }
        if (config.m_resolution) {
          ++resolution_apply_calls;
        }
        if (reject_resolution && config.m_resolution) {
          return ApplyResult::DisplayModePrepFailed;
        }
        if (saved_layout.empty()) {
          saved_layout = devices;
        }
        for (auto &device : devices) {
          if (device.m_device_id == config.m_device_id) {
            const auto only_display = config.m_device_prep == EnsureOnlyDisplay;
            device.m_display_name = device.m_device_id;
            device.m_info.emplace();
            device.m_info->m_resolution = config.m_resolution.value_or(resolution_t {1366, 768});
            device.m_info->m_primary = only_display;
            device.m_info->m_origin_point.m_x = only_display ? 0 : 1920;
          } else if (config.m_device_prep == EnsureOnlyDisplay) {
            device.m_info.reset();
          }
        }
      }
      return ApplyResult::Ok;
    }

    [[nodiscard]] bool apply_virtual_resolution_direct(const std::string &device_id, const resolution_t &resolution) {
      std::lock_guard lock {mutex};
      if (reject_resolution) {
        return false;
      }
      for (auto &device : devices) {
        if (device.m_device_id == device_id && device.m_info) {
          device.m_info->m_resolution = resolution;
          ++direct_resolution_calls;
          return true;
        }
      }
      return false;
    }

    [[nodiscard]] int resolution_apply_count() const {
      std::lock_guard lock {mutex};
      return resolution_apply_calls;
    }

    [[nodiscard]] int direct_resolution_count() const {
      std::lock_guard lock {mutex};
      return direct_resolution_calls;
    }

    /** @brief Return the total number of topology applySettings() calls observed.
     * @return Count of EnsureOnlyDisplay/EnsureActive applySettings() invocations.
     */
    [[nodiscard]] int apply_count() const {
      std::lock_guard lock {mutex};
      return apply_calls;
    }

    /** @brief Install an optional hook invoked on each topology applySettings() call.
     * @param callback Receives 1-based call count and config; returning a result overrides applySettings().
     */
    void set_on_apply(std::function<std::optional<ApplyResult>(int, const display_device::SingleDisplayConfiguration &)> callback) {
      std::lock_guard lock {mutex};
      on_apply = std::move(callback);
    }

    void set_reset_virtual_resolution_on_revert(bool reset) {
      std::lock_guard lock {mutex};
      reset_virtual_resolution_on_revert = reset;
    }

    /** @brief Simulate Windows keeping a specific refresh rate on the virtual display after topology revert.
     * @param rate Refresh rate reported in the reverted topology snapshot.
     */
    void set_reverted_virtual_refresh_rate(std::optional<rational_t> rate) {
      std::lock_guard lock {mutex};
      reverted_virtual_refresh_rate = rate;
    }

    [[nodiscard]] RevertResult revertSettings() override {
      std::lock_guard lock {mutex};
      ++revert_calls;
      if (transient_revert_failures > 0) {
        --transient_revert_failures;
        return RevertResult::SwitchingTopologyFailed;
      }
      if (drop_state_only_on_revert) {
        pending_saved = !persistence->clear();
        return RevertResult::Ok;
      }
      if (keep_pending) {
        pending_saved = persistence->store({1});
        return RevertResult::Ok;
      }

      pending_saved = !persistence->clear();
      if (!saved_layout.empty()) {
        devices = std::move(saved_layout);
        if (reset_virtual_resolution_on_revert) {
          for (auto &device : devices) {
            if (device.m_device_id == "virtual" && device.m_info) {
              device.m_info->m_resolution = resolution_t {1366, 768};
            }
          }
        }
        if (reverted_virtual_refresh_rate) {
          for (auto &device : devices) {
            if (device.m_device_id == "virtual" && device.m_info) {
              device.m_info->m_refresh_rate = *reverted_virtual_refresh_rate;
            }
          }
        }
      }
      hdr_restored = !pending_saved;
      restored.notify_all();
      return RevertResult::Ok;
    }

    /** @brief Configure applySettings() to return ApiTemporarilyUnavailable for retry tests.
     * @param unavailable When true, applySettings() returns ApiTemporarilyUnavailable.
     */
    void set_apply_unavailable(const bool unavailable) {
      std::lock_guard lock {mutex};
      apply_unavailable = unavailable;
    }

    /** @brief Configure how many upcoming revertSettings() calls return SwitchingTopologyFailed.
     * @param count Number of transient failures to simulate.
     */
    void set_transient_revert_failures(const int count) {
      std::lock_guard lock {mutex};
      transient_revert_failures = count;
    }

    /** @brief Simulate libdisplaydevice clearing its state while leaving the current topology untouched.
     * @param drop True to clear persistence and return Ok without restoring `saved_layout`.
     */
    void set_drop_state_only_on_revert(const bool drop) {
      std::lock_guard lock {mutex};
      drop_state_only_on_revert = drop;
    }

    [[nodiscard]] bool resetPersistence() override {
      std::lock_guard lock {mutex};
      return persistence->clear();
    }

    /**
     * @brief Replace the connected displays.
     * @param next Displays visible to the next revert attempt.
     */
    void set_devices(display_device::EnumeratedDeviceList next) {
      std::lock_guard lock {mutex};
      devices = std::move(next);
    }

    /**
     * @brief Mark the dock as connected and ready for its saved settings to be restored.
     * @param next Displays visible once the dock is connected again.
     */
    void redock(display_device::EnumeratedDeviceList next) {
      std::lock_guard lock {mutex};
      keep_pending = false;
      devices = std::move(next);
    }

    /**
     * @brief Choose whether the next revert leaves the saved record in place.
     * @param pending True when a successful revert should keep the saved record.
     */
    void set_keep_pending(const bool pending) {
      std::lock_guard lock {mutex};
      keep_pending = pending;
    }

    /** @brief Simulate an unsupported mode on a virtual display. @param reject Whether to reject explicit resolutions. */
    void set_reject_resolution(bool reject) {
      std::lock_guard lock {mutex};
      reject_resolution = reject;
    }

    /**
     * @brief Revert counters observed by a test.
     */
    struct progress_t {
      int revert_calls {0};  ///< Number of revert attempts performed.
      bool pending_saved {false};  ///< True when the latest revert left a saved record.
      bool hdr_restored {false};  ///< True when redocking cleared the pending record.
    };

    /**
     * @brief Read the revert bookkeeping under the manager lock.
     * @return The latest revert counters.
     */
    [[nodiscard]] progress_t progress() const {
      std::lock_guard lock {mutex};
      return {revert_calls, pending_saved, hdr_restored};
    }

    /**
     * @brief Wait until redocking clears the pending record.
     * @param timeout Maximum time to wait.
     * @return True when the pending record was cleared before the timeout.
     */
    template<class Rep, class Period>
    [[nodiscard]] bool wait_for_hdr_restore(const std::chrono::duration<Rep, Period> &timeout) {
      std::unique_lock lock {mutex};
      return restored.wait_for(lock, timeout, [this]() {
        return hdr_restored;
      });
    }

  private:
    std::condition_variable restored;  ///< Wakes the test when the redocked display's settings are restored.
    std::shared_ptr<display_device::SettingsPersistenceInterface> persistence;  ///< Persistence observed by the revert loop.
    display_device::EnumeratedDeviceList devices {
      {.m_device_id = "panel", .m_friendly_name = "Panel"}
    };  ///< Displays currently connected.
    display_device::EnumeratedDeviceList saved_layout;  ///< Layout to restore after only-display preparation.
    int revert_calls {0};  ///< Number of revert attempts performed.
    int apply_calls {0};  ///< Number of EnsureOnlyDisplay/EnsureActive applySettings calls.
    int resolution_apply_calls {0};  ///< Number of SettingsManager applySettings calls carrying a resolution.
    int direct_resolution_calls {0};  ///< Number of direct virtual display resolution updates.
    std::function<std::optional<ApplyResult>(int, const display_device::SingleDisplayConfiguration &)> on_apply;  ///< Optional topology apply hook.
    bool keep_pending {true};  ///< When true, a successful revert still leaves the saved record in place.
    bool pending_saved {false};  ///< True when the latest revert left a saved record.
    bool hdr_restored {false};  ///< True when redocking cleared the pending record.
    bool reject_resolution {false};  ///< Reject resolution changes while still accepting layout preparation.
    bool reset_virtual_resolution_on_revert {false};  ///< Simulate Windows dropping an active virtual display to 1366x768 on topology restore.
    int transient_revert_failures {0};  ///< Number of upcoming revert calls that return SwitchingTopologyFailed.
    bool drop_state_only_on_revert {false};  ///< Simulate libdisplaydevice clearing persistence without restoring the physical primary.
    bool apply_unavailable {false};  ///< Simulate ApiTemporarilyUnavailable on applySettings().
    std::optional<rational_t> reverted_virtual_refresh_rate;  ///< Optional refresh rate override applied when topology restore completes.
    mutable std::mutex mutex;  ///< Guards the device list and revert bookkeeping.
  };

  /**
   * @brief Stop the revert scheduler when a test ends.
   */
  class display_device_revert_guard_t {
  public:
    ~display_device_revert_guard_t() {
      display_device::test_reset_display_device();
    }
  };

  using namespace std::chrono_literals;

  /**
   * @brief Wait until the revert scheduler has stopped.
   * @return True when no retry remains scheduled.
   */
  bool wait_until_revert_stops() {
    for (int attempt {0}; attempt < 50 && display_device::test_revert_retry_is_scheduled(); ++attempt) {
      std::this_thread::sleep_for(5ms);
    }
    return !display_device::test_revert_retry_is_scheduled();
  }
}  // namespace

using namespace std::chrono_literals;

TEST(DisplayStreamMode, DistinguishesPrimaryExtendedAndOnlyDisplayChoices) {
  using enum display_device::stream_mode_e;
  display_device::EnumeratedDeviceList devices {active_display("main", true, 0), active_display("virtual", false, 1920)};
  EXPECT_EQ(display_device::select_stream_display(primary, devices, "virtual").device_id, "main");
  EXPECT_EQ(display_device::select_stream_display(extend, devices, "virtual").device_id, "virtual");
  EXPECT_EQ(display_device::select_stream_display(secondary, devices, "virtual").device_id, "virtual");
  EXPECT_EQ(display_device::select_stream_display(secondary, devices, "").reason, "secondary_display_unavailable");
  devices.push_back(active_display("other", false, -1920));
  EXPECT_EQ(display_device::select_stream_display(extend, devices, "virtual").device_id, "virtual");
  EXPECT_EQ(display_device::select_stream_display(secondary, devices, "virtual").reason, "other_displays_active");
  devices[1].m_info->m_origin_point = devices[0].m_info->m_origin_point;
  EXPECT_EQ(display_device::select_stream_display(extend, devices, "virtual").reason, "secondary_display_unavailable");
  devices.clear();
  EXPECT_EQ(display_device::select_stream_display(primary, devices, "").reason, "primary_display_unavailable");
}

TEST(DisplayStreamMode, CanPrepareAConfiguredDisplayThatWindowsHasNotActivated) {
  using enum display_device::stream_mode_e;
  const display_device::EnumeratedDeviceList devices {active_display("main", true, 0), {.m_device_id = "virtual"}};
  EXPECT_EQ(display_device::select_stream_display(extend, devices, "virtual").device_id, "virtual");
  EXPECT_EQ(display_device::select_stream_display(secondary, devices, "virtual").device_id, "virtual");
  EXPECT_TRUE(display_device::select_stream_display(extend, devices, "virtual").needs_activation);
}

TEST(DisplayStreamMode, AutomaticallySelectsOneVerifiedVirtualOutput) {
  using enum display_device::stream_mode_e;
  const display_device::EnumeratedDeviceList devices {active_display("main", true, 0), {.m_device_id = "mtt"}, {.m_device_id = "another"}};
  EXPECT_EQ(display_device::select_stream_display(extend, devices, "", {"mtt"}).device_id, "mtt");
  EXPECT_EQ(display_device::select_stream_display(secondary, devices, "main", {"mtt"}).device_id, "mtt");
  EXPECT_EQ(display_device::select_stream_display(extend, devices, "", {"mtt", "another"}).reason, "multiple_secondary_displays");
  EXPECT_EQ(display_device::select_stream_display(extend, devices, "mtt", {"mtt", "another"}).device_id, "mtt");
}

TEST(DisplayStreamMode, ExtendedModeActivatesVirtualDisplayAndRestoresOriginalLayout) {
  using enum display_device::stream_mode_e;
  [[maybe_unused]] const display_device_revert_guard_t guard;
  const auto persistence = display_device::test_make_watched_persistence();
  auto manager = std::make_unique<redock_settings_manager_t>(persistence);
  const display_device::EnumeratedDeviceList devices {active_display("main", true, 0), {.m_device_id = "virtual"}, active_display("physical", false, -1920)};
  manager->set_devices(devices);
  manager->set_keep_pending(false);
  display_device::test_install_settings_manager(std::move(manager), persistence);

  const auto target = display_device::select_stream_display(extend, devices, "", {"virtual"});
  auto claim = display_device::prepare_stream_display(extend, target);
  ASSERT_TRUE(claim);
  const auto extended = display_device::enumerate_devices();
  ASSERT_EQ(extended.size(), devices.size());
  EXPECT_EQ(extended.front(), devices.front());
  EXPECT_EQ(extended.back(), devices.back());
  EXPECT_TRUE(extended[1].m_info.has_value());
  claim.reset();
  EXPECT_EQ(display_device::enumerate_devices(), devices);
}

TEST(DisplayStreamMode, RemembersChangedVirtualDesktopResolutionAcrossSessionsAndRestart) {
  using enum display_device::stream_mode_e;
  const auto settings_file = std::filesystem::current_path() / std::format("virtual-display-resolution-{}.json", std::chrono::steady_clock::now().time_since_epoch().count());
  auto cleanup = util::fail_guard([&] {
    std::error_code error;
    std::filesystem::remove(settings_file, error);
  });
  [[maybe_unused]] const display_device_revert_guard_t guard;
  const display_device::EnumeratedDeviceList initial {active_display("main", true, 0), {.m_device_id = "virtual"}, {.m_device_id = "another"}};
  const auto install_manager = [&] {
    const auto persistence = display_device::test_make_watched_persistence();
    auto manager = std::make_unique<redock_settings_manager_t>(persistence);
    auto *instance = manager.get();
    manager->set_devices(initial);
    manager->set_keep_pending(false);
    display_device::test_install_settings_manager(std::move(manager), persistence, settings_file);
    return instance;
  };

  auto *manager = install_manager();
  const auto extended = display_device::select_stream_display(extend, initial, "virtual", {"virtual", "another"});
  auto claim = display_device::prepare_stream_display(extend, extended);
  ASSERT_TRUE(claim);
  auto active = display_device::enumerate_devices();
  ASSERT_TRUE(active[1].m_info);
  const resolution_t chosen {2560, 1600};
  active[1].m_info->m_resolution = chosen;
  manager->set_devices(active);
  claim.reset();
  EXPECT_EQ(display_device::enumerate_devices(), initial);
  EXPECT_TRUE(std::filesystem::is_regular_file(settings_file));

  display_device::test_reset_display_device();
  manager = install_manager();
  manager->set_reject_resolution(true);
  claim = display_device::prepare_stream_display(extend, extended);
  ASSERT_TRUE(claim);
  active = display_device::enumerate_devices();
  ASSERT_TRUE(active[1].m_info);
  EXPECT_EQ(active[1].m_info->m_resolution, (resolution_t {1366, 768}));
  claim.reset();

  manager->set_reject_resolution(false);
  claim = display_device::prepare_stream_display(extend, extended);
  ASSERT_TRUE(claim);
  active = display_device::enumerate_devices();
  ASSERT_TRUE(active[1].m_info);
  EXPECT_EQ(active[1].m_info->m_resolution, chosen);
  EXPECT_EQ(active[0], initial[0]);
  const resolution_t changed_again {1920, 1080};
  active[1].m_info->m_resolution = changed_again;
  manager->set_devices(active);
  display_device::revert_configuration();
  claim.reset();
  EXPECT_EQ(display_device::enumerate_devices(), initial);

  const auto only_virtual = display_device::select_stream_display(secondary, initial, "virtual", {"virtual", "another"});
  claim = display_device::prepare_stream_display(secondary, only_virtual);
  ASSERT_TRUE(claim);
  active = display_device::enumerate_devices();
  ASSERT_TRUE(active[1].m_info);
  EXPECT_EQ(active[1].m_info->m_resolution, changed_again);
  claim.reset();

  const auto other = display_device::select_stream_display(secondary, initial, "another", {"virtual", "another"});
  claim = display_device::prepare_stream_display(secondary, other);
  ASSERT_TRUE(claim);
  active = display_device::enumerate_devices();
  ASSERT_TRUE(active[2].m_info);
  EXPECT_EQ(active[2].m_info->m_resolution, (resolution_t {1366, 768}));
  claim.reset();
  EXPECT_EQ(display_device::enumerate_devices(), initial);
}

TEST(DisplayStreamMode, SecondaryModeAppliesVirtualResolutionDirectlyAndPreservesActiveVirtualResolutionOnRevert) {
  using enum display_device::stream_mode_e;
  const auto settings_file = std::filesystem::current_path() / std::format("virtual-display-direct-{}.json", std::chrono::steady_clock::now().time_since_epoch().count());
  auto cleanup = util::fail_guard([&] {
    std::error_code error;
    std::filesystem::remove(settings_file, error);
  });
  [[maybe_unused]] const display_device_revert_guard_t guard;

  const resolution_t preferred {2560, 1600};
  auto extended_virtual = active_display("virtual", false, 1920);
  extended_virtual.m_info->m_resolution = preferred;
  const display_device::EnumeratedDeviceList initial {active_display("main", true, 0), extended_virtual};

  const auto persistence = display_device::test_make_watched_persistence();
  auto manager = std::make_unique<redock_settings_manager_t>(persistence);
  auto *manager_ptr = manager.get();
  manager_ptr->set_devices(initial);
  manager_ptr->set_keep_pending(false);
  manager_ptr->set_reset_virtual_resolution_on_revert(true);
  display_device::test_install_settings_manager(
    std::move(manager),
    persistence,
    settings_file,
    [manager_ptr](const std::string &device_id, const resolution_t &resolution) {
      return manager_ptr->apply_virtual_resolution_direct(device_id, resolution);
    }
  );

  const auto target = display_device::select_stream_display(secondary, initial, "virtual", {"virtual"});
  auto claim = display_device::prepare_stream_display(secondary, target);
  ASSERT_TRUE(claim);
  const auto active = display_device::enumerate_devices();
  ASSERT_TRUE(active[1].m_info);
  EXPECT_EQ(active[1].m_info->m_resolution, preferred);
  EXPECT_EQ(manager_ptr->resolution_apply_count(), 0);
  EXPECT_EQ(manager_ptr->direct_resolution_count(), 1);

  claim.reset();
  const auto reverted = display_device::enumerate_devices();
  ASSERT_TRUE(reverted[1].m_info);
  EXPECT_EQ(reverted[1].m_info->m_resolution, preferred);
  EXPECT_EQ(manager_ptr->resolution_apply_count(), 0);
  EXPECT_EQ(manager_ptr->direct_resolution_count(), 2);
}

TEST(DisplayStreamMode, FailedExtensionRestoresLayoutAndReleasesCapture) {
  using enum display_device::stream_mode_e;
  [[maybe_unused]] const display_device_revert_guard_t guard;
  const auto persistence = display_device::test_make_watched_persistence();
  auto manager = std::make_unique<redock_settings_manager_t>(persistence);
  const display_device::EnumeratedDeviceList devices {active_display("main", true, 0), {.m_device_id = "virtual"}, active_display("physical", false, 1920)};
  manager->set_devices(devices);
  manager->set_keep_pending(false);
  display_device::test_install_settings_manager(std::move(manager), persistence);

  const auto target = display_device::select_stream_display(extend, devices, "", {"virtual"});
  EXPECT_FALSE(display_device::prepare_stream_display(extend, target));
  EXPECT_FALSE(display_device::stream_display_claimed());
  EXPECT_EQ(display_device::enumerate_devices(), devices);
}

TEST(DisplayStreamMode, OnlyDisplayRestoresLayoutWhenLastClaimIsReleased) {
  using enum display_device::stream_mode_e;
  [[maybe_unused]] const display_device_revert_guard_t guard;
  const auto persistence = display_device::test_make_watched_persistence();
  auto manager = std::make_unique<redock_settings_manager_t>(persistence);
  const display_device::EnumeratedDeviceList devices {active_display("main", true, 0), active_display("virtual", false, 1920)};
  manager->set_devices(devices);
  manager->set_keep_pending(false);
  display_device::test_install_settings_manager(std::move(manager), persistence);

  auto display = display_device::select_stream_display(extend, devices, "virtual");
  auto extension = display_device::prepare_stream_display(extend, display);
  ASSERT_TRUE(extension);
  EXPECT_EQ(display_device::enumerate_devices(), devices);
  EXPECT_FALSE(display_device::prepare_stream_display(secondary, display));
  extension.reset();

  auto only_display = display_device::prepare_stream_display(secondary, display);
  ASSERT_TRUE(only_display);
  ASSERT_FALSE(display_device::enumerate_devices().front().m_info);
  auto stream = only_display;
  only_display.reset();
  EXPECT_TRUE(display_device::stream_display_claimed());
  stream.reset();
  EXPECT_FALSE(display_device::stream_display_claimed());
  EXPECT_EQ(display_device::enumerate_devices(), devices);
}

TEST(DisplayDeviceRevert, CompletedRevertStopsTheRetryLoop) {
  [[maybe_unused]] const display_device_revert_guard_t guard;
  display_device::test_set_retry_interval(30ms);
  const auto persistence {display_device::test_make_watched_persistence()};
  auto manager {std::make_unique<redock_settings_manager_t>(persistence)};
  manager->set_keep_pending(false);
  auto *manager_ptr {manager.get()};
  display_device::test_install_settings_manager(std::move(manager), persistence);

  display_device::revert_configuration();

  const auto completed {manager_ptr->progress()};
  EXPECT_EQ(completed.revert_calls, 1);
  EXPECT_TRUE(completed.hdr_restored);
  EXPECT_TRUE(wait_until_revert_stops());
}

TEST(DisplayDeviceRevert, RedockRestoresPendingSettings) {
  [[maybe_unused]] const display_device_revert_guard_t guard;
  display_device::test_set_retry_interval(30ms);
  const auto persistence {display_device::test_make_watched_persistence()};
  auto manager {std::make_unique<redock_settings_manager_t>(persistence)};
  auto *manager_ptr {manager.get()};
  display_device::test_install_settings_manager(std::move(manager), persistence);

  display_device::revert_configuration();

  EXPECT_TRUE(display_device::test_revert_retry_is_scheduled());
  const auto pending {manager_ptr->progress()};
  EXPECT_EQ(pending.revert_calls, 1);
  EXPECT_TRUE(pending.pending_saved);
  EXPECT_FALSE(pending.hdr_restored);

  // The dock is still absent, so later checks must not treat the pending recovery as finished.
  std::this_thread::sleep_for(80ms);
  EXPECT_EQ(manager_ptr->progress().revert_calls, 1);
  EXPECT_TRUE(display_device::test_revert_retry_is_scheduled());

  manager_ptr->redock({
    {.m_device_id = "panel", .m_friendly_name = "Panel"},
    {.m_device_id = "dock", .m_friendly_name = "Dock"},
  });

  ASSERT_TRUE(manager_ptr->wait_for_hdr_restore(2s));
  EXPECT_GE(manager_ptr->progress().revert_calls, 2);
  EXPECT_TRUE(wait_until_revert_stops());
}

#ifdef __APPLE__
TEST(DisplayStreamMode, MacosExtendCreatesAndReleasesVirtualDisplayClaim) {
  using enum display_device::stream_mode_e;
  if (!platf::macos::virtual_display::is_available()) {
    GTEST_SKIP() << "CGVirtualDisplay is unavailable in this environment.";
  }

  platf::macos::virtual_display::disable();
  auto cleanup = util::fail_guard([] {
    platf::macos::virtual_display::disable();
  });

  const auto targets = display_device::enumerate_mttvdd_targets();
  ASSERT_TRUE(targets.contains(std::string {platf::macos::virtual_display::VIRTUAL_DISPLAY_ID}));

  const display_device::EnumeratedDeviceList devices {
    active_display("main", true, 0),
    display_device::EnumeratedDevice {
      .m_device_id = std::string {platf::macos::virtual_display::VIRTUAL_DISPLAY_ID},
      .m_display_name = {},
      .m_friendly_name = "SideLantern Virtual Display",
      .m_info = std::nullopt,
    },
  };
  const auto selected = display_device::select_stream_display(extend, devices, "", targets);
  EXPECT_TRUE(selected.reason.empty());
  EXPECT_EQ(selected.device_id, platf::macos::virtual_display::VIRTUAL_DISPLAY_ID);
  EXPECT_TRUE(selected.needs_activation);

  auto claim = display_device::prepare_stream_display(extend, selected);
  ASSERT_TRUE(claim);
  EXPECT_TRUE(display_device::stream_display_claimed());
  const auto active_id = platf::macos::virtual_display::active_display_id();
  ASSERT_TRUE(active_id.has_value());
  EXPECT_EQ(display_device::map_output_name(selected.device_id), std::to_string(*active_id));

  claim.reset();
  EXPECT_FALSE(display_device::stream_display_claimed());
  EXPECT_FALSE(platf::macos::virtual_display::active_display_id().has_value());
  EXPECT_TRUE(display_device::map_output_name(selected.device_id).empty());
}
#endif

TEST(VirtualDisplayControl, VirtualDisplayStateNameCoversAllStates) {
  using enum display_device::virtual_display_state_e;
  EXPECT_EQ(display_device::virtual_display_state_name(unavailable), "unavailable");
  EXPECT_EQ(display_device::virtual_display_state_name(ready), "ready");
  EXPECT_EQ(display_device::virtual_display_state_name(active), "active");
  EXPECT_EQ(display_device::virtual_display_state_name(multiple_targets), "multiple_targets");
  EXPECT_EQ(display_device::virtual_display_state_name(primary_or_sole), "primary_or_sole");
  EXPECT_EQ(display_device::virtual_display_state_name(mirrored), "mirrored");
}

TEST(VirtualDisplayControl, NormalizeVirtualDisplayModesFiltersDeduplicatesAndSorts) {
  using mode_t = display_device::virtual_display_mode_t;
  const std::vector<mode_t> raw {
    {2560, 1440, 120},
    {1920, 1080, 60},
    {0, 1080, 60},
    {1920, 0, 60},
    {1920, 1080, 1},
    {1920, 1080, 120},
    {2560, 1440, 120},
    {1920, 1200, 60},
    {1920, 1080, 60},
  };
  const std::vector<mode_t> expected {
    {1920, 1080, 60},
    {1920, 1080, 120},
    {1920, 1200, 60},
    {2560, 1440, 120},
  };
  EXPECT_EQ(display_device::normalize_virtual_display_modes(raw), expected);
}

TEST(VirtualDisplayControl, SelectVirtualDisplayModeMatchesExactOrHighestRefreshRate) {
  using mode_t = display_device::virtual_display_mode_t;
  const std::vector<mode_t> supported {
    {1920, 1080, 60},
    {1920, 1080, 120},
    {1920, 1080, 144},
    {2560, 1600, 90},
  };

  EXPECT_EQ(display_device::select_virtual_display_mode(supported, 1920, 1080, 120), (mode_t {1920, 1080, 120}));
  EXPECT_EQ(display_device::select_virtual_display_mode(supported, 1920, 1080, std::nullopt), (mode_t {1920, 1080, 144}));
  EXPECT_EQ(display_device::select_virtual_display_mode(supported, 2560, 1600, std::nullopt), (mode_t {2560, 1600, 90}));
  EXPECT_FALSE(display_device::select_virtual_display_mode(supported, 1920, 1080, 165).has_value());
  EXPECT_FALSE(display_device::select_virtual_display_mode(supported, 3840, 2160, std::nullopt).has_value());
  EXPECT_FALSE(display_device::select_virtual_display_mode(supported, 0, 1080, 60).has_value());
  EXPECT_FALSE(display_device::select_virtual_display_mode(supported, 1920, 1080, 1).has_value());
}

TEST(VirtualDisplayControl, EvaluateVirtualDisplayStatusHandlesDriverAndTopologyStates) {
  using enum display_device::virtual_display_state_e;
  using mode_t = display_device::virtual_display_mode_t;

  const auto no_driver = display_device::evaluate_virtual_display_status({}, {}, {}, {}, std::nullopt, false);
  EXPECT_FALSE(no_driver.available);
  EXPECT_FALSE(no_driver.detected);
  EXPECT_FALSE(no_driver.controllable);
  EXPECT_FALSE(no_driver.enabled);
  EXPECT_EQ(no_driver.state, unavailable);

  const auto driver_only = display_device::evaluate_virtual_display_status({}, {}, {}, {}, std::nullopt, true);
  EXPECT_FALSE(driver_only.available);
  EXPECT_TRUE(driver_only.detected);
  EXPECT_FALSE(driver_only.controllable);
  EXPECT_EQ(driver_only.state, unavailable);

  const display_device::EnumeratedDeviceList detached_devices {
    active_display("main", true, 0),
    {.m_device_id = "{vdd-1}", .m_display_name = {}, .m_friendly_name = "Virtual Display"},
  };
  const auto ready_status = display_device::evaluate_virtual_display_status(detached_devices, {"{vdd-1}"}, {}, {}, std::nullopt, true);
  EXPECT_TRUE(ready_status.available);
  EXPECT_TRUE(ready_status.detected);
  EXPECT_TRUE(ready_status.controllable);
  EXPECT_FALSE(ready_status.enabled);
  EXPECT_EQ(ready_status.state, ready);
  EXPECT_EQ(ready_status.output_id, "{vdd-1}");
  EXPECT_TRUE(ready_status.modes.empty());

  const display_device::EnumeratedDeviceList no_active_devices {
    {.m_device_id = "{vdd-1}", .m_display_name = {}, .m_friendly_name = "Virtual Display"},
  };
  const auto no_active_status = display_device::evaluate_virtual_display_status(no_active_devices, {"{vdd-1}"}, {}, {}, std::nullopt, true);
  EXPECT_TRUE(no_active_status.available);
  EXPECT_FALSE(no_active_status.controllable);
  EXPECT_EQ(no_active_status.state, unavailable);

  auto extended_vdd = active_display("{vdd-1}", false, 1920);
  extended_vdd.m_display_name = R"(\\.\DISPLAY2)";
  extended_vdd.m_info->m_resolution = {2560, 1440};
  extended_vdd.m_info->m_refresh_rate = display_device::Rational {120000, 1000};
  const display_device::EnumeratedDeviceList active_devices {
    active_display("main", true, 0),
    extended_vdd,
  };
  const auto active_status = display_device::evaluate_virtual_display_status(
    active_devices,
    {"{vdd-1}"},
    {},
    {{2560, 1440, 120}, {1920, 1080, 60}, {2560, 1440, 120}},
    std::nullopt,
    true
  );
  EXPECT_TRUE(active_status.available);
  EXPECT_TRUE(active_status.controllable);
  EXPECT_TRUE(active_status.enabled);
  EXPECT_EQ(active_status.state, active);
  EXPECT_EQ(active_status.output_id, "{vdd-1}");
  EXPECT_EQ(active_status.display_name, R"(\\.\DISPLAY2)");
  EXPECT_EQ(active_status.current_mode, (mode_t {2560, 1440, 120}));
  ASSERT_EQ(active_status.modes.size(), 2U);
  EXPECT_EQ(active_status.modes[0], (mode_t {1920, 1080, 60}));
  EXPECT_EQ(active_status.modes[1], (mode_t {2560, 1440, 120}));

  auto primary_vdd = active_display("{vdd-1}", true, 0);
  const auto primary_status = display_device::evaluate_virtual_display_status(
    {primary_vdd, active_display("secondary", false, 1920)},
    {"{vdd-1}"},
    {},
    {},
    mode_t {1920, 1080, 60},
    true
  );
  EXPECT_TRUE(primary_status.available);
  EXPECT_FALSE(primary_status.controllable);
  EXPECT_TRUE(primary_status.enabled);
  EXPECT_EQ(primary_status.state, primary_or_sole);
  EXPECT_EQ(primary_status.current_mode, (mode_t {1920, 1080, 60}));

  auto sole_vdd = active_display("{vdd-1}", false, 0);
  const auto sole_status = display_device::evaluate_virtual_display_status({sole_vdd}, {"{vdd-1}"}, {}, {}, std::nullopt, true);
  EXPECT_FALSE(sole_status.controllable);
  EXPECT_EQ(sole_status.state, primary_or_sole);

  auto mirrored_vdd = active_display("{vdd-1}", false, 0);
  const auto mirrored_status = display_device::evaluate_virtual_display_status(
    {active_display("main", true, 0), mirrored_vdd},
    {"{vdd-1}"},
    {},
    {},
    std::nullopt,
    true
  );
  EXPECT_FALSE(mirrored_status.controllable);
  EXPECT_TRUE(mirrored_status.enabled);
  EXPECT_EQ(mirrored_status.state, mirrored);

  const display_device::EnumeratedDeviceList distinct_multi {
    active_display("main", true, 0),
    {.m_device_id = "{vdd-1}"},
    active_display("{vdd-2}", false, 1920),
  };
  const auto ambiguous = display_device::evaluate_virtual_display_status(distinct_multi, {"{vdd-1}", "{vdd-2}"}, {}, {}, std::nullopt, true);
  EXPECT_TRUE(ambiguous.available);
  EXPECT_FALSE(ambiguous.controllable);
  EXPECT_TRUE(ambiguous.enabled);
  EXPECT_EQ(ambiguous.state, multiple_targets);
  EXPECT_TRUE(ambiguous.output_id.empty());

  const auto disambiguated = display_device::evaluate_virtual_display_status(distinct_multi, {"{vdd-1}", "{vdd-2}"}, "{VDD-2}", {{1920, 1080, 60}}, mode_t {1920, 1080, 60}, true);
  EXPECT_TRUE(disambiguated.available);
  EXPECT_TRUE(disambiguated.controllable);
  EXPECT_TRUE(disambiguated.enabled);
  EXPECT_EQ(disambiguated.state, active);
  EXPECT_EQ(disambiguated.output_id, "{vdd-2}");
}

TEST(VirtualDisplayControl, CheckVirtualDisplayMutationGuardBlocksStreamAndPendingRevertRaces) {
  display_device::virtual_display_status_t active_status;
  active_status.available = true;
  active_status.controllable = true;
  active_status.detected = true;
  active_status.enabled = true;
  active_status.state = display_device::virtual_display_state_e::active;
  active_status.output_id = "{5eb52002-659f-5729-bdd8-9cdc4efd1bf5}";
  active_status.display_name = R"(\\.\DISPLAY2)";

  display_device::virtual_display_status_t ready_status = active_status;
  ready_status.enabled = false;
  ready_status.state = display_device::virtual_display_state_e::ready;
  ready_status.display_name.clear();

  const auto claimed = display_device::check_virtual_display_mutation_guard(
    {.enabled = true},
    ready_status,
    {},
    false,
    {},
    true,
    false
  );
  ASSERT_TRUE(claimed.has_value());
  EXPECT_EQ(claimed->http_status, 409);
  EXPECT_EQ(claimed->error, "stream_active");

  // Plain Moonlight stream with active display-device persistence must block topology changes.
  const auto mid_stream_enable = display_device::check_virtual_display_mutation_guard(
    {.enabled = true},
    ready_status,
    {},
    true,
    R"(\\.\DISPLAY1)",
    false,
    true
  );
  ASSERT_TRUE(mid_stream_enable.has_value());
  EXPECT_EQ(mid_stream_enable->http_status, 409);
  EXPECT_EQ(mid_stream_enable->error, "stream_active");

  const auto mid_stream_disable = display_device::check_virtual_display_mutation_guard(
    {.enabled = false},
    active_status,
    {},
    true,
    R"(\\.\DISPLAY1)",
    false,
    true
  );
  ASSERT_TRUE(mid_stream_disable.has_value());
  EXPECT_EQ(mid_stream_disable->http_status, 409);
  EXPECT_EQ(mid_stream_disable->error, "stream_active");

  // Disabling while streaming on the virtual display is blocked whether matched by capture output, output_id, or display_name.
  const auto matched_capture = display_device::check_virtual_display_mutation_guard(
    {.enabled = false},
    active_status,
    {},
    true,
    R"(\\.\display2)",
    false,
    false
  );
  ASSERT_TRUE(matched_capture.has_value());
  EXPECT_EQ(matched_capture->http_status, 409);
  EXPECT_EQ(matched_capture->error, "stream_active");

  const auto matched_output_id = display_device::check_virtual_display_mutation_guard(
    {.enabled = false},
    active_status,
    "{5EB52002-659F-5729-BDD8-9CDC4EFD1BF5}",
    true,
    {},
    false,
    false
  );
  ASSERT_TRUE(matched_output_id.has_value());
  EXPECT_EQ(matched_output_id->http_status, 409);
  EXPECT_EQ(matched_output_id->error, "stream_active");

  const auto matched_configured_display_name = display_device::check_virtual_display_mutation_guard(
    {.enabled = false},
    active_status,
    R"(\\.\display2)",
    true,
    {},
    false,
    false
  );
  ASSERT_TRUE(matched_configured_display_name.has_value());
  EXPECT_EQ(matched_configured_display_name->http_status, 409);
  EXPECT_EQ(matched_configured_display_name->error, "stream_active");

  // Streaming a different display with no pending restores does not block disabling the unused virtual display.
  EXPECT_FALSE(display_device::check_virtual_display_mutation_guard({.enabled = false}, active_status, {}, true, R"(\\.\DISPLAY1)", false, false).has_value());

  // Idle host with an unresolved pending revert must abort rather than race with the scheduled revert.
  const auto pending_revert = display_device::check_virtual_display_mutation_guard(
    {.enabled = true},
    ready_status,
    {},
    false,
    {},
    false,
    true
  );
  ASSERT_TRUE(pending_revert.has_value());
  EXPECT_EQ(pending_revert->http_status, 400);
  EXPECT_EQ(pending_revert->error, "display_revert_pending");

  EXPECT_FALSE(display_device::check_virtual_display_mutation_guard({.enabled = true}, ready_status, {}, false, {}, false, false).has_value());
}

TEST(VirtualDisplayControl, WindowsRuntimeApiRespectsPlatformAndStreamClaim) {
#ifdef _WIN32
  const auto invalid = display_device::set_windows_virtual_display({.enabled = true, .width = 1920});
  EXPECT_FALSE(invalid.ok);
  EXPECT_EQ(invalid.http_status, 400);
  EXPECT_EQ(invalid.error, "invalid_mode");

  auto claim = display_device::prepare_stream_display(
    display_device::stream_mode_e::primary,
    {.device_id = "main", .display_name = "main"}
  );
  ASSERT_TRUE(claim);
  const auto blocked = display_device::set_windows_virtual_display({.enabled = false});
  EXPECT_FALSE(blocked.ok);
  EXPECT_EQ(blocked.http_status, 409);
  EXPECT_EQ(blocked.error, "stream_active");
#else
  const auto status = display_device::windows_virtual_display_status();
  EXPECT_FALSE(status.available);
  EXPECT_FALSE(status.controllable);
  const auto result = display_device::set_windows_virtual_display({.enabled = true});
  EXPECT_FALSE(result.ok);
  EXPECT_EQ(result.http_status, 400);
  EXPECT_EQ(result.error, "unsupported");
#endif
}

TEST(DisplayStreamMode, SelectStreamDisplayPopulatesCurrentResolutionAndVirtualFlag) {
  using enum display_device::stream_mode_e;
  auto main = active_display("main", true, 0);
  main.m_info->m_resolution = {3840, 2160};
  auto vdd = active_display("vdd", false, 3840);
  vdd.m_info->m_resolution = {2560, 1440};

  const display_device::EnumeratedDeviceList active_devices {main, vdd};
  const auto primary_target = display_device::select_stream_display(primary, active_devices, "", {"vdd"});
  EXPECT_TRUE(primary_target.reason.empty());
  EXPECT_FALSE(primary_target.is_mttvdd);
  EXPECT_EQ(primary_target.current_resolution, (resolution_t {3840, 2160}));

  const auto extend_target = display_device::select_stream_display(extend, active_devices, "", {"vdd"});
  EXPECT_TRUE(extend_target.reason.empty());
  EXPECT_TRUE(extend_target.is_mttvdd);
  EXPECT_EQ(extend_target.current_resolution, (resolution_t {2560, 1440}));

  const display_device::EnumeratedDeviceList inactive_devices {main, {.m_device_id = "vdd"}};
  const auto inactive_target = display_device::select_stream_display(extend, inactive_devices, "", {"vdd"});
  EXPECT_TRUE(inactive_target.reason.empty());
  EXPECT_TRUE(inactive_target.is_mttvdd);
  EXPECT_TRUE(inactive_target.needs_activation);
  EXPECT_FALSE(inactive_target.current_resolution.has_value());
}

TEST(VirtualDisplayControl, SelectNearestVirtualDisplayModeExactRefreshAndFallback) {
  using mode_t = display_device::virtual_display_mode_t;
  const std::vector<mode_t> supported {
    {320, 240, 60},
    {1080, 2340, 60},
    {1080, 2400, 60},
    {1280, 720, 60},
    {1280, 720, 120},
    {1920, 1080, 30},
    {1920, 1080, 60},
    {1920, 1080, 120},
    {2340, 1080, 60},
    {2400, 1080, 60},
    {2560, 1440, 60},
    {2560, 1440, 144},
    {3840, 2160, 60},
    {3840, 2160, 120},
  };

  EXPECT_FALSE(display_device::select_nearest_virtual_display_mode(supported, 0, 1080, 60).has_value());
  EXPECT_FALSE(display_device::select_nearest_virtual_display_mode(supported, -1920, 1080, 60).has_value());
  EXPECT_FALSE(display_device::select_nearest_virtual_display_mode(supported, 1, 1, 60).has_value());
  EXPECT_FALSE(display_device::select_nearest_virtual_display_mode({}, 1920, 1080, 60).has_value());

  // Exact match (odd dimensions normalized down to even pixels).
  EXPECT_EQ(display_device::select_nearest_virtual_display_mode(supported, 1921, 1081, 60), (mode_t {1920, 1080, 60}));
  // Refresh rate preference: exact > smallest >= req_fps > highest < req_fps; non-positive picks highest.
  EXPECT_EQ(display_device::select_nearest_virtual_display_mode(supported, 1920, 1080, 90), (mode_t {1920, 1080, 120}));
  EXPECT_EQ(display_device::select_nearest_virtual_display_mode(supported, 1920, 1080, 165), (mode_t {1920, 1080, 120}));
  EXPECT_EQ(display_device::select_nearest_virtual_display_mode(supported, 1920, 1080, 0), (mode_t {1920, 1080, 120}));
  EXPECT_EQ(display_device::select_nearest_virtual_display_mode(supported, 2560, 1440, 120), (mode_t {2560, 1440, 144}));

  // Aspect tolerance bucket (< 0.03): compare 2340x1080 vs 2400x1080 by pixel scale error.
  EXPECT_EQ(display_device::select_nearest_virtual_display_mode(supported, 2380, 1080, 60), (mode_t {2400, 1080, 60}));
  EXPECT_EQ(display_device::select_nearest_virtual_display_mode(supported, 2350, 1080, 60), (mode_t {2340, 1080, 60}));

  // Non-standard 16:9 request picks nearest 16:9 mode by pixel scale instead of falling back to tiny modes.
  EXPECT_EQ(display_device::select_nearest_virtual_display_mode(supported, 2000, 1125, 60), (mode_t {1920, 1080, 60}));
  EXPECT_EQ(display_device::select_nearest_virtual_display_mode(supported, 3200, 1800, 60), (mode_t {3840, 2160, 60}));

  // Orientation filtering picks portrait mode for portrait request and excludes modes smaller than 640x360 on long/short edges.
  EXPECT_EQ(display_device::select_nearest_virtual_display_mode(supported, 1080, 2400, 60), (mode_t {1080, 2400, 60}));
  EXPECT_FALSE(display_device::select_nearest_virtual_display_mode({{320, 240, 60}}, 640, 480, 60).has_value());
  EXPECT_EQ(display_device::select_nearest_virtual_display_mode({{540, 960, 60}}, 1080, 1920, 60), (mode_t {540, 960, 60}));
  EXPECT_FALSE(display_device::select_nearest_virtual_display_mode({{350, 700, 60}}, 1080, 1920, 60).has_value());

  // Equal log-area distance (exact 0.25x vs 4.0x area) prefers supersampling over downscaling.
  const std::vector<mode_t> tied_scale {
    {960, 540, 60},
    {3840, 2160, 60},
  };
  EXPECT_EQ(display_device::select_nearest_virtual_display_mode(tied_scale, 1920, 1080, 60), (mode_t {3840, 2160, 60}));
}

TEST(DisplayStreamMode, MttvddAutoResolutionCoversActiveAndInactiveExtendAndSecondaryPaths) {
  using enum display_device::stream_mode_e;
  using mode_t = display_device::virtual_display_mode_t;
  const auto settings_file = std::filesystem::current_path() / std::format("virtual-display-auto-{}.json", std::chrono::steady_clock::now().time_since_epoch().count());
  const std::string saved_pref = "{\n  \"virtual\": [2560, 1600]\n}\n";
  auto write_pref = [&](const std::string &content) {
    std::ofstream out {settings_file, std::ios::binary | std::ios::trunc};
    out << content;
  };
  auto read_pref = [&] {
    std::ifstream in {settings_file, std::ios::binary};
    std::ostringstream buf;
    buf << in.rdbuf();
    return buf.str();
  };
  auto cleanup = util::fail_guard([&] {
    std::error_code error;
    std::filesystem::remove(settings_file, error);
  });
  [[maybe_unused]] const display_device_revert_guard_t guard;

  const std::vector<mode_t> live_modes {
    {1280, 720, 60},
    {1920, 1080, 60},
    {1920, 1080, 120},
    {2560, 1440, 60},
    {2560, 1600, 60},
    {3840, 2160, 60},
    {3840, 2160, 120},
  };

  auto install = [&](const display_device::EnumeratedDeviceList &initial, mode_t &live_current, std::vector<std::pair<resolution_t, std::optional<unsigned int>>> &applied_modes, std::vector<std::optional<std::pair<std::string, resolution_t>>> &hints) {
    display_device::test_reset_display_device();
    const auto persistence = display_device::test_make_watched_persistence();
    auto manager = std::make_unique<redock_settings_manager_t>(persistence);
    auto *manager_ptr = manager.get();
    manager_ptr->set_devices(initial);
    manager_ptr->set_keep_pending(false);
    display_device::test_install_settings_manager(std::move(manager), persistence, settings_file);
    display_device::test_set_virtual_display_hooks(
      [&live_current, &live_modes](const std::string &, std::optional<mode_t> &current_out) {
        current_out = live_current;
        return live_modes;
      },
      [manager_ptr, &live_current, &applied_modes](const std::string &device_id, const resolution_t &res, std::optional<unsigned int> fps) {
        applied_modes.emplace_back(res, fps);
        live_current = {res.m_width, res.m_height, fps.value_or(live_current.refresh_rate)};
        return manager_ptr->apply_virtual_resolution_direct(device_id, res);
      },
      [&hints](std::optional<std::pair<std::string, resolution_t>> hint) {
        hints.push_back(std::move(hint));
      }
    );
    return manager_ptr;
  };

  // Path 1: secondary + inactive MttVDD passes resolution hint, applies nearest 4K mode, detaches on exit, preserves saved pref unless user changes mode.
  {
    write_pref(saved_pref);
    auto main = active_display("main", true, 0);
    main.m_info->m_resolution = {1920, 1080};
    const display_device::EnumeratedDeviceList initial {main, {.m_device_id = "virtual"}};
    mode_t live_current {1366, 768, 60};
    std::vector<std::pair<resolution_t, std::optional<unsigned int>>> applied_modes;
    std::vector<std::optional<std::pair<std::string, resolution_t>>> hints;
    auto *manager_ptr = install(initial, live_current, applied_modes, hints);

    const auto target = display_device::select_stream_display(secondary, initial, "", {"virtual"});
    auto claim = display_device::prepare_stream_display(secondary, target, display_device::stream_request_mode_t {3840, 2160, 60, std::nullopt});
    ASSERT_TRUE(claim);
    ASSERT_FALSE(hints.empty());
    ASSERT_TRUE(hints.front().has_value());
    EXPECT_EQ(hints.front()->second, (resolution_t {3840, 2160}));
    EXPECT_FALSE(hints.back().has_value());
    ASSERT_EQ(applied_modes.size(), 1U);
    EXPECT_EQ(applied_modes[0].first, (resolution_t {3840, 2160}));
    EXPECT_EQ(applied_modes[0].second, 60U);
    EXPECT_EQ(manager_ptr->resolution_apply_count(), 0);

    claim.reset();
    EXPECT_EQ(display_device::enumerate_devices(), initial);
    EXPECT_EQ(read_pref(), saved_pref);
  }

  // Path 1b: temporarily activated MttVDD records virtual_display_resolutions.json ONLY when user manually changes resolution mid-stream.
  {
    write_pref(saved_pref);
    auto main = active_display("main", true, 0);
    const display_device::EnumeratedDeviceList initial {main, {.m_device_id = "virtual"}};
    mode_t live_current {1366, 768, 60};
    std::vector<std::pair<resolution_t, std::optional<unsigned int>>> applied_modes;
    std::vector<std::optional<std::pair<std::string, resolution_t>>> hints;
    auto *manager_ptr = install(initial, live_current, applied_modes, hints);

    const auto target = display_device::select_stream_display(secondary, initial, "", {"virtual"});
    auto claim = display_device::prepare_stream_display(secondary, target, display_device::stream_request_mode_t {1280, 720, 60, std::nullopt});
    ASSERT_TRUE(claim);
    auto active = display_device::enumerate_devices();
    ASSERT_TRUE(active[1].m_info);
    active[1].m_info->m_resolution = {1920, 1080};
    manager_ptr->set_devices(active);
    claim.reset();
    EXPECT_NE(read_pref().find("1920"), std::string::npos);
  }

  // Path 2: secondary + already-active MttVDD captures & restores previous resolution and refresh rate without touching saved pref.
  {
    write_pref(saved_pref);
    auto main = active_display("main", true, 0);
    main.m_info->m_resolution = {1920, 1080};
    auto vdd = active_display("virtual", false, 1920);
    vdd.m_info->m_resolution = {1920, 1080};
    vdd.m_info->m_refresh_rate = rational_t {60, 1};
    const display_device::EnumeratedDeviceList initial {main, vdd};
    mode_t live_current {1920, 1080, 60};
    std::vector<std::pair<resolution_t, std::optional<unsigned int>>> applied_modes;
    std::vector<std::optional<std::pair<std::string, resolution_t>>> hints;
    install(initial, live_current, applied_modes, hints);

    const auto target = display_device::select_stream_display(secondary, initial, "", {"virtual"});
    auto claim = display_device::prepare_stream_display(secondary, target, display_device::stream_request_mode_t {3840, 2160, 120, std::nullopt});
    ASSERT_TRUE(claim);
    ASSERT_FALSE(hints.empty());
    ASSERT_TRUE(hints.front().has_value());
    EXPECT_EQ(hints.front()->second, (resolution_t {3840, 2160}));
    ASSERT_EQ(applied_modes.size(), 1U);
    EXPECT_EQ(applied_modes[0].first, (resolution_t {3840, 2160}));
    EXPECT_EQ(applied_modes[0].second, 120U);

    claim.reset();
    ASSERT_EQ(applied_modes.size(), 2U);
    EXPECT_EQ(applied_modes[1].first, (resolution_t {1920, 1080}));
    EXPECT_EQ(applied_modes[1].second, 60U);
    EXPECT_EQ(read_pref(), saved_pref);
  }

  // Path 3: extend + already-active MttVDD resizes in place without touching Primary, restores resolution & refresh rate on exit, preserves saved pref.
  {
    write_pref(saved_pref);
    auto main = active_display("main", true, 0);
    main.m_info->m_resolution = {2560, 1440};
    auto vdd = active_display("virtual", false, 2560);
    vdd.m_info->m_resolution = {1920, 1080};
    vdd.m_info->m_refresh_rate = rational_t {60, 1};
    const display_device::EnumeratedDeviceList initial {main, vdd};
    mode_t live_current {1920, 1080, 60};
    std::vector<std::pair<resolution_t, std::optional<unsigned int>>> applied_modes;
    std::vector<std::optional<std::pair<std::string, resolution_t>>> hints;
    install(initial, live_current, applied_modes, hints);

    const auto target = display_device::select_stream_display(extend, initial, "", {"virtual"});
    auto claim = display_device::prepare_stream_display(extend, target, display_device::stream_request_mode_t {1920, 1080, 120, std::nullopt});
    ASSERT_TRUE(claim);
    EXPECT_TRUE(hints.empty());
    ASSERT_EQ(applied_modes.size(), 1U);
    EXPECT_EQ(applied_modes[0].first, (resolution_t {1920, 1080}));
    EXPECT_EQ(applied_modes[0].second, 120U);
    EXPECT_EQ(display_device::enumerate_devices().front(), main);

    claim.reset();
    ASSERT_EQ(applied_modes.size(), 2U);
    EXPECT_EQ(applied_modes[1].first, (resolution_t {1920, 1080}));
    EXPECT_EQ(applied_modes[1].second, 60U);
    EXPECT_EQ(read_pref(), saved_pref);
  }

  // Path 4: extend + inactive MttVDD prefers client requested_mode, falls back to saved pref when requested_mode is absent, and detaches on exit.
  {
    write_pref(saved_pref);
    auto main = active_display("main", true, 0);
    const display_device::EnumeratedDeviceList initial {main, {.m_device_id = "virtual"}};
    mode_t live_current {1366, 768, 60};
    std::vector<std::pair<resolution_t, std::optional<unsigned int>>> applied_modes;
    std::vector<std::optional<std::pair<std::string, resolution_t>>> hints;
    install(initial, live_current, applied_modes, hints);

    const auto target = display_device::select_stream_display(extend, initial, "", {"virtual"});
    auto claim = display_device::prepare_stream_display(extend, target, display_device::stream_request_mode_t {3840, 2160, 60, std::nullopt});
    ASSERT_TRUE(claim);
    ASSERT_EQ(applied_modes.size(), 1U);
    EXPECT_EQ(applied_modes[0].first, (resolution_t {3840, 2160}));
    EXPECT_EQ(applied_modes[0].second, 60U);
    claim.reset();
    EXPECT_EQ(display_device::enumerate_devices(), initial);
    EXPECT_EQ(read_pref(), saved_pref);

    applied_modes.clear();
    live_current = {1366, 768, 60};
    claim = display_device::prepare_stream_display(extend, target, std::nullopt);
    ASSERT_TRUE(claim);
    ASSERT_EQ(applied_modes.size(), 1U);
    EXPECT_EQ(applied_modes[0].first, (resolution_t {2560, 1600}));
    claim.reset();
    EXPECT_EQ(display_device::enumerate_devices(), initial);
    EXPECT_EQ(read_pref(), saved_pref);
  }

  // Safety invariant: physical displays are never auto-resized or given resolution hints.
  {
    auto main = active_display("main", true, 0);
    main.m_info->m_resolution = {1920, 1080};
    auto physical = active_display("physical", false, 1920);
    physical.m_info->m_resolution = {2560, 1440};
    const display_device::EnumeratedDeviceList initial {main, physical};
    mode_t live_current {2560, 1440, 60};
    std::vector<std::pair<resolution_t, std::optional<unsigned int>>> applied_modes;
    std::vector<std::optional<std::pair<std::string, resolution_t>>> hints;
    auto *manager_ptr = install(initial, live_current, applied_modes, hints);

    const auto extend_physical = display_device::select_stream_display(extend, initial, "physical", {"virtual"});
    ASSERT_FALSE(extend_physical.is_mttvdd);
    auto claim = display_device::prepare_stream_display(extend, extend_physical, display_device::stream_request_mode_t {3840, 2160, 120, std::nullopt});
    ASSERT_TRUE(claim);
    EXPECT_TRUE(applied_modes.empty());
    EXPECT_TRUE(hints.empty());
    EXPECT_EQ(manager_ptr->resolution_apply_count(), 0);
    claim.reset();

    const auto secondary_physical = display_device::select_stream_display(secondary, initial, "physical", {"virtual"});
    ASSERT_FALSE(secondary_physical.is_mttvdd);
    claim = display_device::prepare_stream_display(secondary, secondary_physical, display_device::stream_request_mode_t {3840, 2160, 120, std::nullopt});
    ASSERT_TRUE(claim);
    EXPECT_TRUE(applied_modes.empty());
    EXPECT_TRUE(hints.empty());
    EXPECT_EQ(manager_ptr->resolution_apply_count(), 0);
    claim.reset();
  }
}

TEST(DisplayStreamMode, MttvddRefreshRateSwitchAndUnknownCurrentRate) {
  using enum display_device::stream_mode_e;
  using mode_t = display_device::virtual_display_mode_t;
  [[maybe_unused]] const display_device_revert_guard_t guard;

  const std::vector<mode_t> live_modes {
    {3840, 2160, 60},
    {3840, 2160, 120},
  };

  auto install = [&](const display_device::EnumeratedDeviceList &initial, std::optional<mode_t> &live_current, std::vector<std::pair<resolution_t, std::optional<unsigned int>>> &applied_modes) {
    display_device::test_reset_display_device();
    const auto persistence = display_device::test_make_watched_persistence();
    auto manager = std::make_unique<redock_settings_manager_t>(persistence);
    auto *manager_ptr = manager.get();
    manager_ptr->set_devices(initial);
    manager_ptr->set_keep_pending(false);
    display_device::test_install_settings_manager(std::move(manager), persistence);
    display_device::test_set_virtual_display_hooks(
      [&live_current, &live_modes](const std::string &, std::optional<mode_t> &current_out) {
        current_out = live_current;
        return live_modes;
      },
      [manager_ptr, &live_current, &applied_modes](const std::string &device_id, const resolution_t &res, std::optional<unsigned int> fps) {
        applied_modes.emplace_back(res, fps);
        if (live_current) {
          live_current = {res.m_width, res.m_height, fps.value_or(live_current->refresh_rate)};
        }
        return manager_ptr->apply_virtual_resolution_direct(device_id, res);
      }
    );
    return manager_ptr;
  };

  // Same resolution (3840x2160) with different refresh rate (60 -> 120) must apply and restore.
  {
    auto main = active_display("main", true, 0);
    main.m_info->m_resolution = {1920, 1080};
    auto vdd = active_display("virtual", false, 1920);
    vdd.m_info->m_resolution = {3840, 2160};
    vdd.m_info->m_refresh_rate = rational_t {60, 1};
    const display_device::EnumeratedDeviceList initial {main, vdd};
    std::optional<mode_t> live_current = mode_t {3840, 2160, 60};
    std::vector<std::pair<resolution_t, std::optional<unsigned int>>> applied_modes;
    install(initial, live_current, applied_modes);

    const auto target = display_device::select_stream_display(extend, initial, "", {"virtual"});
    auto claim = display_device::prepare_stream_display(extend, target, display_device::stream_request_mode_t {3840, 2160, 120, std::nullopt});
    ASSERT_TRUE(claim);
    ASSERT_EQ(applied_modes.size(), 1U);
    EXPECT_EQ(applied_modes[0].first, (resolution_t {3840, 2160}));
    EXPECT_EQ(applied_modes[0].second, 120U);

    claim.reset();
    ASSERT_EQ(applied_modes.size(), 2U);
    EXPECT_EQ(applied_modes[1].first, (resolution_t {3840, 2160}));
    EXPECT_EQ(applied_modes[1].second, 60U);
  }

  // Unknown current refresh rate (0) must NOT match an explicit target refresh rate (120).
  {
    auto main = active_display("main", true, 0);
    auto vdd = active_display("virtual", false, 1920);
    vdd.m_info->m_resolution = {3840, 2160};
    vdd.m_info->m_refresh_rate = rational_t {0, 1};
    const display_device::EnumeratedDeviceList initial {main, vdd};
    std::optional<mode_t> live_current = mode_t {3840, 2160, 0};
    std::vector<std::pair<resolution_t, std::optional<unsigned int>>> applied_modes;
    install(initial, live_current, applied_modes);

    const auto target = display_device::select_stream_display(extend, initial, "", {"virtual"});
    auto claim = display_device::prepare_stream_display(extend, target, display_device::stream_request_mode_t {3840, 2160, 120, std::nullopt});
    ASSERT_TRUE(claim);
    ASSERT_EQ(applied_modes.size(), 1U);
    EXPECT_EQ(applied_modes[0].first, (resolution_t {3840, 2160}));
    EXPECT_EQ(applied_modes[0].second, 120U);
  }

  // Missing live_current on revert falls back to EnumeratedDevice refresh rate when restoring secondary mode.
  {
    auto main = active_display("main", true, 0);
    auto vdd = active_display("virtual", false, 1920);
    vdd.m_info->m_resolution = {3840, 2160};
    vdd.m_info->m_refresh_rate = rational_t {60, 1};
    const display_device::EnumeratedDeviceList initial {main, vdd};
    std::optional<mode_t> live_current = mode_t {3840, 2160, 60};
    std::vector<std::pair<resolution_t, std::optional<unsigned int>>> applied_modes;
    auto *manager_ptr = install(initial, live_current, applied_modes);

    const auto target = display_device::select_stream_display(secondary, initial, "", {"virtual"});
    auto claim = display_device::prepare_stream_display(secondary, target, display_device::stream_request_mode_t {3840, 2160, 120, std::nullopt});
    ASSERT_TRUE(claim);
    ASSERT_EQ(applied_modes.size(), 1U);
    EXPECT_EQ(applied_modes[0].second, 120U);

    // Simulate live enumeration failing during revert while topology snapshot reports 120Hz.
    live_current.reset();
    manager_ptr->set_reverted_virtual_refresh_rate(rational_t {120, 1});
    claim.reset();
    ASSERT_EQ(applied_modes.size(), 2U);
    EXPECT_EQ(applied_modes[1].first, (resolution_t {3840, 2160}));
    EXPECT_EQ(applied_modes[1].second, 60U);
  }
}

TEST(DisplayStreamMode, MttvddHdrAutoMatchRestoreAndBestEffortFallback) {
  using enum display_device::stream_mode_e;
  [[maybe_unused]] const display_device_revert_guard_t guard;

  auto install = [&](const display_device::EnumeratedDeviceList &initial, std::optional<hdr_state_e> &hdr_state, bool &allow_set_hdr, std::vector<hdr_state_e> &hdr_changes, bool &hdr_queried) {
    display_device::test_reset_display_device();
    const auto persistence = display_device::test_make_watched_persistence();
    auto manager = std::make_unique<redock_settings_manager_t>(persistence);
    manager->set_devices(initial);
    manager->set_keep_pending(false);
    display_device::test_install_settings_manager(std::move(manager), persistence);
    display_device::test_set_virtual_display_hdr_hooks(
      [&hdr_state, &hdr_queried](const std::string &) {
        hdr_queried = true;
        return hdr_state;
      },
      [&hdr_state, &allow_set_hdr, &hdr_changes](const std::string &, const hdr_state_e next) {
        hdr_changes.push_back(next);
        if (!allow_set_hdr) {
          return false;
        }
        hdr_state = next;
        return true;
      }
    );
  };

  // Active extend: SDR -> HDR on launch, restored to SDR on exit; works even when resolution is 0x0.
  {
    auto main = active_display("main", true, 0);
    auto vdd = active_display("virtual", false, 1920);
    vdd.m_info->m_hdr_state = hdr_state_e::Disabled;
    const display_device::EnumeratedDeviceList initial {main, vdd};
    std::optional<hdr_state_e> hdr_state = hdr_state_e::Disabled;
    bool allow_set_hdr = true;
    std::vector<hdr_state_e> hdr_changes;
    bool hdr_queried = false;
    install(initial, hdr_state, allow_set_hdr, hdr_changes, hdr_queried);

    const auto target = display_device::select_stream_display(extend, initial, "", {"virtual"});
    auto claim = display_device::prepare_stream_display(extend, target, display_device::stream_request_mode_t {0, 0, 0, true});
    ASSERT_TRUE(claim);
    EXPECT_EQ(hdr_state, hdr_state_e::Enabled);
    ASSERT_EQ(hdr_changes.size(), 1U);
    EXPECT_EQ(hdr_changes[0], hdr_state_e::Enabled);

    claim.reset();
    EXPECT_EQ(hdr_state, hdr_state_e::Disabled);
    ASSERT_EQ(hdr_changes.size(), 2U);
    EXPECT_EQ(hdr_changes[1], hdr_state_e::Disabled);
  }

  // Active secondary: HDR -> SDR on launch, restored to HDR after topology revert.
  {
    auto main = active_display("main", true, 0);
    auto vdd = active_display("virtual", false, 1920);
    vdd.m_info->m_resolution = {1920, 1080};
    vdd.m_info->m_hdr_state = hdr_state_e::Enabled;
    const display_device::EnumeratedDeviceList initial {main, vdd};
    std::optional<hdr_state_e> hdr_state = hdr_state_e::Enabled;
    bool allow_set_hdr = true;
    std::vector<hdr_state_e> hdr_changes;
    bool hdr_queried = false;
    install(initial, hdr_state, allow_set_hdr, hdr_changes, hdr_queried);

    const auto target = display_device::select_stream_display(secondary, initial, "", {"virtual"});
    auto claim = display_device::prepare_stream_display(secondary, target, display_device::stream_request_mode_t {1920, 1080, 60, false});
    ASSERT_TRUE(claim);
    EXPECT_EQ(hdr_state, hdr_state_e::Disabled);
    ASSERT_EQ(hdr_changes.size(), 1U);
    EXPECT_EQ(hdr_changes[0], hdr_state_e::Disabled);

    claim.reset();
    EXPECT_EQ(hdr_state, hdr_state_e::Enabled);
    ASSERT_EQ(hdr_changes.size(), 2U);
    EXPECT_EQ(hdr_changes[1], hdr_state_e::Enabled);
  }

  // Inactive extend: HDR enabled after activation and restored to Disabled before detaching on exit.
  {
    auto main = active_display("main", true, 0);
    const display_device::EnumeratedDeviceList initial {main, {.m_device_id = "virtual"}};
    std::optional<hdr_state_e> hdr_state = hdr_state_e::Disabled;
    bool allow_set_hdr = true;
    std::vector<hdr_state_e> hdr_changes;
    bool hdr_queried = false;
    install(initial, hdr_state, allow_set_hdr, hdr_changes, hdr_queried);

    const auto target = display_device::select_stream_display(extend, initial, "", {"virtual"});
    auto claim = display_device::prepare_stream_display(extend, target, display_device::stream_request_mode_t {1920, 1080, 60, true});
    ASSERT_TRUE(claim);
    EXPECT_EQ(hdr_state, hdr_state_e::Enabled);
    ASSERT_EQ(hdr_changes.size(), 1U);

    claim.reset();
    EXPECT_EQ(hdr_state, hdr_state_e::Disabled);
    ASSERT_EQ(hdr_changes.size(), 2U);
  }

  // Best-effort failure: setHdrStates returning false does not fail launch or attempt restore.
  {
    auto main = active_display("main", true, 0);
    auto vdd = active_display("virtual", false, 1920);
    vdd.m_info->m_hdr_state = hdr_state_e::Disabled;
    const display_device::EnumeratedDeviceList initial {main, vdd};
    std::optional<hdr_state_e> hdr_state = hdr_state_e::Disabled;
    bool allow_set_hdr = false;
    std::vector<hdr_state_e> hdr_changes;
    bool hdr_queried = false;
    install(initial, hdr_state, allow_set_hdr, hdr_changes, hdr_queried);

    const auto target = display_device::select_stream_display(extend, initial, "", {"virtual"});
    auto claim = display_device::prepare_stream_display(extend, target, display_device::stream_request_mode_t {1920, 1080, 60, true});
    ASSERT_TRUE(claim);
    EXPECT_EQ(hdr_state, hdr_state_e::Disabled);
    EXPECT_EQ(hdr_changes.size(), 1U);

    claim.reset();
    EXPECT_EQ(hdr_changes.size(), 1U);
  }

  // Unsupported HDR (HDRPlus=false -> getHdrState returns nullopt): launch succeeds without calling setHdrStates.
  {
    auto main = active_display("main", true, 0);
    auto vdd = active_display("virtual", false, 1920);
    const display_device::EnumeratedDeviceList initial {main, vdd};
    std::optional<hdr_state_e> hdr_state = std::nullopt;
    bool allow_set_hdr = true;
    std::vector<hdr_state_e> hdr_changes;
    bool hdr_queried = false;
    install(initial, hdr_state, allow_set_hdr, hdr_changes, hdr_queried);

    const auto target = display_device::select_stream_display(extend, initial, "", {"virtual"});
    auto claim = display_device::prepare_stream_display(extend, target, display_device::stream_request_mode_t {1920, 1080, 60, true});
    ASSERT_TRUE(claim);
    EXPECT_TRUE(hdr_changes.empty());
  }

  // Safety invariant: physical display HDR state is never queried or modified.
  {
    auto main = active_display("main", true, 0);
    auto physical = active_display("physical", false, 1920);
    physical.m_info->m_hdr_state = hdr_state_e::Enabled;
    const display_device::EnumeratedDeviceList initial {main, physical};
    std::optional<hdr_state_e> hdr_state = hdr_state_e::Enabled;
    bool allow_set_hdr = true;
    std::vector<hdr_state_e> hdr_changes;
    bool hdr_queried = false;
    install(initial, hdr_state, allow_set_hdr, hdr_changes, hdr_queried);

    const auto target = display_device::select_stream_display(extend, initial, "physical", {"virtual"});
    ASSERT_FALSE(target.is_mttvdd);
    auto claim = display_device::prepare_stream_display(extend, target, display_device::stream_request_mode_t {1920, 1080, 60, false});
    ASSERT_TRUE(claim);
    EXPECT_FALSE(hdr_queried);
    EXPECT_TRUE(hdr_changes.empty());
    EXPECT_EQ(hdr_state, hdr_state_e::Enabled);
  }
}

TEST(DisplayDeviceRevert, TransientSwitchingTopologyFailedKeepsRetryingWithUnchangedDevices) {
  [[maybe_unused]] const display_device_revert_guard_t guard;
  display_device::test_set_retry_interval(20ms);
  const auto persistence {display_device::test_make_watched_persistence()};
  auto manager {std::make_unique<redock_settings_manager_t>(persistence)};
  manager->set_devices({active_display("panel", true, 0), active_display("virtual", false, 1920)});
  manager->set_keep_pending(false);
  manager->set_transient_revert_failures(2);
  auto *manager_ptr {manager.get()};
  display_device::test_install_settings_manager(std::move(manager), persistence);

  display_device::revert_configuration();

  // First attempt failed transiently; retry loop must NOT wedge on unchanged device list.
  EXPECT_TRUE(display_device::test_revert_retry_is_scheduled());
  EXPECT_EQ(manager_ptr->progress().revert_calls, 1);
  ASSERT_TRUE(manager_ptr->wait_for_hdr_restore(2s));
  EXPECT_GE(manager_ptr->progress().revert_calls, 3);
  EXPECT_TRUE(wait_until_revert_stops());
}

TEST(DisplayDeviceRevert, SecondaryRecoverySurvivesTransientlyMissingPrimaryAndRestoresWhenReturned) {
  using enum display_device::stream_mode_e;
  const auto recovery_file = std::filesystem::current_path() / std::format("secondary-recovery-a2-{}.json", std::chrono::steady_clock::now().time_since_epoch().count());
  auto cleanup = util::fail_guard([&] {
    std::error_code error;
    std::filesystem::remove(recovery_file, error);
  });
  [[maybe_unused]] const display_device_revert_guard_t guard;
  display_device::test_set_retry_interval(20ms);
  display_device::test_set_secondary_recovery_file(recovery_file);

  const display_device::EnumeratedDeviceList initial {active_display("phys", true, 0), active_display("virtual", false, 1920)};
  const auto persistence {display_device::test_make_watched_persistence()};
  auto manager {std::make_unique<redock_settings_manager_t>(persistence)};
  auto *manager_ptr {manager.get()};
  manager_ptr->set_devices(initial);
  manager_ptr->set_drop_state_only_on_revert(true);
  display_device::test_install_settings_manager(std::move(manager), persistence);

  std::vector<std::vector<std::vector<std::string>>> restore_calls;
  std::vector<std::string> primary_calls;
  display_device::test_set_revert_hooks(
    [&](const std::vector<std::vector<std::string>> &topology) {
      restore_calls.push_back(topology);
      // Restore both displays, intentionally leaving virtual as primary first to verify setAsPrimary promotion.
      manager_ptr->set_devices({active_display("phys", false, 1920), active_display("virtual", true, 0)});
      return true;
    },
    [&](const std::string &device_id) {
      primary_calls.push_back(device_id);
      manager_ptr->set_devices({active_display("phys", true, 0), active_display("virtual", false, 1920)});
      return true;
    }
  );

  const auto target = display_device::select_stream_display(secondary, initial, "", {"virtual"});
  auto claim = display_device::prepare_stream_display(secondary, target);
  ASSERT_TRUE(claim);
  ASSERT_TRUE(std::filesystem::is_regular_file(recovery_file));
  EXPECT_TRUE(display_device::test_has_secondary_recovery());

  // Simulate physical monitor transiently dropping out during exit (only virtual enumerated).
  manager_ptr->set_devices({active_display("virtual", true, 0)});
  claim.reset();

  // Recovery file MUST remain intact while phys is missing, waiting for device change.
  EXPECT_TRUE(display_device::test_has_secondary_recovery());
  EXPECT_TRUE(std::filesystem::is_regular_file(recovery_file));
  EXPECT_TRUE(display_device::test_revert_retry_is_scheduled());
  const auto calls_while_missing = manager_ptr->progress().revert_calls;
  std::this_thread::sleep_for(60ms);
  EXPECT_EQ(manager_ptr->progress().revert_calls, calls_while_missing);

  // Physical monitor returns (still inactive). Recovery loop must restore topology, promote phys to primary, and clear file.
  manager_ptr->set_devices({{.m_device_id = "phys", .m_friendly_name = "Physical"}, active_display("virtual", true, 0)});
  ASSERT_TRUE(wait_until_revert_stops());
  EXPECT_FALSE(display_device::test_has_secondary_recovery());
  EXPECT_FALSE(std::filesystem::exists(recovery_file));
  ASSERT_FALSE(restore_calls.empty());
  EXPECT_EQ(restore_calls.front(), (std::vector<std::vector<std::string>> {{"phys"}, {"virtual"}}));
  ASSERT_EQ(primary_calls, (std::vector<std::string> {"phys"}));
  const auto final_devices = display_device::enumerate_devices();
  EXPECT_TRUE(final_devices[0].m_info && final_devices[0].m_info->m_primary);
}

TEST(DisplayStreamMode, SecondaryModeBreaksAlreadySoleVirtualPrimaryDeadlockAndRestoresPhysical) {
  using enum display_device::stream_mode_e;
  const auto recovery_file = std::filesystem::current_path() / std::format("secondary-recovery-bugb-{}.json", std::chrono::steady_clock::now().time_since_epoch().count());
  auto cleanup = util::fail_guard([&] {
    std::error_code error;
    std::filesystem::remove(recovery_file, error);
  });
  [[maybe_unused]] const display_device_revert_guard_t guard;
  display_device::test_set_secondary_recovery_file(recovery_file);

  // MttVDD is stuck as sole active primary while the physical display is connected but inactive.
  const display_device::EnumeratedDeviceList stuck {
    {.m_device_id = "phys", .m_friendly_name = "Physical", .m_is_internal = true},
    active_display("virtual", true, 0),
  };
  const auto selection = display_device::select_stream_display(secondary, stuck, "", {"virtual"});
  ASSERT_TRUE(selection.reason.empty());
  EXPECT_EQ(selection.device_id, "virtual");
  EXPECT_TRUE(selection.already_sole);
  EXPECT_TRUE(selection.is_mttvdd);

  // Physical sole primary with an inactive unrelated display must NOT trigger already_sole without recovery.
  const display_device::EnumeratedDeviceList phys_sole {
    active_display("phys", true, 0),
    {.m_device_id = "other", .m_friendly_name = "Other"},
  };
  EXPECT_EQ(display_device::select_stream_display(secondary, phys_sole, "phys").reason, "secondary_display_unavailable");

  const auto persistence {display_device::test_make_watched_persistence()};
  auto manager {std::make_unique<redock_settings_manager_t>(persistence)};
  auto *manager_ptr {manager.get()};
  manager_ptr->set_devices(stuck);
  manager_ptr->set_drop_state_only_on_revert(true);
  display_device::test_install_settings_manager(std::move(manager), persistence);

  bool restored_topology = false;
  display_device::test_set_revert_hooks(
    [&](const std::vector<std::vector<std::string>> &topology) {
      EXPECT_EQ(topology, (std::vector<std::vector<std::string>> {{"phys"}}));
      manager_ptr->set_devices({active_display("phys", true, 0), {.m_device_id = "virtual", .m_friendly_name = "Virtual"}});
      restored_topology = true;
      return true;
    },
    {}
  );

  auto claim = display_device::prepare_stream_display(secondary, selection);
  ASSERT_TRUE(claim);
  EXPECT_TRUE(display_device::test_has_secondary_recovery());
  EXPECT_TRUE(std::filesystem::is_regular_file(recovery_file));
  // Must NOT overwrite display_device.state via applySettings(EnsureOnlyDisplay) when already sole.
  EXPECT_EQ(manager_ptr->resolution_apply_count(), 0);

  claim.reset();
  EXPECT_TRUE(restored_topology);
  EXPECT_FALSE(display_device::test_has_secondary_recovery());
  EXPECT_FALSE(std::filesystem::exists(recovery_file));
  const auto restored = display_device::enumerate_devices();
  EXPECT_TRUE(restored[0].m_info && restored[0].m_info->m_primary);
}

TEST(DisplayDeviceRevert, FlushPendingRevertRestoresPhysicalPrimaryBeforePrimaryStream) {
  using enum display_device::stream_mode_e;
  const auto recovery_file = std::filesystem::current_path() / std::format("secondary-recovery-flush-{}.json", std::chrono::steady_clock::now().time_since_epoch().count());
  auto cleanup = util::fail_guard([&] {
    std::error_code error;
    std::filesystem::remove(recovery_file, error);
  });
  [[maybe_unused]] const display_device_revert_guard_t guard;

  // Pre-seed a recovery file simulating a previous crashed/wedged secondary session.
  {
    std::ofstream out {recovery_file, std::ios::binary | std::ios::trunc};
    out << R"({"original_topology":[["phys"],["virtual"]],"original_primary_device_id":"phys","virtual_device_id":"virtual"})" << '\n';
  }

  const auto persistence {display_device::test_make_watched_persistence()};
  auto manager {std::make_unique<redock_settings_manager_t>(persistence)};
  auto *manager_ptr {manager.get()};
  manager_ptr->set_devices({{.m_device_id = "phys", .m_friendly_name = "Physical"}, active_display("virtual", true, 0)});
  manager_ptr->set_drop_state_only_on_revert(true);
  display_device::test_install_settings_manager(std::move(manager), persistence);
  display_device::test_set_secondary_recovery_file(recovery_file);
  ASSERT_TRUE(display_device::test_has_secondary_recovery());

  display_device::test_set_revert_hooks(
    [&](const std::vector<std::vector<std::string>> &) {
      manager_ptr->set_devices({active_display("phys", true, 0), active_display("virtual", false, 1920)});
      return true;
    },
    {}
  );

  // prepare_stream_display(primary) triggers flush_pending_revert() before claiming capture.
  const display_device::stream_display_t initial_primary {.device_id = "virtual", .display_name = "virtual"};
  auto claim = display_device::prepare_stream_display(primary, initial_primary);
  ASSERT_TRUE(claim);
  EXPECT_FALSE(display_device::test_has_secondary_recovery());
  EXPECT_FALSE(std::filesystem::exists(recovery_file));
  const auto devices = display_device::enumerate_devices();
  EXPECT_EQ(display_device::select_stream_display(primary, devices, "").device_id, "phys");
  claim.reset();
}

TEST(DisplayDeviceRevert, DelayedRevertDoesNotDowngradeActiveImmediateRevert) {
  [[maybe_unused]] const display_device_revert_guard_t guard;
  display_device::test_set_retry_interval(30ms);
  display_device::test_set_config_revert_delay(500ms);
  const auto persistence {display_device::test_make_watched_persistence()};
  auto manager {std::make_unique<redock_settings_manager_t>(persistence)};
  auto *manager_ptr {manager.get()};
  manager_ptr->set_devices({active_display("panel", true, 0), active_display("virtual", false, 1920)});
  manager_ptr->set_keep_pending(false);
  manager_ptr->set_transient_revert_failures(1);
  display_device::test_install_settings_manager(std::move(manager), persistence);

  const auto target = display_device::select_stream_display(display_device::stream_mode_e::secondary, manager_ptr->enumAvailableDevices(), "", {"virtual"});
  auto claim = display_device::prepare_stream_display(display_device::stream_mode_e::secondary, target);
  ASSERT_TRUE(claim);
  // Claim release triggers an immediate revert; the first call fails transiently so it remains scheduled.
  claim.reset();
  ASSERT_TRUE(display_device::test_revert_retry_is_scheduled());
  EXPECT_EQ(manager_ptr->progress().revert_calls, 1);

  // Calling revert_configuration() (delayed path with 500ms delay) must NOT replace/downgrade the active 30ms immediate revert.
  display_device::revert_configuration();
  EXPECT_EQ(manager_ptr->progress().revert_calls, 1);
  ASSERT_TRUE(display_device::test_revert_retry_is_scheduled());
  ASSERT_TRUE(manager_ptr->wait_for_hdr_restore(250ms));
  EXPECT_TRUE(wait_until_revert_stops());
  EXPECT_FALSE(display_device::test_has_secondary_recovery());
}

TEST(DisplayDeviceRevert, SecondaryRecoveryRestoresAvailablePrimaryWhenSecondaryMonitorUnplugged) {
  using enum display_device::stream_mode_e;
  const auto recovery_file = std::filesystem::current_path() / std::format("secondary-recovery-partial-{}.json", std::chrono::steady_clock::now().time_since_epoch().count());
  auto cleanup = util::fail_guard([&] {
    std::error_code error;
    std::filesystem::remove(recovery_file, error);
  });
  [[maybe_unused]] const display_device_revert_guard_t guard;
  display_device::test_set_retry_interval(20ms);

  {
    std::ofstream out {recovery_file, std::ios::binary | std::ios::trunc};
    out << R"({"original_topology":[["phys"],["aux"],["virtual"]],"original_primary_device_id":"phys","virtual_device_id":"virtual"})" << '\n';
  }

  const auto persistence {display_device::test_make_watched_persistence()};
  auto manager {std::make_unique<redock_settings_manager_t>(persistence)};
  auto *manager_ptr {manager.get()};
  // `aux` is unplugged, but `phys` IS enumerated as inactive while `virtual` is sole primary.
  manager_ptr->set_devices({{.m_device_id = "phys", .m_friendly_name = "Physical"}, active_display("virtual", true, 0)});
  manager_ptr->set_drop_state_only_on_revert(true);
  display_device::test_install_settings_manager(std::move(manager), persistence);
  display_device::test_set_secondary_recovery_file(recovery_file);
  ASSERT_TRUE(display_device::test_has_secondary_recovery());

  std::vector<std::vector<std::vector<std::string>>> restore_calls;
  display_device::test_set_revert_hooks(
    [&](const std::vector<std::vector<std::string>> &topology) {
      restore_calls.push_back(topology);
      manager_ptr->set_devices({active_display("phys", true, 0), active_display("virtual", false, 1920)});
      return true;
    },
    {}
  );

  display_device::flush_pending_revert();
  ASSERT_EQ(restore_calls.size(), 1U);
  EXPECT_EQ(restore_calls.front(), (std::vector<std::vector<std::string>> {{"phys"}, {"virtual"}}));
  EXPECT_FALSE(display_device::test_has_secondary_recovery());
  EXPECT_FALSE(std::filesystem::exists(recovery_file));
}

TEST(DisplayDeviceRevert, FlushPendingRevertPreservesPendingVirtualModeAndHdrRestore) {
  using enum display_device::stream_mode_e;
  [[maybe_unused]] const display_device_revert_guard_t guard;
  display_device::test_set_retry_interval(5s);

  auto main = active_display("phys", true, 0);
  auto vdd = active_display("virtual", false, 1920);
  vdd.m_info->m_resolution = resolution_t {1920, 1080};
  vdd.m_info->m_refresh_rate = rational_t {60, 1};
  vdd.m_info->m_hdr_state = hdr_state_e::Disabled;
  const display_device::EnumeratedDeviceList initial {main, vdd};

  const auto persistence {display_device::test_make_watched_persistence()};
  auto manager {std::make_unique<redock_settings_manager_t>(persistence)};
  auto *manager_ptr {manager.get()};
  manager_ptr->set_devices(initial);
  manager_ptr->set_keep_pending(false);
  manager_ptr->set_transient_revert_failures(1);
  manager_ptr->set_reset_virtual_resolution_on_revert(true);
  manager_ptr->set_reverted_virtual_refresh_rate(rational_t {120, 1});
  display_device::test_install_settings_manager(std::move(manager), persistence);

  std::optional<display_device::virtual_display_mode_t> live_current = display_device::virtual_display_mode_t {1920, 1080, 60};
  std::vector<std::tuple<std::string, resolution_t, std::optional<unsigned int>>> applied_modes;
  display_device::test_set_virtual_display_hooks(
    [&](const std::string &, std::optional<display_device::virtual_display_mode_t> &out_current) {
      out_current = live_current;
      return std::vector<display_device::virtual_display_mode_t> {
        {1920, 1080, 60},
        {2560, 1440, 120},
      };
    },
    [&](const std::string &device_id, const resolution_t &res, std::optional<unsigned int> fps) {
      applied_modes.emplace_back(device_id, res, fps);
      live_current = display_device::virtual_display_mode_t {res.m_width, res.m_height, fps.value_or(60)};
      return true;
    }
  );

  std::optional<hdr_state_e> hdr_state = hdr_state_e::Disabled;
  std::vector<hdr_state_e> hdr_changes;
  display_device::test_set_virtual_display_hdr_hooks(
    [&](const std::string &) {
      return hdr_state;
    },
    [&](const std::string &, const hdr_state_e next) {
      hdr_state = next;
      hdr_changes.push_back(next);
      return true;
    }
  );

  const auto target = display_device::select_stream_display(secondary, initial, "", {"virtual"});
  auto claim = display_device::prepare_stream_display(secondary, target, display_device::stream_request_mode_t {2560, 1440, 120, true});
  ASSERT_TRUE(claim);
  ASSERT_EQ(hdr_state, hdr_state_e::Enabled);

  // Release claim: first revert fails transiently, leaving mode & HDR restore pending.
  claim.reset();
  ASSERT_TRUE(display_device::test_revert_retry_is_scheduled());
  EXPECT_EQ(hdr_state, hdr_state_e::Enabled);

  // Simulate Windows dropping virtual display back to 1366x768@120Hz on flush revert.
  live_current = display_device::virtual_display_mode_t {1366, 768, 120};
  display_device::flush_pending_revert();

  EXPECT_FALSE(display_device::test_revert_retry_is_scheduled());
  EXPECT_EQ(hdr_state, hdr_state_e::Disabled);
  ASSERT_FALSE(applied_modes.empty());
  EXPECT_EQ(std::get<1>(applied_modes.back()), (resolution_t {1920, 1080}));
  EXPECT_EQ(std::get<2>(applied_modes.back()), std::optional<unsigned int> {60});
}

TEST(DisplayDeviceRevert, DelayedRevertWithNothingPendingStopsRetryingScheduler) {
  [[maybe_unused]] const display_device_revert_guard_t guard;
  display_device::test_set_config_revert_delay(500ms);
  const auto persistence {display_device::test_make_watched_persistence()};
  auto manager {std::make_unique<redock_settings_manager_t>(persistence)};
  manager->set_apply_unavailable(true);
  display_device::test_install_settings_manager(std::move(manager), persistence);

  // Schedule a retrying configure_display() task, then call revert_configuration() with nothing pending.
  display_device::SingleDisplayConfiguration cfg {};
  cfg.m_device_id = "panel";
  cfg.m_device_prep = device_prep_t::EnsureActive;
  display_device::configure_display(cfg);
  ASSERT_TRUE(display_device::test_revert_retry_is_scheduled());

  display_device::revert_configuration();
  EXPECT_FALSE(display_device::test_revert_retry_is_scheduled());
}

TEST(DisplayStreamMode, ResolutionSyncToggleControlsLaunchAndMidStreamVirtualDisplayUpdates) {
  using enum display_device::stream_mode_e;
  using mode_t = display_device::virtual_display_mode_t;
  using hdr_state_e = display_device::HdrState;

  const auto original_sync = config::video.virtual_display_sync_resolution.load();
  const auto settings_file = std::filesystem::current_path() / std::format("virtual-display-sync-toggle-{}.json", std::chrono::steady_clock::now().time_since_epoch().count());
  const std::string saved_pref = "{\n  \"virtual\": [2560, 1600]\n}\n";
  auto write_pref = [&](const std::string &content) {
    std::ofstream out {settings_file, std::ios::binary | std::ios::trunc};
    out << content;
  };
  auto read_pref = [&] {
    std::ifstream in {settings_file, std::ios::binary};
    std::ostringstream buf;
    buf << in.rdbuf();
    return buf.str();
  };
  auto cleanup = util::fail_guard([&] {
    config::video.virtual_display_sync_resolution.store(original_sync);
    std::error_code ec;
    std::filesystem::remove(settings_file, ec);
  });
  [[maybe_unused]] const display_device_revert_guard_t guard;

  const std::vector<mode_t> live_modes {
    {1280, 720, 60},
    {1920, 1080, 60},
    {1920, 1080, 120},
    {2560, 1440, 60},
    {2560, 1440, 120},
    {2560, 1600, 60},
    {3840, 2160, 60},
  };

  auto install = [&](const display_device::EnumeratedDeviceList &initial, mode_t &live_current, std::vector<std::pair<resolution_t, std::optional<unsigned int>>> &applied_modes, std::optional<hdr_state_e> &hdr_state, bool &fail_apply) {
    display_device::test_reset_display_device();
    const auto persistence = display_device::test_make_watched_persistence();
    auto manager = std::make_unique<redock_settings_manager_t>(persistence);
    auto *manager_ptr = manager.get();
    manager_ptr->set_devices(initial);
    manager_ptr->set_keep_pending(false);
    display_device::test_install_settings_manager(std::move(manager), persistence, settings_file);
    display_device::test_set_virtual_display_hooks(
      [&live_current, &live_modes](const std::string &, std::optional<mode_t> &current_out) {
        current_out = live_current;
        return live_modes;
      },
      [manager_ptr, &live_current, &applied_modes, &fail_apply](const std::string &device_id, const resolution_t &res, std::optional<unsigned int> fps) {
        if (fail_apply) {
          return false;
        }
        applied_modes.emplace_back(res, fps);
        live_current = {res.m_width, res.m_height, fps.value_or(live_current.refresh_rate)};
        return manager_ptr->apply_virtual_resolution_direct(device_id, res);
      }
    );
    display_device::test_set_virtual_display_hdr_hooks(
      [&hdr_state](const std::string &) {
        return hdr_state;
      },
      [&hdr_state](const std::string &, const hdr_state_e next) {
        hdr_state = next;
        return true;
      }
    );
    return manager_ptr;
  };

  // Toggle OFF on active extend: leaves virtual display resolution untouched while HDR still applies.
  {
    write_pref(saved_pref);
    config::video.virtual_display_sync_resolution.store(false);
    auto main = active_display("main", true, 0);
    main.m_info->m_resolution = {1920, 1080};
    auto virt = active_display("virtual", false, 1920);
    virt.m_info->m_resolution = {1920, 1080};
    virt.m_info->m_refresh_rate = rational_t {60, 1};
    virt.m_info->m_hdr_state = hdr_state_e::Disabled;
    const display_device::EnumeratedDeviceList initial {main, virt};
    mode_t live_current {1920, 1080, 60};
    std::vector<std::pair<resolution_t, std::optional<unsigned int>>> applied_modes;
    std::optional<hdr_state_e> hdr_state = hdr_state_e::Disabled;
    bool fail_apply = false;
    install(initial, live_current, applied_modes, hdr_state, fail_apply);

    const auto target = display_device::select_stream_display(extend, initial, "", {"virtual"});
    auto claim = display_device::prepare_stream_display(extend, target, display_device::stream_request_mode_t {3840, 2160, 60, true});
    ASSERT_TRUE(claim);
    EXPECT_TRUE(applied_modes.empty());
    EXPECT_EQ(hdr_state, hdr_state_e::Enabled);
    EXPECT_FALSE(display_device::sync_active_virtual_display_mode(2560, 1440, 120));
    EXPECT_TRUE(applied_modes.empty());

    claim.reset();
    EXPECT_EQ(hdr_state, hdr_state_e::Disabled);
    EXPECT_EQ(read_pref(), saved_pref);
  }

  // Toggle OFF on inactive secondary: activates saved preference (2560x1600), not requested 3840x2160.
  {
    write_pref(saved_pref);
    config::video.virtual_display_sync_resolution.store(false);
    auto main = active_display("main", true, 0);
    main.m_info->m_resolution = {1920, 1080};
    const display_device::EnumeratedDeviceList initial {main, {.m_device_id = "virtual"}};
    mode_t live_current {1366, 768, 60};
    std::vector<std::pair<resolution_t, std::optional<unsigned int>>> applied_modes;
    std::optional<hdr_state_e> hdr_state = hdr_state_e::Disabled;
    bool fail_apply = false;
    install(initial, live_current, applied_modes, hdr_state, fail_apply);

    const auto target = display_device::select_stream_display(secondary, initial, "", {"virtual"});
    auto claim = display_device::prepare_stream_display(secondary, target, display_device::stream_request_mode_t {3840, 2160, 60, std::nullopt});
    ASSERT_TRUE(claim);
    ASSERT_EQ(applied_modes.size(), 1U);
    EXPECT_EQ(applied_modes[0].first, (resolution_t {2560, 1600}));

    claim.reset();
    EXPECT_EQ(read_pref(), saved_pref);
  }

  // Toggle ON: multiple mid-stream switches preserve original launch restore mode and never dirty virtual_display_resolutions.json.
  {
    write_pref(saved_pref);
    config::video.virtual_display_sync_resolution.store(true);
    auto main = active_display("main", true, 0);
    main.m_info->m_resolution = {1920, 1080};
    auto virt = active_display("virtual", false, 1920);
    virt.m_info->m_resolution = {1920, 1080};
    virt.m_info->m_refresh_rate = rational_t {60, 1};
    const display_device::EnumeratedDeviceList initial {main, virt};
    mode_t live_current {1920, 1080, 60};
    std::vector<std::pair<resolution_t, std::optional<unsigned int>>> applied_modes;
    std::optional<hdr_state_e> hdr_state;
    bool fail_apply = false;
    install(initial, live_current, applied_modes, hdr_state, fail_apply);

    const auto target = display_device::select_stream_display(extend, initial, "", {"virtual"});
    auto claim = display_device::prepare_stream_display(extend, target, display_device::stream_request_mode_t {2560, 1440, 60, std::nullopt});
    ASSERT_TRUE(claim);
    ASSERT_EQ(applied_modes.size(), 1U);
    EXPECT_EQ(applied_modes.back(), (std::pair {resolution_t {2560, 1440}, std::optional<unsigned int> {60}}));

    EXPECT_TRUE(display_device::sync_active_virtual_display_mode(1280, 720, 60));
    EXPECT_EQ(applied_modes.back(), (std::pair {resolution_t {1280, 720}, std::optional<unsigned int> {60}}));

    // Transient apply failure returns false without tearing down the claim or corrupting restore state.
    fail_apply = true;
    EXPECT_FALSE(display_device::sync_active_virtual_display_mode(3840, 2160, 60));
    fail_apply = false;

    EXPECT_TRUE(display_device::sync_active_virtual_display_mode(2560, 1440, 120));
    EXPECT_EQ(applied_modes.back(), (std::pair {resolution_t {2560, 1440}, std::optional<unsigned int> {120}}));

    claim.reset();
    // Must restore original pre-stream 1920x1080@60, not any intermediate mid-stream mode.
    EXPECT_EQ(applied_modes.back(), (std::pair {resolution_t {1920, 1080}, std::optional<unsigned int> {60}}));
    EXPECT_EQ(read_pref(), saved_pref);
  }

  // Launched with toggle OFF, flipped ON mid-stream: first resize captures original mode and keeps virtual_display_resolutions.json clean.
  {
    write_pref(saved_pref);
    config::video.virtual_display_sync_resolution.store(false);
    auto main = active_display("main", true, 0);
    main.m_info->m_resolution = {1920, 1080};
    auto virt = active_display("virtual", false, 1920);
    virt.m_info->m_resolution = {1920, 1080};
    virt.m_info->m_refresh_rate = rational_t {60, 1};
    const display_device::EnumeratedDeviceList initial {main, virt};
    mode_t live_current {1920, 1080, 60};
    std::vector<std::pair<resolution_t, std::optional<unsigned int>>> applied_modes;
    std::optional<hdr_state_e> hdr_state;
    bool fail_apply = false;
    install(initial, live_current, applied_modes, hdr_state, fail_apply);

    const auto target = display_device::select_stream_display(extend, initial, "", {"virtual"});
    auto claim = display_device::prepare_stream_display(extend, target, display_device::stream_request_mode_t {3840, 2160, 60, std::nullopt});
    ASSERT_TRUE(claim);
    EXPECT_TRUE(applied_modes.empty());

    config::video.virtual_display_sync_resolution.store(true);
    EXPECT_TRUE(display_device::sync_active_virtual_display_mode(2560, 1440, 120));
    EXPECT_TRUE(display_device::sync_active_virtual_display_mode(1280, 720, 60));

    claim.reset();
    ASSERT_EQ(applied_modes.size(), 3U);
    EXPECT_EQ(applied_modes.back(), (std::pair {resolution_t {1920, 1080}, std::optional<unsigned int> {60}}));
    EXPECT_EQ(read_pref(), saved_pref);
  }

  // Physical display (!is_mttvdd) is never modified by mid-stream sync.
  {
    config::video.virtual_display_sync_resolution.store(true);
    auto main = active_display("main", true, 0);
    main.m_info->m_resolution = {1920, 1080};
    auto phys = active_display("physical-2", false, 1920);
    phys.m_info->m_resolution = {1920, 1080};
    const display_device::EnumeratedDeviceList initial {main, phys};
    mode_t live_current {1920, 1080, 60};
    std::vector<std::pair<resolution_t, std::optional<unsigned int>>> applied_modes;
    std::optional<hdr_state_e> hdr_state;
    bool fail_apply = false;
    install(initial, live_current, applied_modes, hdr_state, fail_apply);

    const auto target = display_device::select_stream_display(extend, initial, "physical-2", {});
    auto claim = display_device::prepare_stream_display(extend, target, display_device::stream_request_mode_t {2560, 1440, 120, std::nullopt});
    ASSERT_TRUE(claim);
    EXPECT_FALSE(display_device::sync_active_virtual_display_mode(2560, 1440, 120));
    EXPECT_TRUE(applied_modes.empty());
  }
}

TEST(DisplayStreamMode, VirtualDisplayHdrSnapbackReappliesTopologyBeforeMode) {
  using enum display_device::stream_mode_e;
  using mode_t = display_device::virtual_display_mode_t;
  [[maybe_unused]] const display_device_revert_guard_t guard;
  const bool previous_sync = config::video.virtual_display_sync_resolution.load();
  auto sync_guard = util::fail_guard([previous_sync] {
    config::video.virtual_display_sync_resolution.store(previous_sync);
  });
  config::video.virtual_display_sync_resolution.store(true);

  const auto make_active_count = [](const display_device::EnumeratedDeviceList &list) {
    return std::ranges::count_if(list, [](const auto &device) {
      return device.m_info.has_value();
    });
  };
  const auto is_active = [](const display_device::EnumeratedDeviceList &list, const std::string &id) {
    return std::ranges::any_of(list, [&](const auto &device) {
      return device.m_device_id == id && device.m_info.has_value();
    });
  };

  struct fixture_t {
    redock_settings_manager_t *manager {nullptr};
    std::optional<hdr_state_e> hdr_state;
    std::optional<mode_t> live_mode;
    std::vector<std::string> events;
    std::vector<std::optional<std::pair<std::string, resolution_t>>> hints;
    std::optional<std::pair<std::string, resolution_t>> active_hint;
    std::vector<std::pair<int, bool>> hdr_restore_active_state;
  };

  auto install = [&](const display_device::EnumeratedDeviceList &initial, const std::optional<hdr_state_e> initial_hdr, const std::optional<mode_t> initial_mode, const bool snap_back_on_hdr, const display_device::EnumeratedDeviceList &snap_layout, const std::optional<display_device::SettingsManagerInterface::ApplyResult> fail_reapply_result = std::nullopt) {
    display_device::test_reset_display_device();
    auto state = std::make_shared<fixture_t>();
    state->hdr_state = initial_hdr;
    state->live_mode = initial_mode;

    const auto persistence = display_device::test_make_watched_persistence();
    auto manager = std::make_unique<redock_settings_manager_t>(persistence);
    manager->set_devices(initial);
    manager->set_keep_pending(false);
    state->manager = manager.get();

    manager->set_on_apply([state, fail_reapply_result](const int call_number, const display_device::SingleDisplayConfiguration &) -> std::optional<display_device::SettingsManagerInterface::ApplyResult> {
      state->events.push_back(std::format("apply:{}", call_number));
      state->hints.push_back(state->active_hint);
      if (call_number == 2 && fail_reapply_result) {
        return *fail_reapply_result;
      }
      return std::nullopt;
    });

    display_device::test_install_settings_manager(std::move(manager), persistence);
    display_device::test_set_virtual_display_hooks(
      [state](const std::string &, std::optional<mode_t> &current_out) {
        current_out = state->live_mode;
        return std::vector<mode_t> {
          {1920, 1080, 60},
          {2560, 1440, 120},
        };
      },
      [state](const std::string &device_id, const resolution_t &res, const std::optional<unsigned int> fps) {
        const auto devices = state->manager->enumAvailableDevices();
        const bool vdd_active = std::ranges::any_of(devices, [&](const auto &d) {
          return d.m_device_id == device_id && d.m_info.has_value();
        });
        state->events.push_back(std::format("mode:{}x{}@{}:active={}", res.m_width, res.m_height, fps.value_or(0), vdd_active ? 1 : 0));
        if (!vdd_active) {
          return false;
        }
        state->live_mode = mode_t {res.m_width, res.m_height, fps.value_or(60)};
        return true;
      },
      [state](const std::optional<std::pair<std::string, resolution_t>> hint) {
        state->active_hint = hint;
      }
    );

    bool snapped_once = false;
    display_device::test_set_virtual_display_hdr_hooks(
      [state](const std::string &) {
        return state->hdr_state;
      },
      [state, snap_back_on_hdr, snap_layout, snapped_once, initial_hdr](const std::string &device_id, const hdr_state_e next) mutable {
        const auto devices = state->manager->enumAvailableDevices();
        const auto active_count = std::ranges::count_if(devices, [](const auto &d) {
          return d.m_info.has_value();
        });
        const bool vdd_active = std::ranges::any_of(devices, [&](const auto &d) {
          return d.m_device_id == device_id && d.m_info.has_value();
        });
        state->events.push_back(std::format("hdr:{}:active={}:count={}", next == hdr_state_e::Enabled ? "on" : "off", vdd_active ? 1 : 0, active_count));
        if (next == initial_hdr) {
          state->hdr_restore_active_state.emplace_back(static_cast<int>(active_count), vdd_active);
        }
        state->hdr_state = next;
        if (snap_back_on_hdr && !snapped_once) {
          snapped_once = true;
          state->manager->set_devices(snap_layout);
        }
        return true;
      }
    );
    return state;
  };

  // Secondary mode (newly activated MttVDD): HDR toggle snaps back to [phys]; re-apply once with hint, then apply mode.
  {
    const auto recovery_file = std::filesystem::current_path() / std::format("hdr-snapback-sec-{}.json", std::chrono::steady_clock::now().time_since_epoch().count());
    auto cleanup = util::fail_guard([&] {
      std::error_code ec;
      std::filesystem::remove(recovery_file, ec);
    });
    auto phys = active_display("phys", true, 0);
    phys.m_info->m_resolution = {2560, 1440};
    const display_device::EnumeratedDeviceList initial {phys, {.m_device_id = "virtual", .m_friendly_name = "Virtual"}};
    auto state = install(initial, hdr_state_e::Disabled, std::nullopt, true, initial);
    display_device::test_set_secondary_recovery_file(recovery_file);

    const auto target = display_device::select_stream_display(secondary, initial, "", {"virtual"});
    auto claim = display_device::prepare_stream_display(secondary, target, display_device::stream_request_mode_t {2560, 1440, 120, true});
    ASSERT_TRUE(claim);
    EXPECT_EQ(state->manager->apply_count(), 2);
    ASSERT_EQ(state->hints.size(), 2U);
    ASSERT_TRUE(state->hints[0].has_value());
    EXPECT_EQ(*state->hints[0], (std::pair<std::string, resolution_t> {"virtual", {2560, 1440}}));
    ASSERT_TRUE(state->hints[1].has_value());
    EXPECT_EQ(*state->hints[1], (std::pair<std::string, resolution_t> {"virtual", {2560, 1440}}));
    EXPECT_EQ(state->events, (std::vector<std::string> {"apply:1", "hdr:on:active=1:count=1", "apply:2", "mode:2560x1440@120:active=1"}));
    EXPECT_EQ(state->hdr_state, hdr_state_e::Enabled);
    EXPECT_EQ(state->live_mode, (mode_t {2560, 1440, 120}));
    const auto active = display_device::enumerate_devices();
    EXPECT_EQ(make_active_count(active), 1);
    EXPECT_TRUE(is_active(active, "virtual"));

    claim.reset();
    EXPECT_EQ(state->hdr_state, hdr_state_e::Disabled);
    ASSERT_EQ(state->hdr_restore_active_state.size(), 1U);
    EXPECT_TRUE(state->hdr_restore_active_state[0].second);
    EXPECT_EQ(state->hdr_restore_active_state[0].first, 1);
    const auto reverted = display_device::enumerate_devices();
    EXPECT_EQ(make_active_count(reverted), 1);
    EXPECT_TRUE(is_active(reverted, "phys"));
    EXPECT_FALSE(display_device::test_has_secondary_recovery());
  }

  // Extend mode (newly activated MttVDD): HDR toggle snaps back to [phys]; re-apply once, then apply mode.
  {
    auto phys = active_display("phys", true, 0);
    phys.m_info->m_resolution = {2560, 1440};
    const display_device::EnumeratedDeviceList initial {phys, {.m_device_id = "virtual", .m_friendly_name = "Virtual"}};
    auto state = install(initial, hdr_state_e::Disabled, std::nullopt, true, initial);

    const auto target = display_device::select_stream_display(extend, initial, "", {"virtual"});
    auto claim = display_device::prepare_stream_display(extend, target, display_device::stream_request_mode_t {2560, 1440, 120, true});
    ASSERT_TRUE(claim);
    EXPECT_EQ(state->manager->apply_count(), 2);
    EXPECT_EQ(state->events, (std::vector<std::string> {"apply:1", "hdr:on:active=1:count=2", "apply:2", "mode:2560x1440@120:active=1"}));
    EXPECT_EQ(state->hdr_state, hdr_state_e::Enabled);
    EXPECT_EQ(state->live_mode, (mode_t {2560, 1440, 120}));
    const auto active = display_device::enumerate_devices();
    EXPECT_EQ(make_active_count(active), 2);
    EXPECT_TRUE(is_active(active, "phys"));
    EXPECT_TRUE(is_active(active, "virtual"));

    claim.reset();
    EXPECT_EQ(state->hdr_state, hdr_state_e::Disabled);
    ASSERT_EQ(state->hdr_restore_active_state.size(), 1U);
    EXPECT_TRUE(state->hdr_restore_active_state[0].second);
    const auto reverted = display_device::enumerate_devices();
    EXPECT_EQ(make_active_count(reverted), 1);
    EXPECT_TRUE(is_active(reverted, "phys"));
  }

  // Secondary mode when MttVDD was already active in extend: HDR toggle snaps back to [phys, virtual] (count=2).
  {
    auto phys = active_display("phys", true, 0);
    phys.m_info->m_resolution = {2560, 1440};
    auto vdd = active_display("virtual", false, 2560);
    vdd.m_info->m_resolution = {1920, 1080};
    vdd.m_info->m_refresh_rate = rational_t {60, 1};
    vdd.m_info->m_hdr_state = hdr_state_e::Disabled;
    const display_device::EnumeratedDeviceList initial {phys, vdd};
    auto state = install(initial, hdr_state_e::Disabled, mode_t {1920, 1080, 60}, true, initial);

    const auto target = display_device::select_stream_display(secondary, initial, "", {"virtual"});
    auto claim = display_device::prepare_stream_display(secondary, target, display_device::stream_request_mode_t {2560, 1440, 120, true});
    ASSERT_TRUE(claim);
    EXPECT_EQ(state->manager->apply_count(), 2);
    EXPECT_EQ(state->events, (std::vector<std::string> {"apply:1", "hdr:on:active=1:count=1", "apply:2", "mode:2560x1440@120:active=1"}));
    const auto active = display_device::enumerate_devices();
    EXPECT_EQ(make_active_count(active), 1);
    EXPECT_TRUE(is_active(active, "virtual"));

    claim.reset();
    EXPECT_EQ(state->hdr_state, hdr_state_e::Disabled);
    const auto reverted = display_device::enumerate_devices();
    EXPECT_EQ(make_active_count(reverted), 2);
    EXPECT_TRUE(is_active(reverted, "phys"));
    EXPECT_TRUE(is_active(reverted, "virtual"));
  }

  // No snapback when HDR already matches or when set_virtual_hdr_state keeps topology intact: applySettings called ONCE.
  {
    auto phys = active_display("phys", true, 0);
    const display_device::EnumeratedDeviceList initial {phys, {.m_device_id = "virtual", .m_friendly_name = "Virtual"}};
    auto matched = install(initial, hdr_state_e::Enabled, std::nullopt, true, initial);
    const auto target = display_device::select_stream_display(secondary, initial, "", {"virtual"});
    auto claim = display_device::prepare_stream_display(secondary, target, display_device::stream_request_mode_t {2560, 1440, 120, true});
    ASSERT_TRUE(claim);
    EXPECT_EQ(matched->manager->apply_count(), 1);
    claim.reset();

    auto intact = install(initial, hdr_state_e::Disabled, std::nullopt, false, initial);
    const auto extend_target = display_device::select_stream_display(extend, initial, "", {"virtual"});
    auto extend_claim = display_device::prepare_stream_display(extend, extend_target, display_device::stream_request_mode_t {2560, 1440, 120, true});
    ASSERT_TRUE(extend_claim);
    EXPECT_EQ(intact->manager->apply_count(), 1);
    extend_claim.reset();
  }

  // Early-return active extend branch: HDR toggle detaches MttVDD; re-apply once, mark restore_layout, apply mode.
  {
    auto phys = active_display("phys", true, 0);
    phys.m_info->m_resolution = {2560, 1440};
    auto vdd = active_display("virtual", false, 2560);
    vdd.m_info->m_resolution = {1920, 1080};
    vdd.m_info->m_refresh_rate = rational_t {60, 1};
    vdd.m_info->m_hdr_state = hdr_state_e::Disabled;
    const display_device::EnumeratedDeviceList initial {phys, vdd};
    const display_device::EnumeratedDeviceList snapped {phys, {.m_device_id = "virtual", .m_friendly_name = "Virtual"}};
    auto state = install(initial, hdr_state_e::Disabled, mode_t {1920, 1080, 60}, true, snapped);

    const auto target = display_device::select_stream_display(extend, initial, "", {"virtual"});
    auto claim = display_device::prepare_stream_display(extend, target, display_device::stream_request_mode_t {2560, 1440, 120, true});
    ASSERT_TRUE(claim);
    EXPECT_EQ(state->manager->apply_count(), 1);
    EXPECT_EQ(state->events, (std::vector<std::string> {"hdr:on:active=1:count=2", "apply:1", "mode:2560x1440@120:active=1"}));
    const auto active = display_device::enumerate_devices();
    EXPECT_EQ(make_active_count(active), 2);
    EXPECT_TRUE(is_active(active, "virtual"));

    claim.reset();
    EXPECT_EQ(state->hdr_state, hdr_state_e::Disabled);
    const auto reverted = display_device::enumerate_devices();
    EXPECT_EQ(make_active_count(reverted), 1);
    EXPECT_TRUE(is_active(reverted, "phys"));
  }

  // Early-return active extend branch: if re-apply fails, claim destructor must still trigger revert and restore HDR.
  {
    auto phys = active_display("phys", true, 0);
    phys.m_info->m_resolution = {2560, 1440};
    auto vdd = active_display("virtual", false, 2560);
    vdd.m_info->m_resolution = {1920, 1080};
    vdd.m_info->m_refresh_rate = rational_t {60, 1};
    vdd.m_info->m_hdr_state = hdr_state_e::Disabled;
    const display_device::EnumeratedDeviceList initial {phys, vdd};
    const display_device::EnumeratedDeviceList snapped {phys, {.m_device_id = "virtual", .m_friendly_name = "Virtual"}};
    auto state = install(initial, hdr_state_e::Disabled, mode_t {1920, 1080, 60}, true, snapped);
    state->manager->set_on_apply([state](const int call_number, const display_device::SingleDisplayConfiguration &) -> std::optional<display_device::SettingsManagerInterface::ApplyResult> {
      state->events.push_back(std::format("apply:{}", call_number));
      return display_device::SettingsManagerInterface::ApplyResult::DevicePrepFailed;
    });

    const auto target = display_device::select_stream_display(extend, initial, "", {"virtual"});
    auto claim = display_device::prepare_stream_display(extend, target, display_device::stream_request_mode_t {2560, 1440, 120, true});
    EXPECT_FALSE(claim);
    EXPECT_EQ(state->manager->apply_count(), 1);
    EXPECT_EQ(state->manager->progress().revert_calls, 1);
    EXPECT_EQ(state->hdr_state, hdr_state_e::Disabled);
    EXPECT_EQ(state->events, (std::vector<std::string> {"hdr:on:active=1:count=2", "apply:1", "hdr:off:active=0:count=1"}));
  }

  // Early-return active extend branch: HDR toggle keeps MttVDD active but drops the physical monitor; detect broken topology and re-apply.
  {
    auto phys = active_display("phys", true, 0);
    phys.m_info->m_resolution = {2560, 1440};
    auto vdd = active_display("virtual", false, 2560);
    vdd.m_info->m_resolution = {1920, 1080};
    vdd.m_info->m_refresh_rate = rational_t {60, 1};
    vdd.m_info->m_hdr_state = hdr_state_e::Disabled;
    const display_device::EnumeratedDeviceList initial {phys, vdd};
    const display_device::EnumeratedDeviceList snapped {{.m_device_id = "phys", .m_friendly_name = "Physical"}, vdd};
    auto state = install(initial, hdr_state_e::Disabled, mode_t {1920, 1080, 60}, true, snapped);
    state->manager->set_on_apply([state, initial](const int call_number, const display_device::SingleDisplayConfiguration &) -> std::optional<display_device::SettingsManagerInterface::ApplyResult> {
      state->events.push_back(std::format("apply:{}", call_number));
      state->manager->set_devices(initial);
      return display_device::SettingsManagerInterface::ApplyResult::Ok;
    });

    const auto target = display_device::select_stream_display(extend, initial, "", {"virtual"});
    auto claim = display_device::prepare_stream_display(extend, target, display_device::stream_request_mode_t {2560, 1440, 120, true});
    ASSERT_TRUE(claim);
    EXPECT_EQ(state->manager->apply_count(), 1);
    EXPECT_EQ(state->events, (std::vector<std::string> {"hdr:on:active=1:count=2", "apply:1", "mode:2560x1440@120:active=1"}));
    const auto active = display_device::enumerate_devices();
    EXPECT_EQ(make_active_count(active), 2);
    EXPECT_TRUE(is_active(active, "phys"));
    EXPECT_TRUE(is_active(active, "virtual"));

    claim.reset();
    EXPECT_EQ(state->hdr_state, hdr_state_e::Disabled);
    EXPECT_EQ(state->manager->progress().revert_calls, 1);
  }

  // Early-return already-sole secondary branch: HDR toggle snaps back to [phys, virtual]; re-apply once with hint, then apply mode.
  {
    const auto recovery_file = std::filesystem::current_path() / std::format("hdr-snapback-sole-{}.json", std::chrono::steady_clock::now().time_since_epoch().count());
    auto cleanup = util::fail_guard([&] {
      std::error_code ec;
      std::filesystem::remove(recovery_file, ec);
    });
    auto phys = active_display("phys", true, 0);
    auto vdd_sole = active_display("virtual", true, 0);
    vdd_sole.m_info->m_resolution = {1920, 1080};
    vdd_sole.m_info->m_refresh_rate = rational_t {60, 1};
    vdd_sole.m_info->m_hdr_state = hdr_state_e::Disabled;
    const display_device::EnumeratedDeviceList initial {{.m_device_id = "phys", .m_friendly_name = "Physical"}, vdd_sole};
    auto vdd_ext = active_display("virtual", false, 2560);
    vdd_ext.m_info->m_resolution = {1920, 1080};
    const display_device::EnumeratedDeviceList snapped {phys, vdd_ext};
    auto state = install(initial, hdr_state_e::Disabled, mode_t {1920, 1080, 60}, true, snapped);
    display_device::test_set_secondary_recovery_file(recovery_file);

    const auto target = display_device::select_stream_display(secondary, initial, "", {"virtual"});
    ASSERT_TRUE(target.already_sole);
    auto claim = display_device::prepare_stream_display(secondary, target, display_device::stream_request_mode_t {2560, 1440, 120, true});
    ASSERT_TRUE(claim);
    EXPECT_EQ(state->manager->apply_count(), 1);
    ASSERT_EQ(state->hints.size(), 1U);
    ASSERT_TRUE(state->hints[0].has_value());
    EXPECT_EQ(*state->hints[0], (std::pair<std::string, resolution_t> {"virtual", {2560, 1440}}));
    EXPECT_EQ(state->events, (std::vector<std::string> {"hdr:on:active=1:count=1", "apply:1", "mode:2560x1440@120:active=1"}));
    const auto active = display_device::enumerate_devices();
    EXPECT_EQ(make_active_count(active), 1);
    EXPECT_TRUE(is_active(active, "virtual"));
    claim.reset();
  }

  // Failure safety: if single post-HDR re-apply fails, return null claim (no loop) and clear newly created recovery snapshot.
  {
    const auto recovery_file = std::filesystem::current_path() / std::format("hdr-snapback-fail-{}.json", std::chrono::steady_clock::now().time_since_epoch().count());
    auto cleanup = util::fail_guard([&] {
      std::error_code ec;
      std::filesystem::remove(recovery_file, ec);
    });
    auto phys = active_display("phys", true, 0);
    phys.m_info->m_resolution = {2560, 1440};
    const display_device::EnumeratedDeviceList initial {phys, {.m_device_id = "virtual", .m_friendly_name = "Virtual"}};
    auto state = install(initial, hdr_state_e::Disabled, std::nullopt, true, initial, display_device::SettingsManagerInterface::ApplyResult::DevicePrepFailed);
    display_device::test_set_secondary_recovery_file(recovery_file);

    const auto target = display_device::select_stream_display(secondary, initial, "", {"virtual"});
    auto claim = display_device::prepare_stream_display(secondary, target, display_device::stream_request_mode_t {2560, 1440, 120, true});
    EXPECT_FALSE(claim);
    EXPECT_EQ(state->manager->apply_count(), 2);
    EXPECT_FALSE(display_device::test_has_secondary_recovery());
    EXPECT_FALSE(std::filesystem::exists(recovery_file));
  }
}
