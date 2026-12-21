/**
 * @file src/display_device.cpp
 * @brief Definitions for display device handling.
 */
// header include
#include "display_device.h"

// standard includes
#include <algorithm>
#include <array>
#include <atomic>
#include <cctype>
#include <cmath>
#include <cstdint>
#include <format>
#include <fstream>
#include <functional>
#include <limits>
#include <mutex>
#include <optional>
#include <regex>
#include <string_view>
#include <thread>
#include <utility>
#include <vector>

// lib includes
#include <boost/algorithm/string.hpp>
#include <display_device/audio_context_interface.h>
#include <display_device/file_settings_persistence.h>
#include <display_device/json.h>
#include <display_device/retry_scheduler.h>
#include <display_device/settings_manager_interface.h>
#include <nlohmann/json.hpp>

// local includes
#include "audio.h"
#include "config.h"
#include "platform/common.h"
#include "rtsp.h"

// platform-specific includes
#ifdef _WIN32
// clang-format off
  // windows.h must precede cfgmgr32.h and setupapi.h for base Win32 types.
  #include <windows.h>
// clang-format on

  #include "platform/windows/utf_utils.h"

  #include <cfgmgr32.h>
  #include <display_device/windows/settings_manager.h>
  #include <display_device/windows/win_api_layer.h>
  #include <display_device/windows/win_api_utils.h>
  #include <display_device/windows/win_display_device.h>
  #include <setupapi.h>
#endif

#ifdef __APPLE__
  #include "platform/macos/lock_screen.h"
  #include "platform/macos/secondary_display.h"
  #include "platform/macos/virtual_display.h"

  #include <display_device/macos/display_power.h>
  #include <display_device/macos/mac_api_layer.h>
  #include <display_device/macos/mac_display_device.h>
  #include <display_device/macos/settings_manager.h>
#endif

namespace display_device {
  namespace {
    constexpr std::chrono::milliseconds DEFAULT_RETRY_INTERVAL {5000};
    constexpr std::array<std::chrono::milliseconds, 3> REVERT_BACKOFF_INTERVALS {
      std::chrono::milliseconds {2000},
      std::chrono::milliseconds {5000},
      std::chrono::milliseconds {10000},
    };

    using topology_groups_t = std::vector<std::vector<std::string>>;

    /** @brief SideLantern-owned snapshot used to recover from secondary-only display sessions. */
    struct secondary_display_recovery_t {
      topology_groups_t original_topology;  ///< Active topology groups captured before entering secondary mode.
      std::string original_primary_device_id;  ///< Stable device ID of the primary display before entering secondary mode.
      std::string virtual_device_id;  ///< Stable device ID of the secondary/virtual display used for the session.
    };

    /**
     * @brief Load a persisted secondary display recovery snapshot from JSON.
     * @param path File path to read.
     * @return Parsed recovery snapshot when valid, otherwise `std::nullopt`.
     */
    std::optional<secondary_display_recovery_t> load_secondary_recovery_file(const std::filesystem::path &path) {
      if (path.empty()) {
        return std::nullopt;
      }
      std::ifstream file {path, std::ios::binary};
      if (!file) {
        return std::nullopt;
      }
      const auto json = nlohmann::json::parse(file, nullptr, false);
      if (!json.is_object()) {
        return std::nullopt;
      }
      const auto topology_it = json.find("original_topology");
      const auto primary_it = json.find("original_primary_device_id");
      const auto virtual_it = json.find("virtual_device_id");
      if (topology_it == json.end() || !topology_it->is_array() || topology_it->empty() ||
          primary_it == json.end() || !primary_it->is_string()) {
        return std::nullopt;
      }
      const std::string primary_id = primary_it->get<std::string>();
      if (primary_id.empty()) {
        return std::nullopt;
      }
      topology_groups_t topology;
      topology.reserve(topology_it->size());
      for (const auto &group_json : *topology_it) {
        if (!group_json.is_array() || group_json.empty()) {
          return std::nullopt;
        }
        std::vector<std::string> group;
        group.reserve(group_json.size());
        for (const auto &id_json : group_json) {
          if (!id_json.is_string()) {
            return std::nullopt;
          }
          auto id = id_json.get<std::string>();
          if (id.empty()) {
            return std::nullopt;
          }
          group.push_back(std::move(id));
        }
        topology.push_back(std::move(group));
      }
      std::string virtual_id;
      if (virtual_it != json.end() && virtual_it->is_string()) {
        virtual_id = virtual_it->get<std::string>();
      }
      return secondary_display_recovery_t {
        .original_topology = std::move(topology),
        .original_primary_device_id = primary_id,
        .virtual_device_id = std::move(virtual_id),
      };
    }

    /**
     * @brief Atomically persist a secondary display recovery snapshot to JSON.
     * @param path File path to write.
     * @param recovery Snapshot data to serialize.
     */
    void save_secondary_recovery_file(const std::filesystem::path &path, const secondary_display_recovery_t &recovery) {
      if (path.empty()) {
        return;
      }
      const nlohmann::json json {
        {"original_topology", recovery.original_topology},
        {"original_primary_device_id", recovery.original_primary_device_id},
        {"virtual_device_id", recovery.virtual_device_id},
      };
      auto temporary = path;
      temporary += ".tmp";
      std::ofstream file {temporary, std::ios::binary | std::ios::trunc};
      file << json.dump(2) << '\n';
      file.close();
      std::error_code error;
      if (file) {
        std::filesystem::rename(temporary, path, error);
        if (!error) {
          return;
        }
      }
      BOOST_LOG(warning) << "Could not persist secondary display recovery snapshot at " << path;
      std::filesystem::remove(temporary, error);
    }

    /**
     * @brief Remove the persisted secondary display recovery snapshot file if present.
     * @param path File path to remove.
     */
    void remove_secondary_recovery_file(const std::filesystem::path &path) {
      if (path.empty()) {
        return;
      }
      std::error_code error;
      std::filesystem::remove(path, error);
      if (error) {
        BOOST_LOG(warning) << "Could not remove secondary display recovery snapshot at " << path << ": " << error.message();
      }
    }

    /**
     * @brief Thread-safe leaf container for the active secondary display recovery snapshot and its backing file.
     *
     * Lock ordering: this mutex is always a leaf lock and must never call back into `DD_DATA.mutex`
     * or `RetryScheduler`.
     */
    class secondary_recovery_state_t {
    public:
      /**
       * @brief Configure the backing file path and optionally load an existing recovery snapshot from disk.
       * @param path Backing JSON file path, or empty for memory-only tracking.
       * @param load_existing When true, load any valid recovery snapshot currently stored at `path`.
       */
      void set_file(std::filesystem::path path, const bool load_existing) {
        std::lock_guard lock {mutex};
        file_path = std::move(path);
        snapshot = load_existing ? load_secondary_recovery_file(file_path) : std::nullopt;
      }

      /**
       * @brief Return a copy of the currently active recovery snapshot.
       * @return Snapshot if active, otherwise `std::nullopt`.
       */
      [[nodiscard]] std::optional<secondary_display_recovery_t> get() const {
        std::lock_guard lock {mutex};
        return snapshot;
      }

      /**
       * @brief Report whether a recovery snapshot is currently active.
       * @return True when a snapshot is held in memory.
       */
      [[nodiscard]] bool has_recovery() const {
        std::lock_guard lock {mutex};
        return snapshot.has_value();
      }

      /**
       * @brief Store a recovery snapshot in memory and persist it when a backing file is configured.
       * @param next Recovery snapshot to save.
       */
      void store(secondary_display_recovery_t next) {
        std::lock_guard lock {mutex};
        snapshot = std::move(next);
        if (!file_path.empty()) {
          save_secondary_recovery_file(file_path, *snapshot);
        }
      }

      /**
       * @brief Clear the recovery snapshot from memory and remove its backing file.
       */
      void clear() {
        std::lock_guard lock {mutex};
        snapshot.reset();
        if (!file_path.empty()) {
          remove_secondary_recovery_file(file_path);
        }
      }

    private:
      mutable std::mutex mutex {};  ///< Leaf mutex guarding `file_path` and `snapshot`.
      std::filesystem::path file_path {};  ///< Backing JSON file path for crash/reboot recovery.
      std::optional<secondary_display_recovery_t> snapshot {};  ///< Active recovery snapshot, if any.
    };

    /**
     * @brief Build active topology groups from an enumerated display list by grouping displays that share an origin.
     * @param devices Enumerated display snapshot.
     * @return Topology groups containing active display device IDs.
     */
    topology_groups_t build_topology_from_devices(const EnumeratedDeviceList &devices) {
      std::vector<std::pair<Point, std::size_t>> origin_to_index;
      topology_groups_t topology;
      for (const auto &device : devices) {
        if (!device.m_info || device.m_device_id.empty()) {
          continue;
        }
        const auto it = std::ranges::find_if(origin_to_index, [&](const auto &entry) {
          return entry.first == device.m_info->m_origin_point;
        });
        if (it == origin_to_index.end()) {
          origin_to_index.emplace_back(device.m_info->m_origin_point, topology.size());
          topology.push_back({device.m_device_id});
        } else {
          topology[it->second].push_back(device.m_device_id);
        }
      }
      return topology;
    }

    /**
     * @brief Check whether a display device ID is currently active in the snapshot.
     * @param devices Enumerated display snapshot.
     * @param device_id Stable display device ID to look up.
     * @return True when the device is present and active.
     */
    bool is_device_active(const EnumeratedDeviceList &devices, std::string_view device_id) {
      return !device_id.empty() && std::ranges::any_of(devices, [&](const auto &device) {
        return device.m_device_id == device_id && device.m_info.has_value();
      });
    }

    /**
     * @brief Check whether a display device ID is currently active and marked primary.
     * @param devices Enumerated display snapshot.
     * @param device_id Stable display device ID to look up.
     * @return True when the device is present, active, and primary.
     */
    bool is_device_active_and_primary(const EnumeratedDeviceList &devices, std::string_view device_id) {
      return !device_id.empty() && std::ranges::any_of(devices, [&](const auto &device) {
        return device.m_device_id == device_id && device.m_info.has_value() && device.m_info->m_primary;
      });
    }

    /**
     * @brief Check whether a display device ID is enumerated (active or inactive) in the snapshot.
     * @param devices Enumerated display snapshot.
     * @param device_id Stable display device ID to look up.
     * @return True when the device is present in `devices`.
     */
    bool is_device_enumerated(const EnumeratedDeviceList &devices, std::string_view device_id) {
      return !device_id.empty() && std::ranges::any_of(devices, [&](const auto &device) {
        return device.m_device_id == device_id;
      });
    }

    /**
     * @brief Return whether any device required by a secondary recovery snapshot is missing from enumeration.
     * @param devices Enumerated display snapshot.
     * @param recovery Saved secondary display recovery snapshot.
     * @return True when at least one device from `original_topology` (or `original_primary_device_id`) is not enumerated.
     */
    bool any_recovery_device_missing(const EnumeratedDeviceList &devices, const secondary_display_recovery_t &recovery) {
      if (!recovery.original_primary_device_id.empty() && !is_device_enumerated(devices, recovery.original_primary_device_id)) {
        return true;
      }
      for (const auto &group : recovery.original_topology) {
        for (const auto &id : group) {
          if (!is_device_enumerated(devices, id)) {
            return true;
          }
        }
      }
      return false;
    }

    /**
     * @brief Filter a saved recovery topology down to the subset of devices currently enumerated.
     * @param devices Enumerated display snapshot.
     * @param recovery Saved secondary display recovery snapshot.
     * @return Filtered topology containing only enumerated displays, ensuring the original primary is included when enumerated.
     */
    topology_groups_t build_available_recovery_topology(const EnumeratedDeviceList &devices, const secondary_display_recovery_t &recovery) {
      topology_groups_t filtered;
      bool primary_included = false;
      for (const auto &group : recovery.original_topology) {
        std::vector<std::string> available_group;
        for (const auto &id : group) {
          if (is_device_enumerated(devices, id)) {
            if (id == recovery.original_primary_device_id) {
              primary_included = true;
            }
            available_group.push_back(id);
          }
        }
        if (!available_group.empty()) {
          filtered.push_back(std::move(available_group));
        }
      }
      if (!primary_included && is_device_enumerated(devices, recovery.original_primary_device_id)) {
        filtered.insert(filtered.begin(), {recovery.original_primary_device_id});
      }
      return filtered;
    }

    /**
     * @brief Synthesize a recovery snapshot from inactive non-virtual display(s) when already stuck on a sole virtual display.
     * @param devices Enumerated display snapshot.
     * @param target_device_id Stable device ID of the sole active virtual display.
     * @param virtual_targets Verified virtual display IDs to exclude from physical recovery targets.
     * @return Synthesized recovery snapshot, or `std::nullopt` when no inactive non-virtual display exists.
     */
    std::optional<secondary_display_recovery_t> synthesize_secondary_recovery(
      const EnumeratedDeviceList &devices,
      const std::string &target_device_id,
      const StringSet &virtual_targets
    ) {
      topology_groups_t original_topology;
      std::string primary_id;
      for (const auto &device : devices) {
        if (device.m_device_id.empty() || device.m_info.has_value() ||
            device.m_device_id == target_device_id || virtual_targets.contains(device.m_device_id)) {
          continue;
        }
        original_topology.push_back({device.m_device_id});
        if (primary_id.empty() || device.m_is_internal) {
          primary_id = device.m_device_id;
        }
      }
      if (original_topology.empty() || primary_id.empty()) {
        return std::nullopt;
      }
      return secondary_display_recovery_t {
        .original_topology = std::move(original_topology),
        .original_primary_device_id = std::move(primary_id),
        .virtual_device_id = target_device_id,
      };
    }

    /** @brief Outcome of verifying and attempting to restore a secondary display recovery snapshot. */
    enum class recovery_check_e {
      no_recovery,  ///< No secondary display recovery snapshot is active.
      restored,  ///< The original primary display is verified active and primary; snapshot cleared.
      waiting_for_missing_device,  ///< A device required by the recovery snapshot is not currently enumerated.
      retry,  ///< Recovery devices are enumerated, but the original primary is not yet restored as active primary.
    };

    /**
     * @brief Persistence wrapper that remembers whether a settings record is still stored.
     *
     * `revertSettings()` returns success both when the original layout is fully restored and when an
     * unplugged display's settings are intentionally kept. The kept record is the library's signal that
     * another revert is still required: a store leaves the record in place, and a clear removes it.
     */
    class watched_settings_persistence_t: public SettingsPersistenceInterface {
    public:
      /**
       * @brief Wrap a persistence implementation and adopt its current contents.
       * @param inner Persistence implementation that reads and writes the record.
       */
      explicit watched_settings_persistence_t(std::shared_ptr<SettingsPersistenceInterface> inner):
          inner {std::move(inner)} {
        if (const auto loaded {this->inner->load()}; loaded && !loaded->empty()) {
          pending_restores = true;
        }
      }

      /**
       * @copydoc SettingsPersistenceInterface::store
       */
      [[nodiscard]] bool store(const std::vector<std::uint8_t> &data) override {
        if (!inner->store(data)) {
          return false;
        }

        pending_restores = !data.empty();
        return true;
      }

      /**
       * @copydoc SettingsPersistenceInterface::load
       */
      [[nodiscard]] std::optional<std::vector<std::uint8_t>> load() const override {
        return inner->load();
      }

      /**
       * @copydoc SettingsPersistenceInterface::clear
       */
      [[nodiscard]] bool clear() override {
        if (!inner->clear()) {
          return false;
        }

        pending_restores = false;
        return true;
      }

      /**
       * @brief Report whether a settings record is still stored.
       * @return True when a previous store has not been cleared.
       */
      [[nodiscard]] bool has_pending_restores() const {
        return pending_restores.load();
      }

    private:
      std::shared_ptr<SettingsPersistenceInterface> inner;  ///< Persistence implementation that owns the stored bytes.
      std::atomic_bool pending_restores {false};  ///< True while a non-empty settings record is stored.
    };

    /** @brief Virtual desktop state sampled before the session starts streaming. */
    struct virtual_resolution_observation_t {
      std::string device_id;  ///< Stable ID of the virtual display.
      Resolution initial;  ///< Desktop resolution after temporary layout preparation.
    };

    /** @brief Saved mode to restore when an already-active Windows MttVDD display was auto-adapted for a stream. */
    struct windows_virtual_mode_restore_t {
      std::string device_id;  ///< Stable display device ID to restore.
      Resolution resolution;  ///< Previous resolution before stream auto-adaptation.
      std::optional<unsigned int> refresh_rate;  ///< Previous refresh rate in Hz when known.
    };

    /** @brief Saved HDR state to restore when a Windows MttVDD display's HDR state was changed for a stream. */
    struct windows_virtual_hdr_restore_t {
      std::string device_id;  ///< Stable display device ID to restore.
      HdrState state;  ///< Previous HDR state before stream adaptation.
    };

    /** @brief Pending virtual display restorations retained across revert retries and flushes. */
    struct pending_virtual_restores_t {
      std::optional<windows_virtual_mode_restore_t> mode;  ///< Pending Windows virtual mode restore.
      std::optional<windows_virtual_hdr_restore_t> hdr;  ///< Pending Windows virtual HDR restore.
      std::optional<std::pair<std::string, Resolution>> resolution;  ///< Pending virtual desktop resolution restore.
    };

    /**
     * @brief Thread-safe leaf container for pending virtual display restores across retries and flushes.
     *
     * Lock ordering: this mutex is always a leaf lock and must never call back into `DD_DATA.mutex`
     * or `RetryScheduler`.
     */
    class pending_virtual_restores_state_t {
    public:
      /**
       * @brief Merge any non-empty restore entries into the pending state and return the merged snapshot.
       * @param mode Optional Windows virtual mode restore.
       * @param hdr Optional Windows virtual HDR restore.
       * @param resolution Optional virtual desktop resolution restore.
       * @return Current merged pending restore snapshot.
       */
      [[nodiscard]] pending_virtual_restores_t merge(
        const std::optional<windows_virtual_mode_restore_t> &mode,
        const std::optional<windows_virtual_hdr_restore_t> &hdr,
        const std::optional<std::pair<std::string, Resolution>> &resolution
      ) {
        std::lock_guard lock {mutex};
        if (mode) {
          state.mode = mode;
        }
        if (hdr) {
          state.hdr = hdr;
        }
        if (resolution) {
          state.resolution = resolution;
        }
        return state;
      }

      /**
       * @brief Return a copy of the currently pending virtual restore entries.
       * @return Pending restore snapshot.
       */
      [[nodiscard]] pending_virtual_restores_t get() const {
        std::lock_guard lock {mutex};
        return state;
      }

      /**
       * @brief Clear all pending virtual restore entries once revert completes or is reset.
       */
      void clear() {
        std::lock_guard lock {mutex};
        state = {};
      }

    private:
      mutable std::mutex mutex {};  ///< Leaf mutex guarding `state`.
      pending_virtual_restores_t state {};  ///< Pending virtual display restore state.
    };

    using apply_virtual_resolution_fn_t = std::function<bool(const std::string &, const Resolution &)>;
    using apply_virtual_mode_fn_t = std::function<bool(const std::string &, const Resolution &, std::optional<unsigned int>)>;
    using enumerate_virtual_modes_fn_t = std::function<std::vector<virtual_display_mode_t>(const std::string &, std::optional<virtual_display_mode_t> &)>;
    using set_pending_single_display_mode_fn_t = std::function<void(std::optional<std::pair<std::string, Resolution>>)>;
    using get_virtual_hdr_state_fn_t = std::function<std::optional<HdrState>(const std::string &)>;
    using set_virtual_hdr_state_fn_t = std::function<bool(const std::string &, HdrState)>;
    using get_current_topology_fn_t = std::function<topology_groups_t()>;
    using try_restore_supplied_topology_fn_t = std::function<bool(const topology_groups_t &)>;
    using set_as_primary_fn_t = std::function<bool(const std::string &)>;
    using set_reverting_topology_fn_t = std::function<void(bool)>;

    class stream_display_claim_t;

    /**
     * @brief A global for the settings manager interface and other settings whose lifetime is managed by `display_device::init(...)`.
     */
    struct {
      std::mutex mutex {};
      std::chrono::milliseconds config_revert_delay {0};
      bool immediate_revert_active {false};  ///< True when an immediate (`try_indefinitely`) revert was scheduled most recently.
      std::unique_ptr<RetryScheduler<SettingsManagerInterface>> sm_instance {nullptr};
      std::shared_ptr<watched_settings_persistence_t> persistence_watch {};  ///< Observes whether revert left settings stored.
      std::shared_ptr<secondary_recovery_state_t> secondary_recovery_state {std::make_shared<secondary_recovery_state_t>()};  ///< Tracks SideLantern secondary recovery state across revert retries and restarts.
      std::shared_ptr<pending_virtual_restores_state_t> pending_virtual_restores_state {std::make_shared<pending_virtual_restores_state_t>()};  ///< Retains pending virtual display restores across retries and flushes.
      std::filesystem::path virtual_resolution_file;  ///< Per-profile store separate from temporary layout recovery.
      std::optional<virtual_resolution_observation_t> virtual_resolution;  ///< Active virtual screen whose desktop mode may have changed.
      apply_virtual_resolution_fn_t apply_virtual_resolution {};  ///< Applies a virtual display's resolution without recording it for revert.
      apply_virtual_mode_fn_t apply_virtual_mode {};  ///< Applies a virtual display's resolution and optional refresh rate without recording it for revert.
      enumerate_virtual_modes_fn_t enumerate_virtual_modes {};  ///< Enumerates live modes and current mode for an active virtual display.
      set_pending_single_display_mode_fn_t set_pending_single_display_mode {};  ///< Hints an atomic single-display resolution for the next topology switch.
      get_virtual_hdr_state_fn_t get_virtual_hdr_state {};  ///< Queries the current HDR state of an active virtual display.
      set_virtual_hdr_state_fn_t set_virtual_hdr_state {};  ///< Applies a requested HDR state to an active virtual display.
      get_current_topology_fn_t get_current_topology {};  ///< Queries the current active topology groups on platforms that support it.
      try_restore_supplied_topology_fn_t try_restore_supplied_topology {};  ///< Restores a saved topology using the CCD DB first, falling back to temporary supplied config.
      set_as_primary_fn_t set_as_primary {};  ///< Promotes an active display to primary during secondary recovery.
      set_reverting_topology_fn_t set_reverting_topology {};  ///< Marks the display device wrapper as reverting so `SDC_TOPOLOGY_SUPPLIED` is attempted first.
      std::weak_ptr<stream_display_claim_t> active_stream_claim {};  ///< Active stream display claim for mid-stream virtual display mode sync.
#ifdef SUNSHINE_TESTS
      std::optional<std::chrono::milliseconds> test_retry_interval {};  ///< Override for the revert retry delay.
#endif
    } DD_DATA;

    /**
     * @brief Extract a rounded integer refresh rate in Hz from a libdisplaydevice floating point value.
     * @param rate Refresh rate stored as double or Rational.
     * @return Rounded integer Hz, or 0 when unavailable/invalid.
     */
    unsigned int rounded_refresh_rate(const FloatingPoint &rate) {
      return std::visit([](const auto &value) -> unsigned int {
        using value_t = std::decay_t<decltype(value)>;
        if constexpr (std::is_same_v<value_t, double>) {
          return value > 1.0 ? static_cast<unsigned int>(std::llround(value)) : 0U;
        } else {
          if (value.m_denominator == 0) {
            return 0U;
          }
          const double hz = static_cast<double>(value.m_numerator) / static_cast<double>(value.m_denominator);
          return hz > 1.0 ? static_cast<unsigned int>(std::llround(hz)) : 0U;
        }
      },
                        rate);
    }

    /**
     * @brief Convert an HDR state enum value to a readable log label.
     * @param state HDR state value.
     * @return `"enabled"` or `"disabled"`.
     */
    std::string_view hdr_state_name(const HdrState state) {
      return state == HdrState::Enabled ? "enabled" : "disabled";
    }

    /**
     * @brief Restore a virtual display's previously captured HDR state when it differs from the current state.
     * @param restore Saved HDR restore record.
     * @param get_virtual_hdr_state Optional HDR state query callback.
     * @param set_virtual_hdr_state Optional HDR state setter callback.
     */
    void restore_virtual_hdr_state(
      const windows_virtual_hdr_restore_t &restore,
      const get_virtual_hdr_state_fn_t &get_virtual_hdr_state,
      const set_virtual_hdr_state_fn_t &set_virtual_hdr_state
    ) {
      if (!set_virtual_hdr_state) {
        return;
      }
      if (get_virtual_hdr_state) {
        const auto current = get_virtual_hdr_state(restore.device_id);
        if (!current || *current == restore.state) {
          return;
        }
      }
      if (!set_virtual_hdr_state(restore.device_id, restore.state)) {
        BOOST_LOG(warning) << "Could not restore virtual display HDR state for " << restore.device_id
                           << " to " << hdr_state_name(restore.state) << '.';
      }
    }

    /**
     * @brief Helper class for capturing audio context when the API demands it.
     *
     * The capture is needed to be done in case some of the displays are going
     * to be deactivated before the stream starts. In this case the audio context
     * will be captured for this display and can be restored once it is turned back.
     */
    class sunshine_audio_context_t: public AudioContextInterface {
    public:
      [[nodiscard]] bool capture() override {
        return context_scheduler.execute([](auto &audio_context) {
          // Explicitly releasing the context first in case it was not release yet so that it can be potentially cleaned up.
          audio_context = boost::none;
          audio_context = audio_context_t {};

          // Always say that we have captured it successfully as otherwise the settings change procedure will be aborted.
          return true;
        });
      }

      [[nodiscard]] bool isCaptured() const override {
        return context_scheduler.execute([](const auto &audio_context) {
          if (audio_context) {
            // In case we still have context we need to check whether it was released or not.
            // If it was released we can pretend that we no longer have it as it will be immediately cleaned up in `capture` method before we acquire new context.
            return !audio_context->released;
          }

          return false;
        });
      }

      void release() override {
        context_scheduler.schedule([](auto &audio_context, auto &stop_token) {
          if (audio_context) {
            audio_context->released = true;

            const auto *audio_ctx_ptr = audio_context->audio_ctx_ref.get();
            if (audio_ctx_ptr && !audio::is_audio_ctx_sink_available(*audio_ctx_ptr) && audio_context->retry_counter > 0) {
              // It is possible that the audio sink is not immediately available after the display is turned on.
              // Therefore, we will hold on to the audio context a little longer, until it is either available
              // or we time out.
              --audio_context->retry_counter;
              return;
            }
          }

          audio_context = boost::none;
          stop_token.requestStop();
        },
                                   SchedulerOptions {.m_sleep_durations = {2s}});
      }

    private:
      struct audio_context_t {
        /**
         * @brief A reference to the audio context that will automatically extend the audio session.
         * @note It is auto-initialized here for convenience.
         */
        decltype(audio::get_audio_ctx_ref()) audio_ctx_ref {audio::get_audio_ctx_ref()};

        /**
         * @brief Will be set to true if the capture was released, but we still have to keep the context around, because the device is not available.
         */
        bool released {false};

        /**
         * @brief How many times to check if the audio sink is available before giving up.
         */
        int retry_counter {15};
      };

      RetryScheduler<boost::optional<audio_context_t>> context_scheduler {std::make_unique<boost::optional<audio_context_t>>(boost::none)};
    };

    /**
     * @brief Convert string to unsigned int.
     * @note For random reason there is std::stoi, but not std::stou...
     * @param value String to be converted
     * @return Parsed unsigned integer.
     */
    unsigned int stou(const std::string &value) {
      unsigned long result {std::stoul(value)};
      if (result > std::numeric_limits<unsigned int>::max()) {
        throw std::out_of_range("stou");
      }
      return (int) result;
    }

#ifdef __APPLE__
    bool is_unsigned_integer(std::string_view value) {
      return !value.empty() && std::ranges::all_of(value, [](unsigned char character) {
        return std::isdigit(character);
      });
    }
#endif

    std::string_view apply_result_name(SettingsManagerInterface::ApplyResult result) {
      using enum SettingsManagerInterface::ApplyResult;

      switch (result) {
        case Ok:
          return "Ok";
        case ApiTemporarilyUnavailable:
          return "ApiTemporarilyUnavailable";
        case DevicePrepFailed:
          return "DevicePrepFailed";
        case PrimaryDevicePrepFailed:
          return "PrimaryDevicePrepFailed";
        case DisplayModePrepFailed:
          return "DisplayModePrepFailed";
        case HdrStatePrepFailed:
          return "HdrStatePrepFailed";
        case PersistenceSaveFailed:
          return "PersistenceSaveFailed";
      }

      return "Unknown";
    }

    /**
     * @brief Parse resolution value from the string.
     * @param input String to be parsed.
     * @param output Reference to output variable to fill in.
     * @returns True on successful parsing (empty string allowed), false otherwise.
     *
     * @examples
     * std::optional<Resolution> resolution;
     * if (parse_resolution_string("1920x1080", resolution)) {
     *   if (resolution) {
     *     BOOST_LOG(info) << "Value was specified";
     *   }
     *   else {
     *     BOOST_LOG(info) << "Value was empty";
     *   }
     * }
     * @examples_end
     */
    bool parse_resolution_string(const std::string &input, std::optional<Resolution> &output) {
      const std::string trimmed_input {boost::algorithm::trim_copy(input)};
      const std::regex resolution_regex {R"(^(\d+)x(\d+)$)"};

      if (std::smatch match; std::regex_match(trimmed_input, match, resolution_regex)) {
        try {
          output = Resolution {
            stou(match[1].str()),
            stou(match[2].str())
          };
          return true;
        } catch (const std::out_of_range &) {
          BOOST_LOG(error) << "Failed to parse resolution string " << trimmed_input << " (number out of range).";
        } catch (const std::exception &err) {
          BOOST_LOG(error) << "Failed to parse resolution string " << trimmed_input << ":\n"
                           << err.what();
        }
      } else {
        if (trimmed_input.empty()) {
          output = std::nullopt;
          return true;
        }

        BOOST_LOG(error) << "Failed to parse resolution string " << trimmed_input << R"(. It must match a "1920x1080" pattern!)";
      }

      return false;
    }

    /**
     * @brief Parse refresh rate value from the string.
     * @param input String to be parsed.
     * @param output Reference to output variable to fill in.
     * @param allow_decimal_point Specify whether the decimal point is allowed or not.
     * @returns True on successful parsing (empty string allowed), false otherwise.
     *
     * @examples
     * std::optional<FloatingPoint> refresh_rate;
     * if (parse_refresh_rate_string("59.95", refresh_rate)) {
     *   if (refresh_rate) {
     *     BOOST_LOG(info) << "Value was specified";
     *   }
     *   else {
     *     BOOST_LOG(info) << "Value was empty";
     *   }
     * }
     * @examples_end
     */
    bool parse_refresh_rate_string(const std::string &input, std::optional<FloatingPoint> &output, const bool allow_decimal_point = true) {
      static const auto is_zero {[](const auto &character) {
        return character == '0';
      }};
      const std::string trimmed_input {boost::algorithm::trim_copy(input)};
      const std::regex refresh_rate_regex {allow_decimal_point ? R"(^(\d+)(?:\.(\d+))?$)" : R"(^(\d+)$)"};

      if (std::smatch match; std::regex_match(trimmed_input, match, refresh_rate_regex)) {
        try {
          // Here we are trimming zeros from the string to possibly reduce out of bounds case
          std::string trimmed_match_1 {boost::algorithm::trim_left_copy_if(match[1].str(), is_zero)};
          if (trimmed_match_1.empty()) {
            trimmed_match_1 = "0"s;  // Just in case ALL the string is full of zeros, we want to leave one
          }

          std::string trimmed_match_2;
          if (allow_decimal_point && match[2].matched) {
            trimmed_match_2 = boost::algorithm::trim_right_copy_if(match[2].str(), is_zero);
          }

          if (!trimmed_match_2.empty()) {
            // We have a decimal point and will have to split it into numerator and denominator.
            // For example:
            //   59.995:
            //     numerator = 59995
            //     denominator = 1000

            // We are essentially removing the decimal point here: 59.995 -> 59995
            const std::string numerator_str {trimmed_match_1 + trimmed_match_2};
            const auto numerator {stou(numerator_str)};

            // Here we are counting decimal places and calculating denominator: 10^decimal_places
            const auto denominator {static_cast<unsigned int>(std::pow(10, trimmed_match_2.size()))};

            output = Rational {numerator, denominator};
          } else {
            // We do not have a decimal point, just a valid number.
            // For example:
            //   60:
            //     numerator = 60
            //     denominator = 1
            output = Rational {stou(trimmed_match_1), 1};
          }
          return true;
        } catch (const std::out_of_range &) {
          BOOST_LOG(error) << "Failed to parse refresh rate string " << trimmed_input << " (number out of range).";
        } catch (const std::exception &err) {
          BOOST_LOG(error) << "Failed to parse refresh rate string " << trimmed_input << ":\n"
                           << err.what();
        }
      } else {
        if (trimmed_input.empty()) {
          output = std::nullopt;
          return true;
        }

        BOOST_LOG(error) << "Failed to parse refresh rate string " << trimmed_input << ". Must have a pattern of " << (allow_decimal_point ? R"("123" or "123.456")" : R"("123")") << "!";
      }

      return false;
    }

    /**
     * @brief Parse device preparation option from the user configuration and the session information.
     * @param video_config User's video related configuration.
     * @returns Parsed device preparation value we need to use.
     *          Empty optional if no preparation nor configuration shall take place.
     *
     * @examples
     * const config::video_t &video_config { config::video };
     * const auto device_prep_option = parse_device_prep_option(video_config);
     * @examples_end
     */
    std::optional<SingleDisplayConfiguration::DevicePreparation> parse_device_prep_option(const config::video_t &video_config) {
      using enum config::video_t::dd_t::config_option_e;
      using enum SingleDisplayConfiguration::DevicePreparation;

      switch (video_config.dd.configuration_option) {
        case verify_only:
          return VerifyOnly;
        case ensure_active:
          return EnsureActive;
        case ensure_primary:
          return EnsurePrimary;
        case ensure_only_display:
          return EnsureOnlyDisplay;
        case disabled:
          break;
      }

      return std::nullopt;
    }

    /**
     * @brief Parse resolution option from the user configuration and the session information.
     * @param video_config User's video related configuration.
     * @param session Session information.
     * @param config A reference to a display config object that will be modified on success.
     * @returns True on successful parsing, false otherwise.
     *
     * @examples
     * const std::shared_ptr<rtsp_stream::launch_session_t> launch_session;
     * const config::video_t &video_config { config::video };
     *
     * SingleDisplayConfiguration config;
     * const bool success = parse_resolution_option(video_config, *launch_session, config);
     * @examples_end
     */
    bool parse_resolution_option(const config::video_t &video_config, const rtsp_stream::launch_session_t &session, SingleDisplayConfiguration &config) {
      using resolution_option_e = config::video_t::dd_t::resolution_option_e;

      switch (video_config.dd.resolution_option) {
        case resolution_option_e::automatic:
          {
            if (!session.enable_sops) {
              BOOST_LOG(warning) << R"(Sunshine is configured to change resolution automatically, but the "Optimize game settings" is not set in the client! Resolution will not be changed.)";
            } else if (session.width >= 0 && session.height >= 0) {
              config.m_resolution = Resolution {
                static_cast<unsigned int>(session.width),
                static_cast<unsigned int>(session.height)
              };
            } else {
              BOOST_LOG(error) << "Resolution provided by client session config is invalid: " << session.width << "x" << session.height;
              return false;
            }
            break;
          }
        case resolution_option_e::manual:
          {
            if (!session.enable_sops) {
              BOOST_LOG(warning) << R"(Sunshine is configured to change resolution manually, but the "Optimize game settings" is not set in the client! Resolution will not be changed.)";
            } else {
              if (!parse_resolution_string(video_config.dd.manual_resolution, config.m_resolution)) {
                BOOST_LOG(error) << "Failed to parse manual resolution string!";
                return false;
              }

              if (!config.m_resolution) {
                BOOST_LOG(error) << "Manual resolution must be specified!";
                return false;
              }
            }
            break;
          }
        case resolution_option_e::disabled:
          break;
      }

      return true;
    }

    /**
     * @brief Parse refresh rate option from the user configuration and the session information.
     * @param video_config User's video related configuration.
     * @param session Session information.
     * @param config A reference to a config object that will be modified on success.
     * @returns True on successful parsing, false otherwise.
     *
     * @examples
     * const std::shared_ptr<rtsp_stream::launch_session_t> launch_session;
     * const config::video_t &video_config { config::video };
     *
     * SingleDisplayConfiguration config;
     * const bool success = parse_refresh_rate_option(video_config, *launch_session, config);
     * @examples_end
     */
    bool parse_refresh_rate_option(const config::video_t &video_config, const rtsp_stream::launch_session_t &session, SingleDisplayConfiguration &config) {
      using refresh_rate_option_e = config::video_t::dd_t::refresh_rate_option_e;

      switch (video_config.dd.refresh_rate_option) {
        case refresh_rate_option_e::automatic:
          {
            if (session.fps >= 0) {
              config.m_refresh_rate = Rational {static_cast<unsigned int>(session.fps), 1};
            } else {
              BOOST_LOG(error) << "FPS value provided by client session config is invalid: " << session.fps;
              return false;
            }
            break;
          }
        case refresh_rate_option_e::manual:
          {
            if (!parse_refresh_rate_string(video_config.dd.manual_refresh_rate, config.m_refresh_rate)) {
              BOOST_LOG(error) << "Failed to parse manual refresh rate string!";
              return false;
            }

            if (!config.m_refresh_rate) {
              BOOST_LOG(error) << "Manual refresh rate must be specified!";
              return false;
            }
            break;
          }
        case refresh_rate_option_e::disabled:
          break;
      }

      return true;
    }

    /**
     * @brief Parse HDR option from the user configuration and the session information.
     * @param video_config User's video related configuration.
     * @param session Session information.
     * @returns Parsed HDR state value we need to switch to.
     *          Empty optional if no action is required.
     *
     * @examples
     * const std::shared_ptr<rtsp_stream::launch_session_t> launch_session;
     * const config::video_t &video_config { config::video };
     * const auto hdr_option = parse_hdr_option(video_config, *launch_session);
     * @examples_end
     */
    std::optional<HdrState> parse_hdr_option(const config::video_t &video_config, const rtsp_stream::launch_session_t &session) {
      using hdr_option_e = config::video_t::dd_t::hdr_option_e;

      switch (video_config.dd.hdr_option) {
        case hdr_option_e::automatic:
          return session.enable_hdr ? HdrState::Enabled : HdrState::Disabled;
        case hdr_option_e::disabled:
          break;
      }

      return std::nullopt;
    }

    /**
     * @brief Indicates which remapping fields and config structure shall be used.
     */
    enum class remapping_type_e {
      mixed,  ///! Both reseolution and refresh rate may be remapped
      resolution_only,  ///! Only resolution will be remapped
      refresh_rate_only  ///! Only refresh rate will be remapped
    };

    /**
     * @brief Determine the ramapping type from the user config.
     * @param video_config User's video related configuration.
     * @returns Enum value if remapping can be performed, null optional if remapping shall be skipped.
     */
    std::optional<remapping_type_e> determine_remapping_type(const config::video_t &video_config) {
      using dd_t = config::video_t::dd_t;
      const bool auto_resolution {video_config.dd.resolution_option == dd_t::resolution_option_e::automatic};
      const bool auto_refresh_rate {video_config.dd.refresh_rate_option == dd_t::refresh_rate_option_e::automatic};

      if (auto_resolution && auto_refresh_rate) {
        return remapping_type_e::mixed;
      }

      if (auto_resolution) {
        return remapping_type_e::resolution_only;
      }

      if (auto_refresh_rate) {
        return remapping_type_e::refresh_rate_only;
      }

      return std::nullopt;
    }

    /**
     * @brief Enumerates supported contains remapping data parsed from the string options.
     */
    struct parsed_remapping_entry_t {
      std::optional<Resolution> requested_resolution;
      std::optional<FloatingPoint> requested_fps;
      std::optional<Resolution> final_resolution;
      std::optional<FloatingPoint> final_refresh_rate;
    };

    /**
     * @brief Check if resolution is to be mapped based on remmaping type.
     * @param type Remapping type to check.
     * @returns True if resolution is to be mapped, false otherwise.
     */
    bool is_resolution_mapped(const remapping_type_e type) {
      return type == remapping_type_e::resolution_only || type == remapping_type_e::mixed;
    }

    /**
     * @brief Check if FPS is to be mapped based on remmaping type.
     * @param type Remapping type to check.
     * @returns True if FPS is to be mapped, false otherwise.
     */
    bool is_fps_mapped(const remapping_type_e type) {
      return type == remapping_type_e::refresh_rate_only || type == remapping_type_e::mixed;
    }

    /**
     * @brief Parse the remapping entry from the config into an internal structure.
     * @param entry Entry to parse.
     * @param type Specify which entry fields should be parsed.
     * @returns Parsed structure or null optional if a necessary field could not be parsed.
     */
    std::optional<parsed_remapping_entry_t> parse_remapping_entry(const config::video_t::dd_t::mode_remapping_entry_t &entry, const remapping_type_e type) {
      parsed_remapping_entry_t result {};

      if (is_resolution_mapped(type) && (!parse_resolution_string(entry.requested_resolution, result.requested_resolution) || !parse_resolution_string(entry.final_resolution, result.final_resolution))) {
        return std::nullopt;
      }

      if (is_fps_mapped(type) && (!parse_refresh_rate_string(entry.requested_fps, result.requested_fps, false) || !parse_refresh_rate_string(entry.final_refresh_rate, result.final_refresh_rate))) {
        return std::nullopt;
      }

      return result;
    }

    /**
     * @brief Remap the the requested display mode based on the config.
     * @param video_config User's video related configuration.
     * @param session Session information.
     * @param config A reference to a config object that will be modified on success.
     * @returns True if the remapping was performed or skipped, false if remapping has failed due to invalid config.
     *
     * @examples
     * const std::shared_ptr<rtsp_stream::launch_session_t> launch_session;
     * const config::video_t &video_config { config::video };
     *
     * SingleDisplayConfiguration config;
     * const bool success = remap_display_mode_if_needed(video_config, *launch_session, config);
     * @examples_end
     */
    bool remap_display_mode_if_needed(const config::video_t &video_config, const rtsp_stream::launch_session_t &session, SingleDisplayConfiguration &config) {
      const auto remapping_type {determine_remapping_type(video_config)};
      if (!remapping_type) {
        return true;
      }

      const auto &remapping_list {[&]() {
        using enum remapping_type_e;

        switch (*remapping_type) {
          case resolution_only:
            return video_config.dd.mode_remapping.resolution_only;
          case refresh_rate_only:
            return video_config.dd.mode_remapping.refresh_rate_only;
          case mixed:
          default:
            return video_config.dd.mode_remapping.mixed;
        }
      }()};

      if (remapping_list.empty()) {
        BOOST_LOG(debug) << "No values are available for display mode remapping.";
        return true;
      }
      BOOST_LOG(debug) << "Trying to remap display modes...";

      const auto entry_to_string {[type = *remapping_type](const config::video_t::dd_t::mode_remapping_entry_t &entry) {
        const bool mapping_resolution {is_resolution_mapped(type)};
        const bool mapping_fps {is_fps_mapped(type)};

        // clang-format off
        return (mapping_resolution ? "  - requested resolution: "s + entry.requested_resolution + "\n" : "") +
               (mapping_fps ?        "  - requested FPS: "s + entry.requested_fps + "\n" : "") +
               (mapping_resolution ? "  - final resolution: "s + entry.final_resolution + "\n" : "") +
               (mapping_fps ?        "  - final refresh rate: "s + entry.final_refresh_rate : "");
        // clang-format on
      }};

      for (const auto &entry : remapping_list) {
        const auto parsed_entry {parse_remapping_entry(entry, *remapping_type)};
        if (!parsed_entry) {
          BOOST_LOG(error) << "Failed to parse remapping entry from:\n"
                           << entry_to_string(entry);
          return false;
        }

        if (!parsed_entry->final_resolution && !parsed_entry->final_refresh_rate) {
          BOOST_LOG(error) << "At least one final value must be set for remapping display modes! Entry:\n"
                           << entry_to_string(entry);
          return false;
        }

        if (!session.enable_sops && (parsed_entry->requested_resolution || parsed_entry->final_resolution)) {
          BOOST_LOG(warning) << R"(Skipping remapping entry, because the "Optimize game settings" is not set in the client! Entry:\n)"
                             << entry_to_string(entry);
          continue;
        }

        // Note: at this point config should already have parsed resolution set.
        if (parsed_entry->requested_resolution && parsed_entry->requested_resolution != config.m_resolution) {
          BOOST_LOG(verbose) << "Skipping remapping because requested resolutions do not match! Entry:\n"
                             << entry_to_string(entry);
          continue;
        }

        // Note: at this point config should already have parsed refresh rate set.
        if (parsed_entry->requested_fps && parsed_entry->requested_fps != config.m_refresh_rate) {
          BOOST_LOG(verbose) << "Skipping remapping because requested FPS do not match! Entry:\n"
                             << entry_to_string(entry);
          continue;
        }

        BOOST_LOG(info) << "Remapping requested display mode. Entry:\n"
                        << entry_to_string(entry);
        if (parsed_entry->final_resolution) {
          config.m_resolution = parsed_entry->final_resolution;
        }
        if (parsed_entry->final_refresh_rate) {
          config.m_refresh_rate = parsed_entry->final_refresh_rate;
        }
        break;
      }

      return true;
    }

#if defined(_WIN32) || defined(__APPLE__)
    /**
     * @brief Create the persistence object shared by the settings manager and the revert loop.
     * @param persistence_filepath File location for saving persistent state.
     * @return Persistence wrapper that reports whether a settings record remains stored.
     */
    std::shared_ptr<watched_settings_persistence_t> make_persistence_watch(const std::filesystem::path &persistence_filepath) {
      auto watch {std::make_shared<watched_settings_persistence_t>(std::make_shared<FileSettingsPersistence>(persistence_filepath))};
      DD_DATA.persistence_watch = watch;
      return watch;
    }
#endif

#ifdef _WIN32
    /**
     * @brief Windows display device wrapper that applies preferred virtual resolutions without recording fallback modes for revert.
     *
     * When switching to a single virtual display, Windows defaults to 1366x768 if no source mode is supplied.
     * Passing the preferred source mode atomically avoids flashing 1366x768 on entry, and applying post-topology
     * virtual resolutions directly through `WinDisplayDevice` keeps `SettingsManager` from recording 1366x768
     * as an original mode to revert to on stream exit.
     */
    class virtual_resolution_display_device_t final: public WinDisplayDeviceInterface {
    public:
      virtual_resolution_display_device_t(std::shared_ptr<WinApiLayer> api, std::shared_ptr<WinDisplayDevice> inner):
          api {std::move(api)},
          inner {std::move(inner)} {}

      void set_pending_single_display_mode(std::optional<std::pair<std::string, Resolution>> mode) {
        std::lock_guard lock {hint_mutex};
        pending_single_display_mode = std::move(mode);
      }

      /**
       * @brief Mark whether the wrapper is currently executing a revert topology switch.
       * @param reverting True to attempt `SDC_TOPOLOGY_SUPPLIED` before falling back to `inner->setTopology()`.
       */
      void set_reverting_topology(const bool reverting) {
        reverting_topology.store(reverting);
      }

      /**
       * @brief Restore a saved topology by trying Windows CCD DB (`SDC_TOPOLOGY_SUPPLIED`) first, then `inner->setTopology()`.
       * @param topology Active topology groups to restore.
       * @return True when the topology was applied and verified.
       */
      [[nodiscard]] bool restore_topology_with_fallback(const ActiveTopology &topology) {
        if (try_set_topology_supplied(topology)) {
          return true;
        }
        return inner->setTopology(topology);
      }

      [[nodiscard]] bool apply_virtual_mode_direct(
        const std::string &device_id,
        const Resolution &resolution,
        std::optional<unsigned int> refresh_rate = std::nullopt
      ) {
        auto modes = inner->getCurrentDisplayModes({device_id});
        const auto it = modes.find(device_id);
        if (it == modes.end()) {
          return false;
        }
        const auto previous_mode = it->second;
        it->second.m_resolution = resolution;
        if (refresh_rate && *refresh_rate > 1) {
          it->second.m_refresh_rate = Rational {*refresh_rate, 1};
          if (inner->setDisplayModes(modes)) {
            BOOST_LOG(info) << "Applied virtual display mode for " << device_id << ": "
                            << resolution.m_width << 'x' << resolution.m_height << '@' << *refresh_rate << "Hz.";
            return true;
          }
          BOOST_LOG(warning) << "Direct virtual mode apply via SetDisplayConfig with refresh rate " << *refresh_rate
                             << "Hz failed for " << device_id << " (" << resolution.m_width << 'x' << resolution.m_height
                             << "); trying ChangeDisplaySettingsExW fallback.";
          if (try_apply_mode_via_change_display_settings(inner->getDisplayName(device_id), resolution, *refresh_rate)) {
            return true;
          }
          BOOST_LOG(warning) << "Direct virtual mode apply with refresh rate " << *refresh_rate
                             << "Hz failed for " << device_id << "; falling back to resolution only.";
          it->second.m_refresh_rate = previous_mode.m_refresh_rate;
        }
        return inner->setDisplayModes(modes);
      }

      [[nodiscard]] bool apply_resolution_direct(const std::string &device_id, const Resolution &resolution) {
        return apply_virtual_mode_direct(device_id, resolution, std::nullopt);
      }

      [[nodiscard]] bool isApiAccessAvailable() const override {
        return inner->isApiAccessAvailable();
      }

      [[nodiscard]] EnumeratedDeviceList enumAvailableDevices() const override {
        return inner->enumAvailableDevices();
      }

      [[nodiscard]] std::string getDisplayName(const std::string &device_id) const override {
        return inner->getDisplayName(device_id);
      }

      [[nodiscard]] ActiveTopology getCurrentTopology() const override {
        return inner->getCurrentTopology();
      }

      [[nodiscard]] bool isTopologyValid(const ActiveTopology &topology) const override {
        return inner->isTopologyValid(topology);
      }

      [[nodiscard]] bool isTopologyTheSame(const ActiveTopology &lhs, const ActiveTopology &rhs) const override {
        return inner->isTopologyTheSame(lhs, rhs);
      }

      [[nodiscard]] bool setTopology(const ActiveTopology &new_topology) override {
        std::optional<std::pair<std::string, Resolution>> hint;
        {
          std::lock_guard lock {hint_mutex};
          hint = pending_single_display_mode;
        }

        if (hint && new_topology.size() == 1 && new_topology.front().size() == 1 && new_topology.front().front() == hint->first) {
          if (try_set_single_display_topology_with_resolution(new_topology, hint->first, hint->second)) {
            return true;
          }
        } else if (reverting_topology.load()) {
          if (try_set_topology_supplied(new_topology)) {
            return true;
          }
        }

        return inner->setTopology(new_topology);
      }

      [[nodiscard]] DeviceDisplayModeMap getCurrentDisplayModes(const StringSet &device_ids) const override {
        return inner->getCurrentDisplayModes(device_ids);
      }

      [[nodiscard]] bool setDisplayModes(const DeviceDisplayModeMap &modes) override {
        return inner->setDisplayModes(modes);
      }

      [[nodiscard]] bool isPrimary(const std::string &device_id) const override {
        return inner->isPrimary(device_id);
      }

      [[nodiscard]] bool setAsPrimary(const std::string &device_id) override {
        return inner->setAsPrimary(device_id);
      }

      [[nodiscard]] HdrStateMap getCurrentHdrStates(const StringSet &device_ids) const override {
        return inner->getCurrentHdrStates(device_ids);
      }

      [[nodiscard]] bool setHdrStates(const HdrStateMap &states) override {
        return inner->setHdrStates(states);
      }

    private:
      /**
       * @brief Apply a display resolution and refresh rate via Win32 `ChangeDisplaySettingsExW` using a driver-reported mode.
       *
       * Acts as a fallback when `WinDisplayDevice::setDisplayModes` rejects an explicit refresh rate on IddCx/MttVDD
       * drivers due to `DISPLAYCONFIG_RATIONAL` mismatches or `SDC_VIRTUAL_MODE_AWARE` constraints.
       *
       * @param display_name Windows GDI display name (for example `\\.\DISPLAY2`).
       * @param resolution Target pixel dimensions.
       * @param refresh_rate Target refresh rate in Hz.
       * @return True when Windows reports `DISP_CHANGE_SUCCESSFUL` for the matched driver mode.
       */
      [[nodiscard]] static bool try_apply_mode_via_change_display_settings(
        const std::string &display_name,
        const Resolution &resolution,
        const unsigned int refresh_rate
      ) {
        if (display_name.empty() || resolution.m_width == 0 || resolution.m_height == 0 || refresh_rate <= 1) {
          return false;
        }
        const auto wide_name = utf_utils::from_utf8(display_name);
        if (wide_name.empty()) {
          return false;
        }

        std::optional<DEVMODEW> match;
        for (DWORD mode_index = 0;; ++mode_index) {
          DEVMODEW candidate {};
          candidate.dmSize = sizeof(DEVMODEW);
          if (!EnumDisplaySettingsExW(wide_name.c_str(), mode_index, &candidate, 0)) {
            break;
          }
          if (candidate.dmPelsWidth != resolution.m_width ||
              candidate.dmPelsHeight != resolution.m_height ||
              candidate.dmDisplayFrequency != refresh_rate) {
            continue;
          }
          if (candidate.dmBitsPerPel != 0 && candidate.dmBitsPerPel < 32) {
            continue;
          }
          match = candidate;
          if (candidate.dmBitsPerPel >= 32) {
            break;
          }
        }
        if (!match) {
          BOOST_LOG(warning) << "No EnumDisplaySettingsExW mode found for " << display_name
                             << " at " << resolution.m_width << 'x' << resolution.m_height << '@' << refresh_rate << "Hz.";
          return false;
        }

        DEVMODEW desired = *match;
        desired.dmFields = DM_PELSWIDTH | DM_PELSHEIGHT | DM_DISPLAYFREQUENCY;
        if (match->dmBitsPerPel >= 32) {
          desired.dmFields |= DM_BITSPERPEL;
        }
        const LONG status = ChangeDisplaySettingsExW(wide_name.c_str(), &desired, nullptr, 0, nullptr);
        if (status != DISP_CHANGE_SUCCESSFUL) {
          BOOST_LOG(warning) << "ChangeDisplaySettingsExW(" << display_name << ", "
                             << resolution.m_width << 'x' << resolution.m_height << '@' << refresh_rate
                             << "Hz) failed with status " << status << '.';
          return false;
        }
        BOOST_LOG(info) << "Applied virtual display mode via ChangeDisplaySettingsExW: "
                        << display_name << " -> " << resolution.m_width << 'x' << resolution.m_height << '@' << refresh_rate << "Hz.";
        return true;
      }

      [[nodiscard]] bool try_set_single_display_topology_with_resolution(const ActiveTopology &new_topology, const std::string &device_id, const Resolution &resolution) {
        if (!inner->isTopologyValid(new_topology)) {
          return false;
        }
        const auto current_topology = inner->getCurrentTopology();
        if (!inner->isTopologyValid(current_topology) || inner->isTopologyTheSame(current_topology, new_topology)) {
          return false;
        }
        const auto original_data = api->queryDisplayConfig(QueryType::All);
        if (!original_data) {
          return false;
        }
        const auto path_it = std::ranges::find_if(original_data->m_paths, [&](const auto &path) {
          return path.targetInfo.targetAvailable == TRUE &&
                 api->getDeviceId(path) == device_id &&
                 !api->getDisplayName(path).empty();
        });
        if (path_it == original_data->m_paths.end()) {
          return false;
        }

        auto path = *path_it;
        path.flags = DISPLAYCONFIG_PATH_ACTIVE;
        path.sourceInfo.modeInfoIdx = 0;
        path.targetInfo.modeInfoIdx = DISPLAYCONFIG_PATH_MODE_IDX_INVALID;

        DISPLAYCONFIG_MODE_INFO source_mode {};
        source_mode.infoType = DISPLAYCONFIG_MODE_INFO_TYPE_SOURCE;
        source_mode.id = path.sourceInfo.id;
        source_mode.adapterId = path.sourceInfo.adapterId;
        source_mode.sourceMode.width = resolution.m_width;
        source_mode.sourceMode.height = resolution.m_height;
        source_mode.sourceMode.pixelFormat = DISPLAYCONFIG_PIXELFORMAT_32BPP;
        source_mode.sourceMode.position = {0, 0};

        std::vector<DISPLAYCONFIG_PATH_INFO> paths {path};
        std::vector<DISPLAYCONFIG_MODE_INFO> modes {source_mode};

        // Omit SDC_VIRTUAL_MODE_AWARE when supplying only a source mode on an inactive path;
        // Windows rejects source-only virtual-mode configs with ERROR_INVALID_PARAMETER (87).
        constexpr std::array<UINT32, 2> flag_attempts {
          SDC_APPLY | SDC_USE_SUPPLIED_DISPLAY_CONFIG,
          SDC_APPLY | SDC_USE_SUPPLIED_DISPLAY_CONFIG | SDC_ALLOW_CHANGES
        };
        for (const UINT32 flags : flag_attempts) {
          const LONG result = api->setDisplayConfig(paths, modes, flags);
          if (result != ERROR_SUCCESS) {
            BOOST_LOG(debug) << "Atomic single-display switch to " << resolution.m_width << "x" << resolution.m_height
                             << " with flags 0x" << std::hex << flags << std::dec << " returned " << result;
            continue;
          }
          if (const auto updated = inner->getCurrentTopology(); inner->isTopologyValid(updated) && inner->isTopologyTheSame(new_topology, updated)) {
            BOOST_LOG(info) << "Switched directly to virtual display at " << resolution.m_width << "x" << resolution.m_height << ".";
            return true;
          }
          constexpr UINT32 undo_flags {SDC_APPLY | SDC_USE_SUPPLIED_DISPLAY_CONFIG | SDC_VIRTUAL_MODE_AWARE};
          static_cast<void>(api->setDisplayConfig(original_data->m_paths, original_data->m_modes, undo_flags));
        }

        return false;
      }

      /**
       * @brief Attempt to restore a topology from Windows' CCD database using `SDC_TOPOLOGY_SUPPLIED`.
       * @param new_topology Target active topology groups.
       * @return True when Windows accepted the switch and the resulting topology matches `new_topology`.
       */
      [[nodiscard]] bool try_set_topology_supplied(const ActiveTopology &new_topology) {
        if (!inner->isTopologyValid(new_topology)) {
          return false;
        }
        const auto current_topology = inner->getCurrentTopology();
        if (!inner->isTopologyValid(current_topology)) {
          return false;
        }
        if (inner->isTopologyTheSame(current_topology, new_topology)) {
          return true;
        }
        const auto original_data = api->queryDisplayConfig(QueryType::All);
        if (!original_data) {
          return false;
        }
        const auto path_data = win_utils::collectSourceDataForMatchingPaths(*api, original_data->m_paths);
        if (path_data.empty()) {
          return false;
        }
        auto paths = win_utils::makePathsForNewTopology(new_topology, path_data, original_data->m_paths);
        if (paths.empty()) {
          return false;
        }

        constexpr UINT32 flags {SDC_APPLY | SDC_TOPOLOGY_SUPPLIED | SDC_ALLOW_PATH_ORDER_CHANGES | SDC_VIRTUAL_MODE_AWARE};
        const LONG result = api->setDisplayConfig(std::move(paths), {}, flags);
        if (result != ERROR_SUCCESS) {
          BOOST_LOG(debug) << "SDC_TOPOLOGY_SUPPLIED revert returned " << api->getErrorString(result)
                           << "; falling back to temporary supplied display config.";
          return false;
        }
        if (const auto updated = inner->getCurrentTopology(); inner->isTopologyValid(updated) && inner->isTopologyTheSame(new_topology, updated)) {
          BOOST_LOG(info) << "Reverted display topology using Windows CCD database (SDC_TOPOLOGY_SUPPLIED).";
          return true;
        }
        BOOST_LOG(debug) << "SDC_TOPOLOGY_SUPPLIED returned success but topology did not match; restoring snapshot before fallback.";
        constexpr UINT32 undo_flags {SDC_APPLY | SDC_USE_SUPPLIED_DISPLAY_CONFIG | SDC_VIRTUAL_MODE_AWARE};
        static_cast<void>(api->setDisplayConfig(original_data->m_paths, original_data->m_modes, undo_flags));
        return false;
      }

      std::shared_ptr<WinApiLayer> api;
      std::shared_ptr<WinDisplayDevice> inner;
      std::mutex hint_mutex {};
      std::optional<std::pair<std::string, Resolution>> pending_single_display_mode {};
      std::atomic_bool reverting_topology {false};  ///< True while `try_revert_settings` is executing a revert.
    };

    /**
     * @brief Check whether a Windows device node has the MttVDD hardware ID.
     * @param node Device instance handle to inspect.
     * @return True when the node's hardware IDs include `Root\MttVDD` or `MttVDD`.
     */
    bool is_mttvdd_devnode(DEVINST node) {
      ULONG type {};
      std::array<wchar_t, 1024> hardware_ids {};
      ULONG bytes = sizeof(hardware_ids);
      if (CM_Get_DevNode_Registry_PropertyW(node, CM_DRP_HARDWAREID, &type, hardware_ids.data(), &bytes, 0) != CR_SUCCESS || type != REG_MULTI_SZ || bytes < 2 * sizeof(wchar_t) || bytes > sizeof(hardware_ids) || bytes % sizeof(wchar_t) != 0 || hardware_ids[bytes / sizeof(wchar_t) - 1] != L'\0') {
        return false;
      }
      for (std::wstring_view ids {hardware_ids.data(), bytes / sizeof(wchar_t)}; !ids.empty() && ids.front() != L'\0';) {
        const auto length = ids.find(L'\0');
        const auto same_id = [&](const wchar_t *expected) {
          return CompareStringOrdinal(ids.data(), static_cast<int>(length), expected, -1, TRUE) == CSTR_EQUAL;
        };
        if (same_id(L"Root\\MttVDD") || same_id(L"MttVDD")) {
          return true;
        }
        ids.remove_prefix(length + 1);
      }
      return false;
    }

    /**
     * @brief Report whether a present MttVDD display adapter exists in Windows SetupAPI.
     * @return True when an MttVDD display adapter device node is currently present.
     */
    bool mttvdd_driver_present() {
      GUID display_class {0x4d36e968, 0xe325, 0x11ce, {0xbf, 0xc1, 0x08, 0x00, 0x2b, 0xe1, 0x03, 0x18}};
      const HDEVINFO devices = SetupDiGetClassDevsW(&display_class, nullptr, nullptr, DIGCF_PRESENT);
      if (devices == INVALID_HANDLE_VALUE) {
        return false;
      }
      const std::unique_ptr<void, decltype(&SetupDiDestroyDeviceInfoList)> cleanup {devices, SetupDiDestroyDeviceInfoList};
      for (DWORD index = 0;; ++index) {
        SP_DEVINFO_DATA device {.cbSize = sizeof(SP_DEVINFO_DATA)};
        if (!SetupDiEnumDeviceInfo(devices, index, &device)) {
          return false;
        }
        if (is_mttvdd_devnode(device.DevInst)) {
          return true;
        }
      }
    }

    /**
     * @brief Enumerate supported and current display modes for an active Windows display name.
     * @param display_name Windows GDI display name (for example `\\.\DISPLAY2`).
     * @param current_mode Receives the active mode when available.
     * @return Deduplicated sorted list of supported modes.
     */
    std::vector<virtual_display_mode_t> enumerate_windows_display_modes(
      const std::string &display_name,
      std::optional<virtual_display_mode_t> &current_mode
    ) {
      current_mode.reset();
      if (display_name.empty()) {
        return {};
      }
      const auto wide_name = utf_utils::from_utf8(display_name);
      if (wide_name.empty()) {
        return {};
      }

      DEVMODEW dev_mode {};
      dev_mode.dmSize = sizeof(DEVMODEW);
      if (EnumDisplaySettingsExW(wide_name.c_str(), ENUM_CURRENT_SETTINGS, &dev_mode, 0) && dev_mode.dmPelsWidth > 0 && dev_mode.dmPelsHeight > 0 && dev_mode.dmDisplayFrequency > 1) {
        current_mode = virtual_display_mode_t {
          static_cast<unsigned int>(dev_mode.dmPelsWidth),
          static_cast<unsigned int>(dev_mode.dmPelsHeight),
          static_cast<unsigned int>(dev_mode.dmDisplayFrequency),
        };
      }

      std::vector<virtual_display_mode_t> raw_modes;
      for (DWORD mode_index = 0;; ++mode_index) {
        DEVMODEW candidate {};
        candidate.dmSize = sizeof(DEVMODEW);
        if (!EnumDisplaySettingsExW(wide_name.c_str(), mode_index, &candidate, 0)) {
          break;
        }
        if (candidate.dmPelsWidth == 0 || candidate.dmPelsHeight == 0 || candidate.dmDisplayFrequency <= 1) {
          continue;
        }
        if (candidate.dmBitsPerPel != 0 && candidate.dmBitsPerPel < 32) {
          continue;
        }
        raw_modes.push_back(virtual_display_mode_t {
          static_cast<unsigned int>(candidate.dmPelsWidth),
          static_cast<unsigned int>(candidate.dmPelsHeight),
          static_cast<unsigned int>(candidate.dmDisplayFrequency),
        });
      }
      return normalize_virtual_display_modes(raw_modes);
    }

    /**
     * @brief Detach one active Windows display path directly while preserving all other active displays.
     * @param api Windows DisplayConfig API layer.
     * @param device_id Stable device ID of the display to detach.
     * @return True when Windows accepted the updated configuration and at least one other display remained active.
     */
    bool detach_windows_display_path(WinApiLayer &api, const std::string &device_id) {
      auto active_data = api.queryDisplayConfig(QueryType::Active);
      if (!active_data) {
        return false;
      }
      bool found_target = false;
      std::size_t remaining_active = 0;
      for (auto &path : active_data->m_paths) {
        if ((path.flags & DISPLAYCONFIG_PATH_ACTIVE) == 0) {
          continue;
        }
        if (api.getDeviceId(path) == device_id) {
          path.flags &= ~DISPLAYCONFIG_PATH_ACTIVE;
          found_target = true;
        } else {
          ++remaining_active;
        }
      }
      if (!found_target || remaining_active == 0) {
        return false;
      }
      constexpr UINT32 flags {
        SDC_APPLY | SDC_USE_SUPPLIED_DISPLAY_CONFIG | SDC_SAVE_TO_DATABASE | SDC_ALLOW_CHANGES | SDC_VIRTUAL_MODE_AWARE
      };
      const LONG result = api.setDisplayConfig(std::move(active_data->m_paths), std::move(active_data->m_modes), flags);
      if (result != ERROR_SUCCESS) {
        BOOST_LOG(warning) << "Direct SetDisplayConfig detach for virtual display failed: " << api.getErrorString(result);
        return false;
      }
      return true;
    }

    /**
     * @brief Query the Windows MttVDD virtual display status using an initialized WinDisplayDevice.
     * @param win_dd Windows display device wrapper.
     * @param configured_output Configured `output_name` used to disambiguate multiple targets.
     * @return Evaluated virtual display status including active modes when enabled.
     */
    virtual_display_status_t query_windows_virtual_display_status(
      const WinDisplayDevice &win_dd,
      std::string_view configured_output
    ) {
      const auto devices = win_dd.enumAvailableDevices();
      const auto targets = enumerate_mttvdd_targets();
      const bool driver_detected = !targets.empty() || mttvdd_driver_present();
      auto status = evaluate_virtual_display_status(devices, targets, configured_output, {}, std::nullopt, driver_detected);
      if (status.enabled && status.controllable && !status.display_name.empty()) {
        std::optional<virtual_display_mode_t> current_mode;
        auto modes = enumerate_windows_display_modes(status.display_name, current_mode);
        status = evaluate_virtual_display_status(devices, targets, configured_output, modes, current_mode, driver_detected);
      }
      return status;
    }

    /**
     * @brief Check whether a device ID is present anywhere in a Windows active topology.
     * @param topology Active topology groups.
     * @param device_id Stable display device ID.
     * @return True when `device_id` is active in `topology`.
     */
    bool topology_contains_device(const ActiveTopology &topology, const std::string &device_id) {
      return std::ranges::any_of(topology, [&](const auto &group) {
        return std::ranges::find(group, device_id) != group.end();
      });
    }

    /**
     * @brief Detach a single virtual display from the active Windows desktop.
     * @param api Windows DisplayConfig API layer.
     * @param win_dd Windows display device configured to persist manual user changes.
     * @param device_id Stable display device ID to detach.
     * @return True when the virtual display is no longer in the active topology.
     */
    bool detach_windows_virtual_display(WinApiLayer &api, WinDisplayDevice &win_dd, const std::string &device_id) {
      const auto current_topology = win_dd.getCurrentTopology();
      if (!win_dd.isTopologyValid(current_topology)) {
        return false;
      }
      ActiveTopology next_topology;
      next_topology.reserve(current_topology.size());
      for (const auto &group : current_topology) {
        if (std::ranges::find(group, device_id) == group.end()) {
          next_topology.push_back(group);
        }
      }
      if (next_topology.empty()) {
        return false;
      }
      if (win_dd.setTopology(next_topology)) {
        return true;
      }
      if (!detach_windows_display_path(api, device_id)) {
        return false;
      }
      const auto updated = win_dd.getCurrentTopology();
      return win_dd.isTopologyValid(updated) && !topology_contains_device(updated, device_id);
    }
#endif

    /**
     * @brief Construct a settings manager interface to manage display device settings.
     * @param persistence_filepath File location for saving persistent state.
     * @param video_config User's video related configuration.
     * @return An interface or nullptr if the OS does not support the interface.
     */
    std::unique_ptr<SettingsManagerInterface> make_settings_manager([[maybe_unused]] const std::filesystem::path &persistence_filepath, [[maybe_unused]] const config::video_t &video_config) {
      DD_DATA.persistence_watch.reset();
      DD_DATA.apply_virtual_resolution = {};
      DD_DATA.apply_virtual_mode = {};
      DD_DATA.enumerate_virtual_modes = {};
      DD_DATA.set_pending_single_display_mode = {};
      DD_DATA.get_virtual_hdr_state = {};
      DD_DATA.set_virtual_hdr_state = {};
      DD_DATA.get_current_topology = {};
      DD_DATA.try_restore_supplied_topology = {};
      DD_DATA.set_as_primary = {};
      DD_DATA.set_reverting_topology = {};
#ifdef _WIN32
      auto api = std::make_shared<WinApiLayer>();
      auto inner = std::make_shared<WinDisplayDevice>(api, false);
      auto display_device = std::make_shared<virtual_resolution_display_device_t>(std::move(api), std::move(inner));
      DD_DATA.apply_virtual_resolution = [display_device](const std::string &device_id, const Resolution &resolution) {
        return display_device->apply_resolution_direct(device_id, resolution);
      };
      DD_DATA.apply_virtual_mode = [display_device](const std::string &device_id, const Resolution &resolution, std::optional<unsigned int> refresh_rate) {
        return display_device->apply_virtual_mode_direct(device_id, resolution, refresh_rate);
      };
      DD_DATA.enumerate_virtual_modes = [display_device](const std::string &device_id, std::optional<virtual_display_mode_t> &current_mode) {
        return enumerate_windows_display_modes(display_device->getDisplayName(device_id), current_mode);
      };
      DD_DATA.set_pending_single_display_mode = [display_device](std::optional<std::pair<std::string, Resolution>> mode) {
        display_device->set_pending_single_display_mode(std::move(mode));
      };
      DD_DATA.get_virtual_hdr_state = [display_device](const std::string &device_id) -> std::optional<HdrState> {
        const auto states = display_device->getCurrentHdrStates({device_id});
        const auto it = states.find(device_id);
        return it != states.end() ? it->second : std::nullopt;
      };
      DD_DATA.set_virtual_hdr_state = [display_device](const std::string &device_id, const HdrState state) {
        return display_device->setHdrStates({{device_id, state}});
      };
      DD_DATA.get_current_topology = [display_device]() -> topology_groups_t {
        return display_device->getCurrentTopology();
      };
      DD_DATA.try_restore_supplied_topology = [display_device](const topology_groups_t &topology) {
        return display_device->restore_topology_with_fallback(topology);
      };
      DD_DATA.set_as_primary = [display_device](const std::string &device_id) {
        return display_device->setAsPrimary(device_id);
      };
      DD_DATA.set_reverting_topology = [display_device](const bool reverting) {
        display_device->set_reverting_topology(reverting);
      };
      return std::make_unique<SettingsManager>(
        std::move(display_device),
        std::make_shared<sunshine_audio_context_t>(),
        std::make_unique<PersistentState>(make_persistence_watch(persistence_filepath)),
        WinWorkarounds {
          .m_hdr_blank_delay = video_config.dd.wa.hdr_toggle_delay != std::chrono::milliseconds::zero() ? std::make_optional(video_config.dd.wa.hdr_toggle_delay) : std::nullopt
        }
      );
#elif defined(__APPLE__)
      return std::make_unique<MacSettingsManager>(
        std::make_shared<MacDisplayDevice>(std::make_shared<MacApiLayer>()),
        std::make_shared<sunshine_audio_context_t>(),
        std::make_unique<MacPersistentState>(make_persistence_watch(persistence_filepath)),
        MacWorkarounds {}
      );
#else
      return nullptr;
#endif
    }

    std::unique_ptr<DisplayPowerInterface> make_display_power() {
#ifdef __APPLE__
      return std::make_unique<MacDisplayPower>(std::make_shared<MacApiLayer>());
#else
      return nullptr;
#endif
    }

    /**
     * @brief Defines the "revert config" algorithms.
     */
    enum class revert_option_e {
      try_once,  ///< Try reverting once and then abort.
      try_indefinitely,  ///< Keep trying to revert indefinitely.
      try_indefinitely_with_delay  ///< Keep trying to revert indefinitely, but delay the first try by some amount of time.
    };

    /** @brief Read the current desktop resolution of a particular active display.
     * @param devices Display topology snapshot.
     * @param id Stable display ID.
     * @return Resolution if the display is still active and reports valid dimensions.
     */
    std::optional<Resolution> active_resolution(const EnumeratedDeviceList &devices, const std::string &id) {
      const auto it = std::ranges::find(devices, id, &EnumeratedDevice::m_device_id);
      if (it == devices.end() || !it->m_info) {
        return std::nullopt;
      }
      const auto &resolution = it->m_info->m_resolution;
      return resolution.m_width && resolution.m_height ? std::optional {resolution} : std::nullopt;
    }

    /** @brief Restore the virtual display's resolution, refresh rate, and HDR state if it stayed active after topology revert.
     * @param restore_virtual_mode Optional saved mode (with refresh rate) captured before stream auto-adaptation.
     * @param restore_virtual_hdr Optional saved HDR state captured before stream auto-adaptation.
     * @param restore_virtual_resolution Optional saved resolution captured when tracking manual changes.
     * @param apply_virtual_mode Direct virtual display mode applier supporting optional refresh rate.
     * @param apply_virtual_resolution Legacy resolution-only direct virtual display applier.
     * @param enumerate_virtual_modes Optional live mode enumeration callback for checking current refresh rate.
     * @param get_virtual_hdr_state Optional HDR state query callback.
     * @param set_virtual_hdr_state Optional HDR state setter callback.
     * @param settings_iface Settings manager used to query active displays.
     */
    void restore_active_virtual_resolution(
      const std::optional<windows_virtual_mode_restore_t> &restore_virtual_mode,
      const std::optional<windows_virtual_hdr_restore_t> &restore_virtual_hdr,
      const std::optional<std::pair<std::string, Resolution>> &restore_virtual_resolution,
      const apply_virtual_mode_fn_t &apply_virtual_mode,
      const apply_virtual_resolution_fn_t &apply_virtual_resolution,
      const enumerate_virtual_modes_fn_t &enumerate_virtual_modes,
      const get_virtual_hdr_state_fn_t &get_virtual_hdr_state,
      const set_virtual_hdr_state_fn_t &set_virtual_hdr_state,
      SettingsManagerInterface &settings_iface
    ) {
      if (restore_virtual_hdr && set_virtual_hdr_state) {
        const auto devices = settings_iface.enumAvailableDevices();
        const auto it = std::ranges::find(devices, restore_virtual_hdr->device_id, &EnumeratedDevice::m_device_id);
        if (it != devices.end() && it->m_info) {
          restore_virtual_hdr_state(*restore_virtual_hdr, get_virtual_hdr_state, set_virtual_hdr_state);
        }
      }

      if (!apply_virtual_mode && !apply_virtual_resolution) {
        return;
      }

      if (restore_virtual_mode) {
        const auto devices = settings_iface.enumAvailableDevices();
        const auto it = std::ranges::find(devices, restore_virtual_mode->device_id, &EnumeratedDevice::m_device_id);
        if (it == devices.end() || !it->m_info) {
          return;
        }
        std::optional<virtual_display_mode_t> live_current;
        if (enumerate_virtual_modes) {
          static_cast<void>(enumerate_virtual_modes(restore_virtual_mode->device_id, live_current));
        }
        const auto current_res = live_current ? Resolution {live_current->width, live_current->height} : it->m_info->m_resolution;
        const unsigned int current_fps = (live_current && live_current->refresh_rate > 1) ?
                                           live_current->refresh_rate :
                                           rounded_refresh_rate(it->m_info->m_refresh_rate);
        const bool res_differs = current_res != restore_virtual_mode->resolution;
        const bool fps_differs = restore_virtual_mode->refresh_rate && *restore_virtual_mode->refresh_rate > 1 &&
                                 current_fps != *restore_virtual_mode->refresh_rate;
        if (res_differs || fps_differs) {
          const bool ok = apply_virtual_mode ?
                            apply_virtual_mode(restore_virtual_mode->device_id, restore_virtual_mode->resolution, restore_virtual_mode->refresh_rate) :
                            apply_virtual_resolution(restore_virtual_mode->device_id, restore_virtual_mode->resolution);
          if (!ok) {
            BOOST_LOG(warning) << "Could not restore the virtual display mode after reverting the display layout.";
          }
        }
        return;
      }

      if (!restore_virtual_resolution) {
        return;
      }
      const auto current = active_resolution(settings_iface.enumAvailableDevices(), restore_virtual_resolution->first);
      if (current && *current != restore_virtual_resolution->second) {
        const bool ok = apply_virtual_mode ?
                          apply_virtual_mode(restore_virtual_resolution->first, restore_virtual_resolution->second, std::nullopt) :
                          apply_virtual_resolution(restore_virtual_resolution->first, restore_virtual_resolution->second);
        if (!ok) {
          BOOST_LOG(warning) << "Could not restore the virtual desktop resolution after reverting the display layout.";
        }
      }
    }

    /**
     * @brief Build the string set used by the revert retry loop to detect device additions/removals.
     * @param devices Enumerated display list.
     * @return Set of `"<id> - <friendly name>"` entries.
     */
    StringSet make_available_device_keys(const EnumeratedDeviceList &devices) {
      StringSet parsed_devices;
      std::transform(
        std::begin(devices),
        std::end(devices),
        std::inserter(parsed_devices, std::end(parsed_devices)),
        [](const auto &device) {
          return device.m_device_id + " - " + device.m_friendly_name;
        }
      );
      return parsed_devices;
    }

    /**
     * @brief Verify the active secondary recovery snapshot against live devices and attempt restoration when needed.
     * @param settings_iface Settings manager providing live device enumeration.
     * @param recovery_state Active secondary recovery snapshot container.
     * @param try_restore_supplied_topology Optional callback restoring a saved topology via `SDC_TOPOLOGY_SUPPLIED` + fallback.
     * @param set_as_primary Optional callback promoting an active display to primary.
     * @return Recovery verification outcome; the snapshot is cleared only when `original_primary_device_id` is verified active and primary.
     */
    recovery_check_e verify_and_restore_secondary_recovery(
      SettingsManagerInterface &settings_iface,
      const std::shared_ptr<secondary_recovery_state_t> &recovery_state,
      const try_restore_supplied_topology_fn_t &try_restore_supplied_topology,
      const set_as_primary_fn_t &set_as_primary
    ) {
      if (!recovery_state) {
        return recovery_check_e::no_recovery;
      }
      const auto recovery = recovery_state->get();
      if (!recovery) {
        return recovery_check_e::no_recovery;
      }

      auto devices = settings_iface.enumAvailableDevices();
      if (is_device_active_and_primary(devices, recovery->original_primary_device_id)) {
        BOOST_LOG(info) << "Verified original primary display " << recovery->original_primary_device_id
                        << " is active and primary; clearing secondary display recovery snapshot.";
        recovery_state->clear();
        return recovery_check_e::restored;
      }

      if (is_device_active(devices, recovery->original_primary_device_id)) {
        if (set_as_primary) {
          BOOST_LOG(info) << "Original primary display " << recovery->original_primary_device_id
                          << " is active but not primary; promoting it to primary.";
          static_cast<void>(set_as_primary(recovery->original_primary_device_id));
          devices = settings_iface.enumAvailableDevices();
          if (is_device_active_and_primary(devices, recovery->original_primary_device_id)) {
            recovery_state->clear();
            return recovery_check_e::restored;
          }
        }
        return recovery_check_e::retry;
      }

      if (!is_device_enumerated(devices, recovery->original_primary_device_id)) {
        BOOST_LOG(warning) << "Original primary display " << recovery->original_primary_device_id
                           << " from secondary recovery snapshot is currently absent; keeping recovery snapshot pending.";
        return recovery_check_e::waiting_for_missing_device;
      }

      if (try_restore_supplied_topology && !recovery->original_topology.empty()) {
        const auto target_topology = any_recovery_device_missing(devices, *recovery) ?
                                       build_available_recovery_topology(devices, *recovery) :
                                       recovery->original_topology;
        if (!target_topology.empty()) {
          BOOST_LOG(info) << "Original primary display " << recovery->original_primary_device_id
                          << " is enumerated but inactive; attempting to restore topology:\n"
                          << nlohmann::json(target_topology).dump(2);
          static_cast<void>(try_restore_supplied_topology(target_topology));
          devices = settings_iface.enumAvailableDevices();
        }
      }

      if (is_device_active(devices, recovery->original_primary_device_id) &&
          !is_device_active_and_primary(devices, recovery->original_primary_device_id) &&
          set_as_primary) {
        BOOST_LOG(info) << "Promoting restored display " << recovery->original_primary_device_id << " to primary.";
        static_cast<void>(set_as_primary(recovery->original_primary_device_id));
        devices = settings_iface.enumAvailableDevices();
      }

      if (is_device_active_and_primary(devices, recovery->original_primary_device_id)) {
        BOOST_LOG(info) << "Verified original primary display " << recovery->original_primary_device_id
                        << " restored as active primary; clearing secondary display recovery snapshot.";
        recovery_state->clear();
        return recovery_check_e::restored;
      }

      if (!is_device_enumerated(devices, recovery->original_primary_device_id)) {
        return recovery_check_e::waiting_for_missing_device;
      }
      return recovery_check_e::retry;
    }

    /**
     * @brief Attempt one scheduled revert, stopping when the saved layout is fully restored.
     * @param try_once Stop after a single revert regardless of the result.
     * @param tried_out_devices Device snapshot from the previous attempt. Updated only when waiting for a device change.
     * @param persistence_watch Observes whether a settings record is still stored.
     * @param recovery_state SideLantern secondary display recovery snapshot container.
     * @param restore_virtual_mode Optional virtual display mode (resolution and refresh rate) to restore after revert.
     * @param restore_virtual_hdr Optional virtual display HDR state to restore after revert.
     * @param restore_virtual_resolution Virtual display resolution to preserve if the virtual display remains active after revert.
     * @param apply_virtual_mode Direct virtual display mode applier supporting optional refresh rate.
     * @param apply_virtual_resolution Direct virtual display resolution applier.
     * @param enumerate_virtual_modes Optional live mode enumeration callback.
     * @param get_virtual_hdr_state Optional HDR state query callback.
     * @param set_virtual_hdr_state Optional HDR state setter callback.
     * @param try_restore_supplied_topology Optional callback restoring a saved topology via `SDC_TOPOLOGY_SUPPLIED` + fallback.
     * @param set_as_primary Optional callback promoting an active display to primary.
     * @param set_reverting_topology Optional callback marking the display device wrapper as reverting.
     * @param settings_iface Settings manager that performs the revert.
     * @param stop_token Token used to stop the scheduler once the revert is complete.
     */
    void try_revert_settings(
      const bool try_once,
      StringSet &tried_out_devices,
      const std::shared_ptr<watched_settings_persistence_t> &persistence_watch,
      const std::shared_ptr<secondary_recovery_state_t> &recovery_state,
      const std::shared_ptr<pending_virtual_restores_state_t> &pending_virtual_restores_state,
      const std::optional<windows_virtual_mode_restore_t> &restore_virtual_mode,
      const std::optional<windows_virtual_hdr_restore_t> &restore_virtual_hdr,
      const std::optional<std::pair<std::string, Resolution>> &restore_virtual_resolution,
      const apply_virtual_mode_fn_t &apply_virtual_mode,
      const apply_virtual_resolution_fn_t &apply_virtual_resolution,
      const enumerate_virtual_modes_fn_t &enumerate_virtual_modes,
      const get_virtual_hdr_state_fn_t &get_virtual_hdr_state,
      const set_virtual_hdr_state_fn_t &set_virtual_hdr_state,
      const try_restore_supplied_topology_fn_t &try_restore_supplied_topology,
      const set_as_primary_fn_t &set_as_primary,
      const set_reverting_topology_fn_t &set_reverting_topology,
      SettingsManagerInterface &settings_iface,
      SchedulerStopToken &stop_token
    ) {
      struct reverting_guard_t {
        const set_reverting_topology_fn_t &setter;
        ~reverting_guard_t() {
          if (setter) {
            setter(false);
          }
        }
      } reverting_guard {set_reverting_topology};
      if (set_reverting_topology) {
        set_reverting_topology(true);
      }

      using enum SettingsManagerInterface::RevertResult;
      if (try_once) {
        const auto result {settings_iface.revertSettings()};
        const auto recovery_result {verify_and_restore_secondary_recovery(settings_iface, recovery_state, try_restore_supplied_topology, set_as_primary)};
        if (result == Ok || recovery_result == recovery_check_e::restored) {
          restore_active_virtual_resolution(restore_virtual_mode, restore_virtual_hdr, restore_virtual_resolution, apply_virtual_mode, apply_virtual_resolution, enumerate_virtual_modes, get_virtual_hdr_state, set_virtual_hdr_state, settings_iface);
          if (pending_virtual_restores_state) {
            pending_virtual_restores_state->clear();
          }
        }
        stop_token.requestStop();
        return;
      }

      const auto devices {settings_iface.enumAvailableDevices()};
      auto available_devices {make_available_device_keys(devices)};
      if (available_devices == tried_out_devices) {
        BOOST_LOG(debug) << "Skipping reverting configuration, because no newly added/removed devices were detected since last check. Currently available devices:\n"
                         << toJson(available_devices);
        return;
      }

      const auto result {settings_iface.revertSettings()};
      if (result == ApiTemporarilyUnavailable) {
        // Do nothing and retry next time.
        return;
      }

      // A saved record after success means an unplugged display still has HDR, mode, or primary settings to restore.
      const bool restores_pending {persistence_watch && persistence_watch->has_pending_restores()};
      const auto recovery_result {verify_and_restore_secondary_recovery(settings_iface, recovery_state, try_restore_supplied_topology, set_as_primary)};
      const bool recovery_clear {recovery_result == recovery_check_e::no_recovery || recovery_result == recovery_check_e::restored};

      if (result == Ok && !restores_pending && recovery_clear) {
        restore_active_virtual_resolution(restore_virtual_mode, restore_virtual_hdr, restore_virtual_resolution, apply_virtual_mode, apply_virtual_resolution, enumerate_virtual_modes, get_virtual_hdr_state, set_virtual_hdr_state, settings_iface);
        if (pending_virtual_restores_state) {
          pending_virtual_restores_state->clear();
        }
        stop_token.requestStop();
        return;
      }

      if (result == Ok && restores_pending && recovery_clear) {
        // Try again only after a device is added or removed (redocking a display whose settings are still saved).
        BOOST_LOG(info) << "Recovered the available display layout, but settings for an unavailable display are still pending. Will retry once devices are added or removed. Currently available devices:\n"
                        << toJson(available_devices);
        tried_out_devices.swap(available_devices);
        return;
      }

      if (recovery_result == recovery_check_e::waiting_for_missing_device) {
        auto current_available {make_available_device_keys(settings_iface.enumAvailableDevices())};
        BOOST_LOG(warning) << "Waiting for missing display(s) from secondary recovery snapshot to return before retrying. Currently available devices:\n"
                           << toJson(current_available);
        tried_out_devices.swap(current_available);
        return;
      }

      // Keep retrying with bounded backoff when revert failed or the original primary is still enumerated but not yet restored.
      tried_out_devices.clear();
      BOOST_LOG(warning) << "Failed to revert display device configuration while original display(s) are still enumerated; will retry with bounded backoff. Currently available devices:\n"
                         << toJson(available_devices);
    }

    /** @brief Load the per-profile virtual desktop resolutions.
     * @param path Settings file location.
     * @return JSON object keyed by stable virtual display ID.
     */
    nlohmann::json load_virtual_resolutions(const std::filesystem::path &path) {
      std::ifstream file {path, std::ios::binary};
      if (file) {
        auto stored = nlohmann::json::parse(file, nullptr, false);
        if (stored.is_object()) {
          return stored;
        }
      }
      return nlohmann::json::object();
    }

    /** @brief Read a user-selected desktop resolution from the profile.
     * @param path Settings file location.
     * @param device_id Stable virtual display ID.
     * @return Saved resolution when valid.
     */
    std::optional<Resolution> load_virtual_resolution(const std::filesystem::path &path, const std::string &device_id) {
      const auto stored = load_virtual_resolutions(path);
      const auto it = stored.find(device_id);
      const auto valid_dimension = [](const auto &value) {
        return value.is_number_unsigned() && value.template get<std::uint64_t>() > 0 &&
               value.template get<std::uint64_t>() <= std::numeric_limits<unsigned int>::max();
      };
      if (it == stored.end() || !it->is_array() || it->size() != 2 || !valid_dimension((*it)[0]) || !valid_dimension((*it)[1])) {
        return std::nullopt;
      }
      return Resolution {(*it)[0].get<unsigned int>(), (*it)[1].get<unsigned int>()};
    }

    /** @brief Atomically update one virtual display's preferred resolution.
     * @param path Settings file location.
     * @param device_id Stable virtual display ID.
     * @param resolution Desktop resolution selected in Windows.
     */
    void store_virtual_resolution(const std::filesystem::path &path, const std::string &device_id, const Resolution &resolution) {
      auto stored = load_virtual_resolutions(path);
      stored[device_id] = {resolution.m_width, resolution.m_height};
      auto temporary = path;
      temporary += ".tmp";
      std::ofstream file {temporary, std::ios::binary | std::ios::trunc};
      file << stored.dump(2) << '\n';
      file.close();
      std::error_code error;
      if (file) {
        std::filesystem::rename(temporary, path, error);
        if (!error) {
          return;
        }
      }
      BOOST_LOG(warning) << "Could not remember the virtual desktop resolution at " << path;
      std::filesystem::remove(temporary, error);
    }

    /** @brief Remember changes to the virtual desktop before Windows restores the original layout.
     * @note The caller must hold DD_DATA.mutex.
     * @return The virtual display's latest active resolution, if one was being observed.
     */
    std::optional<std::pair<std::string, Resolution>> remember_virtual_resolution_unlocked() {
      const auto observed = std::exchange(DD_DATA.virtual_resolution, std::nullopt);
      if (!observed) {
        return std::nullopt;
      }
      std::optional<Resolution> current;
      try {
#ifdef __APPLE__
        if (observed->device_id == platf::macos::virtual_display::VIRTUAL_DISPLAY_ID) {
          if (const auto active_mode = platf::macos::virtual_display::status().current_mode) {
            current = Resolution {active_mode->width, active_mode->height};
          }
        } else if (DD_DATA.sm_instance) {
          current = DD_DATA.sm_instance->execute([&](auto &settings_iface) {
            return active_resolution(settings_iface.enumAvailableDevices(), observed->device_id);
          });
        }
#else
        if (DD_DATA.sm_instance) {
          current = DD_DATA.sm_instance->execute([&](auto &settings_iface) {
            return active_resolution(settings_iface.enumAvailableDevices(), observed->device_id);
          });
        }
#endif
        if (current && *current != observed->initial && !DD_DATA.virtual_resolution_file.empty()) {
          store_virtual_resolution(DD_DATA.virtual_resolution_file, observed->device_id, *current);
        }
      } catch (const std::exception &error) {
        BOOST_LOG(warning) << "Could not remember the virtual desktop resolution: " << error.what();
      }
      return std::pair {observed->device_id, current.value_or(observed->initial)};
    }

    /**
     * @brief Build the retry sleep schedule for background display reverts.
     * @return Bounded backoff intervals (`2s -> 5s -> 10s`), or the test override when configured.
     */
    std::vector<std::chrono::milliseconds> make_revert_sleep_durations() {
#ifdef SUNSHINE_TESTS
      if (DD_DATA.test_retry_interval) {
        return {*DD_DATA.test_retry_interval};
      }
#endif
      return {REVERT_BACKOFF_INTERVALS.begin(), REVERT_BACKOFF_INTERVALS.end()};
    }

    /**
     * @brief Safely query whether `DD_DATA.sm_instance` currently has a scheduled callback.
     * @note Executes inside `RetryScheduler::execute()` so `m_retry_function` is read under `RetryScheduler::m_mutex`.
     * @return True when a scheduled callback is active.
     */
    [[nodiscard]] bool is_sm_scheduled_unlocked() {
      if (!DD_DATA.sm_instance) {
        return false;
      }
      return DD_DATA.sm_instance->execute([](const auto &) {
        return DD_DATA.sm_instance->isScheduled();
      });
    }

    /**
     * @brief Reverts the configuration based on the provided option.
     * @param option Revert retry behavior.
     * @param restore_virtual_mode Optional saved mode (with refresh rate) to restore after reverting topology.
     * @param restore_virtual_hdr Optional saved HDR state to restore after reverting topology.
     * @param execution Override scheduler execution mode (`Immediate` or `ScheduledOnly`).
     * @note This function does not lock mutex.
     */
    void revert_configuration_unlocked(
      const revert_option_e option,
      const std::optional<windows_virtual_mode_restore_t> &restore_virtual_mode = std::nullopt,
      const std::optional<windows_virtual_hdr_restore_t> &restore_virtual_hdr = std::nullopt,
      const std::optional<SchedulerOptions::Execution> execution = std::nullopt
    ) {
      if (!DD_DATA.sm_instance) {
        // Platform is not supported, nothing to do.
        return;
      }

      if (option == revert_option_e::try_indefinitely_with_delay) {
        if (DD_DATA.immediate_revert_active && is_sm_scheduled_unlocked()) {
          BOOST_LOG(debug) << "Keeping active immediate display revert instead of replacing it with a delayed revert.";
          return;
        }
        const bool has_pending_work = (DD_DATA.persistence_watch && DD_DATA.persistence_watch->has_pending_restores()) ||
                                      (DD_DATA.secondary_recovery_state && DD_DATA.secondary_recovery_state->has_recovery()) ||
                                      DD_DATA.virtual_resolution.has_value();
        if (!has_pending_work && DD_DATA.config_revert_delay > std::chrono::milliseconds::zero()) {
          BOOST_LOG(debug) << "Skipping delayed display revert because no display settings are pending; stopping scheduler.";
          DD_DATA.immediate_revert_active = false;
          DD_DATA.sm_instance->stop();
          return;
        }
      }

      const auto restore_virtual_resolution = remember_virtual_resolution_unlocked();
      const auto merged_restores = DD_DATA.pending_virtual_restores_state->merge(
        restore_virtual_mode,
        restore_virtual_hdr,
        restore_virtual_resolution
      );

      // Note: by default the executor function is immediately executed in the calling thread. With delay, we want to avoid that.
      auto sleep_durations = make_revert_sleep_durations();
      SchedulerOptions scheduler_option {.m_sleep_durations = sleep_durations};
      if (option == revert_option_e::try_indefinitely_with_delay && DD_DATA.config_revert_delay > std::chrono::milliseconds::zero()) {
        scheduler_option.m_sleep_durations.insert(scheduler_option.m_sleep_durations.begin(), DD_DATA.config_revert_delay);
        scheduler_option.m_execution = SchedulerOptions::Execution::ScheduledOnly;
      }
      if (execution) {
        scheduler_option.m_execution = *execution;
      }

      const auto persistence_watch {DD_DATA.persistence_watch};
      const auto recovery_state {DD_DATA.secondary_recovery_state};
      const auto pending_virtual_restores_state {DD_DATA.pending_virtual_restores_state};
      const auto apply_virtual_mode {DD_DATA.apply_virtual_mode};
      const auto apply_virtual_resolution {DD_DATA.apply_virtual_resolution};
      const auto enumerate_virtual_modes {DD_DATA.enumerate_virtual_modes};
      const auto get_virtual_hdr_state {DD_DATA.get_virtual_hdr_state};
      const auto set_virtual_hdr_state {DD_DATA.set_virtual_hdr_state};
      const auto try_restore_supplied_topology {DD_DATA.try_restore_supplied_topology};
      const auto set_as_primary {DD_DATA.set_as_primary};
      const auto set_reverting_topology {DD_DATA.set_reverting_topology};
      DD_DATA.immediate_revert_active = (option == revert_option_e::try_indefinitely);
      DD_DATA.sm_instance->schedule(
        [try_once = (option == revert_option_e::try_once),
         tried_out_devices = StringSet {},
         persistence_watch,
         recovery_state,
         pending_virtual_restores_state,
         merged_restores,
         apply_virtual_mode,
         apply_virtual_resolution,
         enumerate_virtual_modes,
         get_virtual_hdr_state,
         set_virtual_hdr_state,
         try_restore_supplied_topology,
         set_as_primary,
         set_reverting_topology](auto &settings_iface, auto &stop_token) mutable {
          try_revert_settings(
            try_once,
            tried_out_devices,
            persistence_watch,
            recovery_state,
            pending_virtual_restores_state,
            merged_restores.mode,
            merged_restores.hdr,
            merged_restores.resolution,
            apply_virtual_mode,
            apply_virtual_resolution,
            enumerate_virtual_modes,
            get_virtual_hdr_state,
            set_virtual_hdr_state,
            try_restore_supplied_topology,
            set_as_primary,
            set_reverting_topology,
            settings_iface,
            stop_token
          );
        },
        scheduler_option
      );
      if (DD_DATA.immediate_revert_active && !is_sm_scheduled_unlocked()) {
        DD_DATA.immediate_revert_active = false;
      }
    }

    /**
     * @brief Perform one synchronous bounded revert attempt when recovery state is pending.
     * @note The caller must hold `DD_DATA.mutex`.
     * @param schedule_on_failure When true, ensure background retries remain scheduled if recovery is still pending.
     */
    void flush_pending_revert_unlocked(const bool schedule_on_failure) {
      if (!DD_DATA.sm_instance) {
        return;
      }
      const bool has_pending_restores = DD_DATA.persistence_watch && DD_DATA.persistence_watch->has_pending_restores();
      const bool has_recovery = DD_DATA.secondary_recovery_state && DD_DATA.secondary_recovery_state->has_recovery();
      if (!has_pending_restores && !has_recovery) {
        return;
      }

      const auto persistence_watch {DD_DATA.persistence_watch};
      const auto recovery_state {DD_DATA.secondary_recovery_state};
      const auto pending_virtual_restores_state {DD_DATA.pending_virtual_restores_state};
      const auto pending_restores = pending_virtual_restores_state ? pending_virtual_restores_state->get() : pending_virtual_restores_t {};
      const auto apply_virtual_mode {DD_DATA.apply_virtual_mode};
      const auto apply_virtual_resolution {DD_DATA.apply_virtual_resolution};
      const auto enumerate_virtual_modes {DD_DATA.enumerate_virtual_modes};
      const auto get_virtual_hdr_state {DD_DATA.get_virtual_hdr_state};
      const auto set_virtual_hdr_state {DD_DATA.set_virtual_hdr_state};
      const auto try_restore_supplied_topology {DD_DATA.try_restore_supplied_topology};
      const auto set_as_primary {DD_DATA.set_as_primary};
      const auto set_reverting_topology {DD_DATA.set_reverting_topology};

      bool completed = false;
      DD_DATA.sm_instance->execute([&](auto &settings_iface, auto &stop_token) {
        StringSet fresh_tried;
        SchedulerStopToken local_stop {[] {}};
        try_revert_settings(
          false,
          fresh_tried,
          persistence_watch,
          recovery_state,
          pending_virtual_restores_state,
          pending_restores.mode,
          pending_restores.hdr,
          pending_restores.resolution,
          apply_virtual_mode,
          apply_virtual_resolution,
          enumerate_virtual_modes,
          get_virtual_hdr_state,
          set_virtual_hdr_state,
          try_restore_supplied_topology,
          set_as_primary,
          set_reverting_topology,
          settings_iface,
          local_stop
        );
        completed = local_stop.stopRequested();
        if (completed) {
          stop_token.requestStop();
        }
      });

      if (completed) {
        DD_DATA.immediate_revert_active = false;
        return;
      }
      if (schedule_on_failure && !is_sm_scheduled_unlocked()) {
        revert_configuration_unlocked(revert_option_e::try_indefinitely, std::nullopt, std::nullopt, SchedulerOptions::Execution::ScheduledOnly);
      }
    }
  }  // namespace

  std::unique_ptr<platf::deinit_t> init(const std::filesystem::path &persistence_filepath, const config::video_t &video_config) {
    std::lock_guard lock {DD_DATA.mutex};
    // We can support re-init without any issues, however we should make sure to clean up first!
    revert_configuration_unlocked(revert_option_e::try_once);
    DD_DATA.config_revert_delay = video_config.dd.config_revert_delay;
    DD_DATA.virtual_resolution_file = persistence_filepath.parent_path() / "virtual_display_resolutions.json";
    DD_DATA.secondary_recovery_state->set_file(persistence_filepath.parent_path() / "secondary_display_recovery.json", true);
    DD_DATA.sm_instance = nullptr;

    // If we fail to create settings manager, this means platform is not supported, and
    // we will need to provided error-free pass-trough in other methods
    if (auto settings_manager {make_settings_manager(persistence_filepath, video_config)}) {
      DD_DATA.sm_instance = std::make_unique<RetryScheduler<SettingsManagerInterface>>(std::move(settings_manager));

      const auto available_devices {DD_DATA.sm_instance->execute([](auto &settings_iface) {
        return settings_iface.enumAvailableDevices();
      })};
      BOOST_LOG(info) << "Currently available display devices:\n"
                      << toJson(available_devices);

      // In case we have failed to revert configuration before shutting down, we should
      // do it now.
      revert_configuration_unlocked(revert_option_e::try_indefinitely);
    }

    class deinit_t: public platf::deinit_t {
    public:
      ~deinit_t() override {
        std::lock_guard lock {DD_DATA.mutex};
        try {
          // This may throw if used incorrectly. At the moment this will not happen, however
          // in case some unforeseen changes are made that could raise an exception,
          // we definitely don't want this to happen in destructor. Especially in the
          // deinit_t where the outcome does not really matter.
          revert_configuration_unlocked(revert_option_e::try_once);
        } catch (std::exception &err) {
          BOOST_LOG(fatal) << err.what();
        }

        DD_DATA.sm_instance = nullptr;
        DD_DATA.immediate_revert_active = false;
        DD_DATA.pending_virtual_restores_state->clear();
        DD_DATA.apply_virtual_resolution = {};
        DD_DATA.apply_virtual_mode = {};
        DD_DATA.enumerate_virtual_modes = {};
        DD_DATA.set_pending_single_display_mode = {};
        DD_DATA.get_virtual_hdr_state = {};
        DD_DATA.set_virtual_hdr_state = {};
        DD_DATA.get_current_topology = {};
        DD_DATA.try_restore_supplied_topology = {};
        DD_DATA.set_as_primary = {};
        DD_DATA.set_reverting_topology = {};
#ifdef __APPLE__
        platf::macos::secondary_display::deactivate_and_restore();
        platf::macos::virtual_display::disable();
#endif
      }
    };

    return std::make_unique<deinit_t>();
  }

  bool wake_display(const std::string &display_name, std::chrono::milliseconds timeout) {
    const auto display_power {make_display_power()};
    if (!display_power) {
      return false;
    }

    return display_power->wakeDisplay(display_name, timeout);
  }

  std::unique_ptr<DisplayPowerGuardInterface> keep_display_awake(const std::string &reason) {
    const auto display_power {make_display_power()};
    if (!display_power) {
      return nullptr;
    }

    return display_power->keepDisplayAwake(reason);
  }

  std::string map_output_name(const std::string &output_name) {
#ifdef __APPLE__
    if (output_name == platf::macos::virtual_display::VIRTUAL_DISPLAY_ID) {
      const auto active_id = platf::macos::virtual_display::active_display_id();
      return active_id ? std::to_string(*active_id) : std::string {};
    }
#endif
    std::lock_guard lock {DD_DATA.mutex};
    if (!DD_DATA.sm_instance) {
      // Fallback to giving back the output name if the platform is not supported.
      return output_name;
    }

    const auto mapped_name {DD_DATA.sm_instance->execute([&output_name](auto &settings_iface) {
      return settings_iface.getDisplayName(output_name);
    })};

#ifdef __APPLE__
    if (mapped_name.empty() && is_unsigned_integer(output_name)) {
      return output_name;
    }
#endif

    return mapped_name;
  }

  void configure_display(const config::video_t &video_config, const rtsp_stream::launch_session_t &session) {
    const auto result {parse_configuration(video_config, session)};
    if (const auto *parsed_config {std::get_if<SingleDisplayConfiguration>(&result)}; parsed_config) {
      configure_display(*parsed_config);
      return;
    }

    if (const auto *disabled {std::get_if<configuration_disabled_tag_t>(&result)}; disabled) {
      BOOST_LOG(info) << "Display device configuration is disabled. Reverting any active display device configuration.";
      revert_configuration();
      return;
    }

    BOOST_LOG(error) << "Failed to parse display device configuration. Display settings will not be changed.";
    // Error details should already be logged for failed_to_parse_tag_t case, and we also don't
    // want to revert active configuration in case we have any
  }

  void configure_display(const SingleDisplayConfiguration &config) {
    std::lock_guard lock {DD_DATA.mutex};
    if (!DD_DATA.sm_instance) {
      // Platform is not supported, nothing to do.
      return;
    }

    BOOST_LOG(info) << "Scheduling display device configuration:\n"
                    << toJson(config);

    DD_DATA.immediate_revert_active = false;
    DD_DATA.pending_virtual_restores_state->clear();
    DD_DATA.sm_instance->schedule([config](auto &settings_iface, auto &stop_token) {
      using enum SettingsManagerInterface::ApplyResult;

      // We only want to keep retrying in case of a transient errors.
      // In other cases, when we either fail or succeed we just want to stop...
      const auto result {settings_iface.applySettings(config)};
      if (result == Ok) {
        BOOST_LOG(info) << "Display device configuration applied successfully.";
      } else if (result == ApiTemporarilyUnavailable) {
        BOOST_LOG(warning) << "Display device configuration API is temporarily unavailable. Will retry.";
      } else {
        BOOST_LOG(error) << "Display device configuration failed with result: " << apply_result_name(result);
      }

      if (result != ApiTemporarilyUnavailable) {
        stop_token.requestStop();
      }
    },
                                  {.m_sleep_durations = {DEFAULT_RETRY_INTERVAL}});
  }

  void revert_configuration() {
    std::lock_guard lock {DD_DATA.mutex};
    revert_configuration_unlocked(revert_option_e::try_indefinitely_with_delay);
  }

  void flush_pending_revert() {
    if (stream_display_claimed()) {
      return;
    }
    std::lock_guard lock {DD_DATA.mutex};
    if (stream_display_claimed()) {
      return;
    }
    flush_pending_revert_unlocked(true);
  }

  bool has_secondary_recovery() {
    return DD_DATA.secondary_recovery_state && DD_DATA.secondary_recovery_state->has_recovery();
  }

  bool reset_persistence() {
    std::lock_guard lock {DD_DATA.mutex};
    DD_DATA.immediate_revert_active = false;
    if (DD_DATA.secondary_recovery_state) {
      DD_DATA.secondary_recovery_state->clear();
    }
    if (DD_DATA.pending_virtual_restores_state) {
      DD_DATA.pending_virtual_restores_state->clear();
    }
    if (!DD_DATA.sm_instance) {
      // Platform is not supported, assume success.
      return true;
    }

    return DD_DATA.sm_instance->execute([](auto &settings_iface, auto &stop_token) {
      // Whatever the outcome is we want to stop interfering with the user,
      // so any schedulers need to be stopped.
      stop_token.requestStop();
      return settings_iface.resetPersistence();
    });
  }

  EnumeratedDeviceList enumerate_devices() {
    std::lock_guard lock {DD_DATA.mutex};
    if (!DD_DATA.sm_instance) {
      // Platform is not supported.
      return {};
    }

    return DD_DATA.sm_instance->execute([](auto &settings_iface) {
      return settings_iface.enumAvailableDevices();
    });
  }

  StringSet enumerate_mttvdd_targets() {
    StringSet targets;
#ifdef _WIN32
    const WinApiLayer api;
    const auto paths = api.queryDisplayConfig(QueryType::All);
    const auto interfaces = SetupDiCreateDeviceInfoList(nullptr, nullptr);
    if (interfaces == INVALID_HANDLE_VALUE) {
      return targets;
    }
    const std::unique_ptr<void, decltype(&SetupDiDestroyDeviceInfoList)> cleanup {interfaces, SetupDiDestroyDeviceInfoList};
    if (!paths) {
      return targets;
    }

    for (const auto &path : paths->m_paths) {
      if (!path.targetInfo.targetAvailable) {
        continue;
      }
      const auto monitor_path = utf_utils::from_utf8(api.getMonitorDevicePath(path));
      SP_DEVICE_INTERFACE_DATA monitor {.cbSize = sizeof(SP_DEVICE_INTERFACE_DATA)};
      if (monitor_path.empty() || !SetupDiOpenDeviceInterfaceW(interfaces, monitor_path.c_str(), 0, &monitor)) {
        continue;
      }

      DWORD required_bytes {};
      SP_DEVINFO_DATA device {.cbSize = sizeof(SP_DEVINFO_DATA)};
      // SetupAPI can fill device info without copying the variable-length interface path.
      SetupDiGetDeviceInterfaceDetailW(interfaces, &monitor, nullptr, 0, &required_bytes, &device);
      DEVINST parent {};
      if (GetLastError() != ERROR_INSUFFICIENT_BUFFER || required_bytes == 0 || CM_Get_Parent(&parent, device.DevInst, 0) != CR_SUCCESS) {
        continue;
      }

      if (is_mttvdd_devnode(parent)) {
        if (auto id = api.getDeviceId(path); !id.empty()) {
          targets.insert(std::move(id));
        }
      }
    }
#elif defined(__APPLE__)
    if (platf::macos::virtual_display::is_available()) {
      targets.emplace(platf::macos::virtual_display::VIRTUAL_DISPLAY_ID);
    }
#endif
    return targets;
  }

  EnumeratedDeviceList enumerate_stream_devices() {
    auto devices = enumerate_devices();
#ifdef __APPLE__
    if (const auto active_id = platf::macos::virtual_display::active_display_id()) {
      const auto display_name = std::to_string(*active_id);
      const auto it = std::ranges::find(devices, display_name, &EnumeratedDevice::m_display_name);
      if (it != devices.end()) {
        it->m_device_id = std::string {platf::macos::virtual_display::VIRTUAL_DISPLAY_ID};
      }
    } else if (platf::macos::virtual_display::is_available()) {
      devices.push_back(EnumeratedDevice {.m_device_id = std::string {platf::macos::virtual_display::VIRTUAL_DISPLAY_ID}, .m_display_name = {}, .m_friendly_name = "SideLantern Virtual Display", .m_info = std::nullopt});
    }
#endif
    return devices;
  }

  stream_display_t select_stream_display(stream_mode_e mode, const EnumeratedDeviceList &devices, std::string_view configured_output, const StringSet &virtual_targets, bool has_secondary_recovery) {
    const auto active = [](const auto &device) {
      return device.m_info && !device.m_device_id.empty() && !device.m_display_name.empty();
    };
    const auto valid_resolution = [](const EnumeratedDevice &device) -> std::optional<Resolution> {
      if (!device.m_info || device.m_info->m_resolution.m_width == 0 || device.m_info->m_resolution.m_height == 0) {
        return std::nullopt;
      }
      return device.m_info->m_resolution;
    };
    const auto primary = std::ranges::find_if(devices, [&](const auto &device) {
      return active(device) && device.m_info->m_primary;
    });
    if (mode == stream_mode_e::primary) {
      if (primary == devices.end()) {
        return {.reason = "primary_display_unavailable"};
      }
      return {primary->m_device_id, primary->m_display_name, {}, false, virtual_targets.contains(primary->m_device_id), valid_resolution(*primary)};
    }

    if (primary == devices.end()) {
      return {.reason = "secondary_display_unavailable"};
    }

    if (mode == stream_mode_e::secondary) {
      const auto active_count = std::ranges::count_if(devices, [](const auto &device) {
        return device.m_info.has_value();
      });
      if (active_count == 1) {
        const bool is_virtual_primary = virtual_targets.contains(primary->m_device_id);
        const bool matches_configured = !configured_output.empty() && primary->m_device_id == configured_output;
        const bool is_sole_virtual = virtual_targets.size() == 1 && is_virtual_primary;
        if ((matches_configured && (is_virtual_primary || has_secondary_recovery)) || is_sole_virtual) {
          const bool has_inactive_non_virtual = std::ranges::any_of(devices, [&](const auto &device) {
            return !device.m_device_id.empty() &&
                   !device.m_info &&
                   device.m_device_id != primary->m_device_id &&
                   !virtual_targets.contains(device.m_device_id);
          });
          if (has_secondary_recovery || has_inactive_non_virtual) {
            return {primary->m_device_id, primary->m_display_name, {}, false, is_virtual_primary, valid_resolution(*primary), true};
          }
        }
      }
    }

    const auto eligible = [&](const auto &device) {
      return !device.m_device_id.empty() && (!device.m_info || (active(device) && !device.m_info->m_primary));
    };
    auto target = std::ranges::find_if(devices, [&](const auto &device) {
      return eligible(device) && device.m_device_id == configured_output;
    });
    if (target == devices.end()) {
      const auto automatic = [&](const auto &device) {
        return eligible(device) && virtual_targets.contains(device.m_device_id);
      };
      target = std::ranges::find_if(devices, automatic);
      if (target != devices.end() && std::ranges::find_if(std::next(target), devices.end(), automatic) != devices.end()) {
        return {.reason = "multiple_secondary_displays"};
      }
    }
    if (target == devices.end() || (target->m_info && std::ranges::any_of(devices, [&](const auto &device) {
                                      return &device != &*target && device.m_info && device.m_info->m_origin_point == target->m_info->m_origin_point;
                                    }))) {
      return {.reason = "secondary_display_unavailable"};
    }
    const auto needs_activation = !target->m_info;
    if (mode == stream_mode_e::secondary && std::ranges::count_if(devices, [](const auto &device) {
                                              return device.m_info.has_value();
                                            }) != (needs_activation ? 1 : 2)) {
      return {.reason = "other_displays_active"};
    }
    return {target->m_device_id, target->m_display_name, {}, needs_activation, virtual_targets.contains(target->m_device_id), valid_resolution(*target)};
  }

  namespace {
    std::atomic_bool explicit_capture_claimed {false};  ///< Exclusive capture claim retained until the ticket and stream release it.

    /** @brief Release the capture claim and restore the layout if this request had changed it. */
    class stream_display_claim_t final: public platf::deinit_t {
    public:
      std::string device_id;  ///< Stable display device ID owned by this claim.
      stream_mode_e stream_mode {stream_mode_e::primary};  ///< Requested SideLantern stream mode.
      bool is_virtual {false};  ///< True when this claim targets a managed virtual display.
      bool virtual_display_was_active {false};  ///< True when the virtual display was already active before launch.
      bool restore_layout {false};  ///< Whether applying the temporary layout was attempted.
      bool remember_resolution {false};  ///< Whether a virtual desktop resolution is tracked for this capture.
      bool destroy_macos_virtual_display {false};  ///< Whether a temporary macOS virtual display should be removed on release.
      bool restore_hdr_before_revert {false};  ///< Whether HDR must be restored before topology revert detaches a temporary virtual display.
      std::optional<windows_virtual_mode_restore_t> restore_windows_virtual_display_mode;  ///< Previous mode to restore when an existing Windows MttVDD display was resized for the stream.
      std::optional<windows_virtual_hdr_restore_t> restore_windows_virtual_display_hdr;  ///< Previous HDR state to restore when a Windows MttVDD display's HDR state was changed for the stream.
#ifdef __APPLE__
      std::optional<platf::macos::virtual_display::mode_t> restore_macos_virtual_display_mode;  ///< Previous mode to restore when an existing macOS virtual display was resized for the stream.
      bool restore_macos_secondary_mirror {false};  ///< Whether macOS secondary display mirror and backlight dimming must be restored on release.
#endif

      /** @brief Restore the display configuration before allowing another launch. */
      ~stream_display_claim_t() override {
        const bool has_macos_restore =
#ifdef __APPLE__
          restore_macos_virtual_display_mode.has_value();
#else
          false;
#endif
        const bool has_macos_secondary_restore =
#ifdef __APPLE__
          restore_macos_secondary_mirror;
#else
          false;
#endif
        const bool has_windows_restore = restore_windows_virtual_display_mode.has_value();
        const bool has_windows_hdr_restore = restore_windows_virtual_display_hdr.has_value();
        if (restore_layout || remember_resolution || destroy_macos_virtual_display || has_macos_restore || has_macos_secondary_restore || has_windows_restore || has_windows_hdr_restore) {
          std::lock_guard lock {DD_DATA.mutex};
          if (restore_layout) {
            std::optional<windows_virtual_hdr_restore_t> post_revert_hdr_restore;
            if (restore_windows_virtual_display_hdr) {
              if (restore_hdr_before_revert) {
                restore_virtual_hdr_state(*restore_windows_virtual_display_hdr, DD_DATA.get_virtual_hdr_state, DD_DATA.set_virtual_hdr_state);
              } else {
                post_revert_hdr_restore = restore_windows_virtual_display_hdr;
              }
            }
            revert_configuration_unlocked(revert_option_e::try_indefinitely, restore_windows_virtual_display_mode, post_revert_hdr_restore);
          } else {
            if (remember_resolution) {
              remember_virtual_resolution_unlocked();
            }
            if (restore_windows_virtual_display_mode && (DD_DATA.apply_virtual_mode || DD_DATA.apply_virtual_resolution)) {
              const auto &restore = *restore_windows_virtual_display_mode;
              const bool ok = DD_DATA.apply_virtual_mode ?
                                DD_DATA.apply_virtual_mode(restore.device_id, restore.resolution, restore.refresh_rate) :
                                DD_DATA.apply_virtual_resolution(restore.device_id, restore.resolution);
              if (!ok) {
                BOOST_LOG(warning) << "Could not restore Windows virtual display mode to "
                                   << restore.resolution.m_width << 'x' << restore.resolution.m_height
                                   << (restore.refresh_rate ? std::format("@{}Hz", *restore.refresh_rate) : std::string {}) << '.';
              }
            }
            if (restore_windows_virtual_display_hdr) {
              restore_virtual_hdr_state(*restore_windows_virtual_display_hdr, DD_DATA.get_virtual_hdr_state, DD_DATA.set_virtual_hdr_state);
            }
          }
#ifdef __APPLE__
          if (restore_macos_secondary_mirror) {
            restore_macos_secondary_mirror = false;
            platf::macos::secondary_display::deactivate_and_restore();
          }
          if (destroy_macos_virtual_display) {
            platf::macos::virtual_display::disable();
          } else if (restore_macos_virtual_display_mode && platf::macos::virtual_display::active_display_id()) {
            if (!platf::macos::virtual_display::enable(*restore_macos_virtual_display_mode)) {
              BOOST_LOG(warning) << "Could not restore macOS virtual display mode to "
                                 << restore_macos_virtual_display_mode->width << 'x'
                                 << restore_macos_virtual_display_mode->height << '@'
                                 << restore_macos_virtual_display_mode->refresh_rate << "Hz.";
            }
          }
#endif
        }
        explicit_capture_claimed = false;
      }
    };
  }  // namespace

  bool stream_display_claimed() {
    return explicit_capture_claimed.load();
  }

  namespace {
    /**
     * @brief Validate that a virtual display mode has positive dimensions and a valid refresh rate.
     * @param mode Display mode candidate.
     * @return True when width > 0, height > 0, and refresh_rate > 1.
     */
    bool is_valid_virtual_display_mode(const virtual_display_mode_t &mode) {
      return mode.width > 0 && mode.height > 0 && mode.refresh_rate > 1;
    }
  }  // namespace

  std::string_view virtual_display_state_name(const virtual_display_state_e state) {
    using enum virtual_display_state_e;

    switch (state) {
      case unavailable:
        return "unavailable";
      case ready:
        return "ready";
      case active:
        return "active";
      case multiple_targets:
        return "multiple_targets";
      case primary_or_sole:
        return "primary_or_sole";
      case mirrored:
        return "mirrored";
    }

    return "unavailable";
  }

  std::vector<virtual_display_mode_t> normalize_virtual_display_modes(const std::vector<virtual_display_mode_t> &raw_modes) {
    std::vector<virtual_display_mode_t> result;
    result.reserve(raw_modes.size());
    for (const auto &mode : raw_modes) {
      if (is_valid_virtual_display_mode(mode)) {
        result.push_back(mode);
      }
    }
    std::ranges::sort(result, [](const auto &lhs, const auto &rhs) {
      if (lhs.width != rhs.width) {
        return lhs.width < rhs.width;
      }
      if (lhs.height != rhs.height) {
        return lhs.height < rhs.height;
      }
      return lhs.refresh_rate < rhs.refresh_rate;
    });
    const auto duplicates = std::ranges::unique(result);
    result.erase(duplicates.begin(), duplicates.end());
    return result;
  }

  std::optional<virtual_display_mode_t> select_virtual_display_mode(
    const std::vector<virtual_display_mode_t> &supported_modes,
    const unsigned int width,
    const unsigned int height,
    const std::optional<unsigned int> refresh_rate
  ) {
    if (width == 0 || height == 0 || (refresh_rate && *refresh_rate <= 1)) {
      return std::nullopt;
    }

    const auto normalized = normalize_virtual_display_modes(supported_modes);
    std::optional<virtual_display_mode_t> best;
    for (const auto &mode : normalized) {
      if (mode.width != width || mode.height != height) {
        continue;
      }
      if (refresh_rate) {
        if (mode.refresh_rate == *refresh_rate) {
          return mode;
        }
      } else {
        best = mode;
      }
    }
    return best;
  }

  namespace {
    /**
     * @brief Compare two refresh rates against a requested frame rate.
     * @param lhs First candidate refresh rate in Hz.
     * @param rhs Second candidate refresh rate in Hz.
     * @param req_fps Requested frame rate in Hz (non-positive prefers highest refresh rate).
     * @return True when `lhs` is strictly preferred over `rhs`.
     */
    bool is_better_refresh_rate(const unsigned int lhs, const unsigned int rhs, const int req_fps) {
      if (req_fps <= 0) {
        return lhs > rhs;
      }
      const auto target_fps = static_cast<unsigned int>(req_fps);
      const auto rank = [&](const unsigned int fps) -> std::pair<int, unsigned int> {
        if (fps == target_fps) {
          return {0, 0};
        }
        if (fps > target_fps) {
          return {1, fps - target_fps};
        }
        return {2, target_fps - fps};
      };
      return rank(lhs) < rank(rhs);
    }

    /**
     * @brief Report whether two virtual display modes match for auto-resolution switching.
     * @param lhs Target mode to satisfy.
     * @param rhs Current mode reported by the display.
     * @return True when dimensions match and, if `lhs` specifies a refresh rate, `rhs` matches it.
     */
    bool virtual_display_modes_match(const virtual_display_mode_t &lhs, const virtual_display_mode_t &rhs) {
      if (lhs.width != rhs.width || lhs.height != rhs.height) {
        return false;
      }
      if (lhs.refresh_rate > 1) {
        return rhs.refresh_rate == lhs.refresh_rate;
      }
      return true;
    }

    /**
     * @brief Extract normalized even dimensions from a client stream request.
     * @param requested_mode Optional client-requested mode.
     * @return Even resolution when positive and valid, otherwise `std::nullopt`.
     */
    std::optional<Resolution> normalized_requested_resolution(const std::optional<stream_request_mode_t> &requested_mode) {
      if (!requested_mode || requested_mode->width <= 0 || requested_mode->height <= 0) {
        return std::nullopt;
      }
      const auto width = static_cast<unsigned int>(requested_mode->width) & ~1U;
      const auto height = static_cast<unsigned int>(requested_mode->height) & ~1U;
      if (width == 0 || height == 0) {
        return std::nullopt;
      }
      return Resolution {width, height};
    }

    /**
     * @brief Read the active resolution and rounded refresh rate of a display device.
     * @param devices Enumerated display topology snapshot.
     * @param id Stable display device ID.
     * @return Active mode when present with non-zero dimensions, otherwise `std::nullopt`.
     */
    std::optional<virtual_display_mode_t> active_mode(const EnumeratedDeviceList &devices, const std::string &id) {
      const auto it = std::ranges::find(devices, id, &EnumeratedDevice::m_device_id);
      if (it == devices.end() || !it->m_info) {
        return std::nullopt;
      }
      const auto &resolution = it->m_info->m_resolution;
      if (resolution.m_width == 0 || resolution.m_height == 0) {
        return std::nullopt;
      }
      return virtual_display_mode_t {
        resolution.m_width,
        resolution.m_height,
        rounded_refresh_rate(it->m_info->m_refresh_rate),
      };
    }

    /**
     * @brief Read the active HDR state of a display device from an enumerated snapshot.
     * @param devices Enumerated display topology snapshot.
     * @param id Stable display device ID.
     * @return HDR state when active and reported, otherwise `std::nullopt`.
     */
    std::optional<HdrState> active_hdr_state(const EnumeratedDeviceList &devices, const std::string &id) {
      const auto it = std::ranges::find(devices, id, &EnumeratedDevice::m_device_id);
      if (it == devices.end() || !it->m_info) {
        return std::nullopt;
      }
      return it->m_info->m_hdr_state;
    }

    /**
     * @brief Verify that the enumerated display topology satisfies the requested stream mode.
     * @param mode Requested stream mode (`extend` or `secondary`).
     * @param before Display topology snapshot captured before stream preparation.
     * @param devices Current display topology snapshot to validate.
     * @param target_device_id Stable ID of the target stream display.
     * @return True when the topology satisfies all invariants for `mode`.
     */
    bool is_stream_topology_prepared(
      const stream_mode_e mode,
      const EnumeratedDeviceList &before,
      const EnumeratedDeviceList &devices,
      const std::string &target_device_id
    ) {
      if (mode == stream_mode_e::extend) {
        const auto prepared = select_stream_display(mode, devices, target_device_id);
        return prepared.reason.empty() &&
               !prepared.needs_activation &&
               std::ranges::all_of(before, [&](const auto &original) {
                 if (!original.m_info || original.m_device_id == target_device_id) {
                   return true;
                 }
                 const auto existing = std::ranges::find(devices, original.m_device_id, &EnumeratedDevice::m_device_id);
                 return existing != devices.end() && existing->m_info == original.m_info;
               });
      }
      return std::ranges::count_if(devices, [](const auto &device) {
               return device.m_info.has_value();
             }) == 1 &&
             is_device_active(devices, target_device_id);
    }

    /**
     * @brief Apply the client's requested HDR/SDR state to a Windows MttVDD virtual display on a best-effort basis.
     * @param device_id Stable virtual display device ID.
     * @param enable_hdr Client HDR request (`true` = HDR enabled, `false` = SDR / HDR disabled).
     * @param previous_hdr Optional HDR state captured before layout changes.
     * @param restore_out Receives the restore record when the HDR state was changed or differs from `previous_hdr`.
     * @return True when `set_virtual_hdr_state` was invoked and succeeded.
     */
    bool apply_virtual_hdr_for_stream(
      const std::string &device_id,
      const bool enable_hdr,
      const std::optional<HdrState> &previous_hdr,
      std::optional<windows_virtual_hdr_restore_t> &restore_out
    ) {
      const HdrState target_hdr = enable_hdr ? HdrState::Enabled : HdrState::Disabled;
      if (!DD_DATA.set_virtual_hdr_state) {
        if (enable_hdr) {
          BOOST_LOG(warning) << "Cannot enable HDR on virtual display " << device_id
                             << " because HDR control is unavailable; continuing in SDR.";
        }
        return false;
      }

      const auto current_hdr = DD_DATA.get_virtual_hdr_state ? DD_DATA.get_virtual_hdr_state(device_id) : std::nullopt;
      const auto effective_current = current_hdr.or_else([&] {
        return previous_hdr;
      });
      if (!effective_current) {
        if (enable_hdr) {
          BOOST_LOG(warning) << "Virtual display " << device_id
                             << " does not report HDR support (check HDRPlus in vdd_settings.xml); continuing in SDR.";
        }
        return false;
      }
      if (*effective_current == target_hdr) {
        if (previous_hdr && *previous_hdr != target_hdr) {
          restore_out = windows_virtual_hdr_restore_t {.device_id = device_id, .state = *previous_hdr};
        }
        return false;
      }
      if (DD_DATA.set_virtual_hdr_state(device_id, target_hdr)) {
        BOOST_LOG(info) << "Switched virtual display HDR state for " << device_id
                        << " from " << hdr_state_name(*effective_current)
                        << " to " << hdr_state_name(target_hdr) << '.';
        restore_out = windows_virtual_hdr_restore_t {
          .device_id = device_id,
          .state = previous_hdr.value_or(*effective_current),
        };
        return true;
      }
      BOOST_LOG(warning) << "Could not switch virtual display HDR state for " << device_id
                         << " to " << hdr_state_name(target_hdr)
                         << "; continuing with existing color mode.";
      return false;
    }

    /**
     * @brief Convert a `virtual_display_mode_t` to a `windows_virtual_mode_restore_t`.
     * @param device_id Stable virtual display device ID.
     * @param mode Previous active mode before stream adaptation.
     * @return Restore record capturing resolution and optional refresh rate.
     */
    windows_virtual_mode_restore_t make_windows_restore(const std::string &device_id, const virtual_display_mode_t &mode) {
      return {
        .device_id = device_id,
        .resolution = Resolution {mode.width, mode.height},
        .refresh_rate = mode.refresh_rate > 1 ? std::optional {mode.refresh_rate} : std::nullopt,
      };
    }

    /**
     * @brief Resolve the best virtual display mode for a client request using live mode enumeration when available.
     * @param device_id Stable virtual display device ID.
     * @param requested_mode Valid client-requested stream geometry.
     * @param live_current Receives the active live mode when enumeration is available.
     * @return Selected mode, or `std::nullopt` when no eligible mode is available.
     */
    std::optional<virtual_display_mode_t> resolve_requested_virtual_mode(
      const std::string &device_id,
      const stream_request_mode_t &requested_mode,
      std::optional<virtual_display_mode_t> &live_current
    ) {
      live_current.reset();
      if (!DD_DATA.enumerate_virtual_modes) {
        const auto norm_res = normalized_requested_resolution(requested_mode);
        if (!norm_res) {
          return std::nullopt;
        }
        return virtual_display_mode_t {
          norm_res->m_width,
          norm_res->m_height,
          requested_mode.fps > 1 ? static_cast<unsigned int>(requested_mode.fps) : 0U,
        };
      }
      const auto supported = DD_DATA.enumerate_virtual_modes(device_id, live_current);
      if (supported.empty()) {
        return std::nullopt;
      }
      return select_nearest_virtual_display_mode(supported, requested_mode.width, requested_mode.height, requested_mode.fps);
    }

    /**
     * @brief Apply a virtual display resolution and optional refresh rate directly when supported.
     * @param settings_iface Settings manager used only as a fallback when no direct applier is installed.
     * @param config Base configuration used for the fallback path.
     * @param device_id Stable virtual display device ID.
     * @param resolution Target resolution in pixels.
     * @param refresh_rate Optional target refresh rate in Hz.
     * @return True if the mode change succeeded.
     */
    bool apply_direct_virtual_mode(
      SettingsManagerInterface &settings_iface,
      SingleDisplayConfiguration config,
      const std::string &device_id,
      const Resolution &resolution,
      const std::optional<unsigned int> refresh_rate
    ) {
      if (DD_DATA.apply_virtual_mode) {
        return DD_DATA.apply_virtual_mode(device_id, resolution, refresh_rate);
      }
      if (DD_DATA.apply_virtual_resolution) {
        return DD_DATA.apply_virtual_resolution(device_id, resolution);
      }
      config.m_resolution = resolution;
      if (refresh_rate && *refresh_rate > 1) {
        config.m_refresh_rate = FloatingPoint {Rational {*refresh_rate, 1}};
      }
      return settings_iface.applySettings(config) == SettingsManagerInterface::ApplyResult::Ok;
    }
  }  // namespace

  std::optional<virtual_display_mode_t> select_nearest_virtual_display_mode(
    const std::vector<virtual_display_mode_t> &supported_modes,
    const int req_w,
    const int req_h,
    const int req_fps
  ) {
    if (req_w <= 0 || req_h <= 0) {
      return std::nullopt;
    }
    const unsigned int norm_w = static_cast<unsigned int>(req_w) & ~1U;
    const unsigned int norm_h = static_cast<unsigned int>(req_h) & ~1U;
    if (norm_w == 0 || norm_h == 0) {
      return std::nullopt;
    }

    const auto normalized = normalize_virtual_display_modes(supported_modes);
    if (normalized.empty()) {
      return std::nullopt;
    }

    std::optional<virtual_display_mode_t> exact;
    for (const auto &mode : normalized) {
      if (mode.width != norm_w || mode.height != norm_h) {
        continue;
      }
      if (!exact || is_better_refresh_rate(mode.refresh_rate, exact->refresh_rate, req_fps)) {
        exact = mode;
      }
    }
    if (exact) {
      return exact;
    }

    constexpr double ASPECT_TOLERANCE = 0.03;
    constexpr double EPSILON = 1e-9;
    constexpr unsigned int MIN_FALLBACK_LONG_EDGE = 640;
    constexpr unsigned int MIN_FALLBACK_SHORT_EDGE = 360;

    const bool req_landscape = norm_w >= norm_h;
    const double req_aspect = static_cast<double>(norm_w) / static_cast<double>(norm_h);
    const double req_area = static_cast<double>(norm_w) * static_cast<double>(norm_h);

    struct score_t {
      double aspect_bucket {0.0};
      double scale_error {0.0};
      bool downscaled {false};
      double raw_aspect_error {0.0};
    };

    const auto score_mode = [&](const virtual_display_mode_t &mode) -> score_t {
      const double aspect = static_cast<double>(mode.width) / static_cast<double>(mode.height);
      const double area = static_cast<double>(mode.width) * static_cast<double>(mode.height);
      const double raw_aspect_error = std::abs(std::log(aspect / req_aspect));
      const double scale_log = std::log(area / req_area);
      return {
        .aspect_bucket = raw_aspect_error < ASPECT_TOLERANCE ? 0.0 : raw_aspect_error,
        .scale_error = std::abs(scale_log),
        .downscaled = scale_log < -EPSILON,
        .raw_aspect_error = raw_aspect_error,
      };
    };

    std::optional<virtual_display_mode_t> best;
    score_t best_score;
    for (const auto &mode : normalized) {
      const auto [short_edge, long_edge] = std::minmax(mode.width, mode.height);
      if (long_edge < MIN_FALLBACK_LONG_EDGE || short_edge < MIN_FALLBACK_SHORT_EDGE) {
        continue;
      }
      if ((mode.width >= mode.height) != req_landscape) {
        continue;
      }

      const auto candidate_score = score_mode(mode);
      if (!best) {
        best = mode;
        best_score = candidate_score;
        continue;
      }

      if (std::abs(candidate_score.aspect_bucket - best_score.aspect_bucket) > EPSILON) {
        if (candidate_score.aspect_bucket < best_score.aspect_bucket) {
          best = mode;
          best_score = candidate_score;
        }
        continue;
      }
      if (std::abs(candidate_score.scale_error - best_score.scale_error) > EPSILON) {
        if (candidate_score.scale_error < best_score.scale_error) {
          best = mode;
          best_score = candidate_score;
        }
        continue;
      }
      if (candidate_score.downscaled != best_score.downscaled) {
        if (!candidate_score.downscaled) {
          best = mode;
          best_score = candidate_score;
        }
        continue;
      }
      if (mode.width != best->width || mode.height != best->height) {
        if (std::abs(candidate_score.raw_aspect_error - best_score.raw_aspect_error) > EPSILON) {
          if (candidate_score.raw_aspect_error < best_score.raw_aspect_error) {
            best = mode;
            best_score = candidate_score;
          }
          continue;
        }
        if (is_better_refresh_rate(mode.refresh_rate, best->refresh_rate, req_fps)) {
          best = mode;
          best_score = candidate_score;
        }
        continue;
      }
      if (is_better_refresh_rate(mode.refresh_rate, best->refresh_rate, req_fps)) {
        best = mode;
        best_score = candidate_score;
      }
    }
    return best;
  }

  virtual_display_status_t evaluate_virtual_display_status(
    const EnumeratedDeviceList &devices,
    const StringSet &virtual_targets,
    std::string_view configured_output,
    const std::vector<virtual_display_mode_t> &supported_modes,
    std::optional<virtual_display_mode_t> current_mode,
    const bool driver_detected
  ) {
    virtual_display_status_t status;
    status.detected = driver_detected || !virtual_targets.empty();

    std::vector<const EnumeratedDevice *> matching;
    for (const auto &device : devices) {
      if (!device.m_device_id.empty() && virtual_targets.contains(device.m_device_id)) {
        matching.push_back(&device);
      }
    }

    if (matching.empty()) {
      status.state = virtual_display_state_e::unavailable;
      return status;
    }

    status.available = true;
    status.detected = true;

    const EnumeratedDevice *selected = nullptr;
    if (matching.size() == 1) {
      selected = matching.front();
    } else if (!configured_output.empty()) {
      const auto it = std::ranges::find_if(matching, [&](const EnumeratedDevice *device) {
        return boost::iequals(device->m_device_id, configured_output);
      });
      if (it != matching.end()) {
        selected = *it;
      }
    }

    if (!selected) {
      status.controllable = false;
      status.enabled = std::ranges::any_of(matching, [](const EnumeratedDevice *device) {
        return device->m_info.has_value();
      });
      status.state = virtual_display_state_e::multiple_targets;
      return status;
    }

    status.output_id = selected->m_device_id;

    const auto active_count = static_cast<std::size_t>(std::ranges::count_if(devices, [](const EnumeratedDevice &device) {
      return device.m_info.has_value();
    }));

    if (!selected->m_info) {
      status.enabled = false;
      if (active_count > 0) {
        status.controllable = true;
        status.state = virtual_display_state_e::ready;
      } else {
        status.controllable = false;
        status.state = virtual_display_state_e::unavailable;
      }
      return status;
    }

    status.enabled = true;
    status.display_name = selected->m_display_name;

    if (current_mode && is_valid_virtual_display_mode(*current_mode)) {
      status.current_mode = current_mode;
    } else {
      const auto derived_hz = rounded_refresh_rate(selected->m_info->m_refresh_rate);
      const virtual_display_mode_t derived {
        selected->m_info->m_resolution.m_width,
        selected->m_info->m_resolution.m_height,
        derived_hz,
      };
      if (is_valid_virtual_display_mode(derived)) {
        status.current_mode = derived;
      }
    }

    const bool mirrored = std::ranges::any_of(devices, [&](const EnumeratedDevice &device) {
      return &device != selected && device.m_info && device.m_info->m_origin_point == selected->m_info->m_origin_point;
    });
    if (mirrored) {
      status.controllable = false;
      status.state = virtual_display_state_e::mirrored;
      return status;
    }

    if (selected->m_info->m_primary || active_count <= 1) {
      status.controllable = false;
      status.state = virtual_display_state_e::primary_or_sole;
      return status;
    }

    status.controllable = true;
    status.state = virtual_display_state_e::active;
    status.modes = normalize_virtual_display_modes(supported_modes);
    return status;
  }

  virtual_display_status_t windows_virtual_display_status([[maybe_unused]] std::string_view configured_output) {
#ifdef _WIN32
    std::lock_guard lock {DD_DATA.mutex};
    const auto api = std::make_shared<WinApiLayer>();
    const WinDisplayDevice win_dd {api, false};
    return query_windows_virtual_display_status(win_dd, configured_output);
#else
    return {};
#endif
  }

  std::optional<virtual_display_apply_result_t> check_virtual_display_mutation_guard(
    const virtual_display_request_t &request,
    const virtual_display_status_t &status,
    std::string_view configured_output,
    const bool stream_active,
    std::string_view active_capture_output,
    const bool display_claimed,
    const bool has_pending_restores
  ) {
    if (display_claimed) {
      return virtual_display_apply_result_t {.ok = false, .http_status = 409, .error = "stream_active"};
    }

    if (stream_active) {
      if (has_pending_restores && (!status.enabled || !request.enabled)) {
        return virtual_display_apply_result_t {.ok = false, .http_status = 409, .error = "stream_active"};
      }
      if (!request.enabled) {
        const bool using_virtual = (!status.display_name.empty() &&
                                    (boost::iequals(active_capture_output, status.display_name) ||
                                     boost::iequals(configured_output, status.display_name))) ||
                                   (!status.output_id.empty() && boost::iequals(configured_output, status.output_id));
        if (using_virtual) {
          return virtual_display_apply_result_t {.ok = false, .http_status = 409, .error = "stream_active"};
        }
      }
      return std::nullopt;
    }

    if (has_pending_restores) {
      return virtual_display_apply_result_t {.ok = false, .http_status = 400, .error = "display_revert_pending"};
    }

    return std::nullopt;
  }

  virtual_display_apply_result_t set_windows_virtual_display(
    [[maybe_unused]] const virtual_display_request_t &request,
    [[maybe_unused]] std::string_view configured_output,
    [[maybe_unused]] const bool stream_active,
    [[maybe_unused]] std::string_view active_capture_output
  ) {
#ifdef _WIN32
    if (stream_display_claimed()) {
      return {.ok = false, .http_status = 409, .error = "stream_active"};
    }

    const bool mode_requested = request.width.has_value() || request.height.has_value() || request.refresh_rate.has_value();
    if (request.enabled && mode_requested) {
      if (!request.width || !request.height || *request.width == 0 || *request.height == 0 || (request.refresh_rate && *request.refresh_rate <= 1)) {
        return {.ok = false, .http_status = 400, .error = "invalid_mode"};
      }
    }

    std::lock_guard lock {DD_DATA.mutex};
    if (stream_display_claimed()) {
      return {.ok = false, .http_status = 409, .error = "stream_active"};
    }

    // Complete any delayed stream revert or pending secondary recovery before applying a manual
    // desktop UI change so it cannot run later and undo the user's explicit toggle.
    if (!stream_active) {
      flush_pending_revert_unlocked(false);
    }

    const bool pending_restores = (DD_DATA.persistence_watch && DD_DATA.persistence_watch->has_pending_restores()) ||
                                  (DD_DATA.secondary_recovery_state && DD_DATA.secondary_recovery_state->has_recovery());
    if (!stream_active && pending_restores) {
      return {.ok = false, .http_status = 400, .error = "display_revert_pending"};
    }

    const auto api = std::make_shared<WinApiLayer>();
    WinDisplayDevice win_dd {api, true};
    auto status = query_windows_virtual_display_status(win_dd, configured_output);

    if (const auto blocked = check_virtual_display_mutation_guard(request, status, configured_output, stream_active, active_capture_output, stream_display_claimed(), pending_restores)) {
      return *blocked;
    }

    if (!status.available) {
      return {.ok = false, .http_status = 400, .error = "virtual_display_unavailable"};
    }
    if (status.state == virtual_display_state_e::multiple_targets) {
      return {.ok = false, .http_status = 400, .error = "multiple_virtual_displays"};
    }
    if (status.state == virtual_display_state_e::mirrored) {
      return {.ok = false, .http_status = 400, .error = "mirrored_display"};
    }
    if (status.state == virtual_display_state_e::primary_or_sole) {
      return {.ok = false, .http_status = 400, .error = "primary_or_sole_display"};
    }
    if (!status.controllable || status.output_id.empty()) {
      return {.ok = false, .http_status = 400, .error = "virtual_display_unavailable"};
    }

    const std::string target_id = status.output_id;

    if (!request.enabled) {
      if (!status.enabled) {
        return {.ok = true, .http_status = 200, .error = {}};
      }
      if (!DD_DATA.virtual_resolution_file.empty()) {
        if (const auto resolution = active_resolution(win_dd.enumAvailableDevices(), target_id)) {
          store_virtual_resolution(DD_DATA.virtual_resolution_file, target_id, *resolution);
        }
      }
      if (!detach_windows_virtual_display(*api, win_dd, target_id)) {
        return {.ok = false, .http_status = 400, .error = "disable_failed"};
      }
      return {.ok = true, .http_status = 200, .error = {}};
    }

    bool newly_enabled = false;
    if (!status.enabled) {
      auto topology = win_dd.getCurrentTopology();
      if (!win_dd.isTopologyValid(topology)) {
        return {.ok = false, .http_status = 400, .error = "enable_failed"};
      }
      if (!topology_contains_device(topology, target_id)) {
        topology.push_back({target_id});
        if (!win_dd.setTopology(topology)) {
          return {.ok = false, .http_status = 400, .error = "enable_failed"};
        }
        newly_enabled = true;
      }
      status = query_windows_virtual_display_status(win_dd, configured_output);
      if (!status.enabled || !status.controllable || status.display_name.empty()) {
        if (newly_enabled) {
          static_cast<void>(detach_windows_virtual_display(*api, win_dd, target_id));
        }
        return {.ok = false, .http_status = 400, .error = "enable_failed"};
      }
    }

    const auto &supported_modes = status.modes;
    const auto &current_mode = status.current_mode;

    if (mode_requested) {
      const auto chosen = select_virtual_display_mode(supported_modes, *request.width, *request.height, request.refresh_rate);
      if (!chosen) {
        if (newly_enabled) {
          static_cast<void>(detach_windows_virtual_display(*api, win_dd, target_id));
        }
        return {.ok = false, .http_status = 400, .error = "unsupported_mode"};
      }
      const DeviceDisplayModeMap desired {{
        target_id,
        DisplayMode {
          Resolution {chosen->width, chosen->height},
          Rational {chosen->refresh_rate, 1},
        },
      }};
      if (!win_dd.setDisplayModes(desired)) {
        if (newly_enabled) {
          static_cast<void>(detach_windows_virtual_display(*api, win_dd, target_id));
        }
        return {.ok = false, .http_status = 400, .error = "mode_apply_failed"};
      }
      if (!DD_DATA.virtual_resolution_file.empty()) {
        store_virtual_resolution(DD_DATA.virtual_resolution_file, target_id, Resolution {chosen->width, chosen->height});
      }
    } else if (newly_enabled && !DD_DATA.virtual_resolution_file.empty()) {
      if (const auto preferred = load_virtual_resolution(DD_DATA.virtual_resolution_file, target_id)) {
        if (const auto chosen = select_virtual_display_mode(supported_modes, preferred->m_width, preferred->m_height, std::nullopt)) {
          if (!current_mode || *chosen != *current_mode) {
            const DeviceDisplayModeMap desired {{
              target_id,
              DisplayMode {
                Resolution {chosen->width, chosen->height},
                Rational {chosen->refresh_rate, 1},
              },
            }};
            if (!win_dd.setDisplayModes(desired)) {
              BOOST_LOG(warning) << "Saved virtual display resolution " << chosen->width << "x" << chosen->height
                                 << " could not be applied; keeping the Windows default mode.";
            }
          }
        }
      }
    }

    return {.ok = true, .http_status = 200, .error = {}};
#else
    return {.ok = false, .http_status = 400, .error = "unsupported"};
#endif
  }

  std::optional<virtual_display_apply_result_t> check_macos_virtual_display_mutation_guard(
    const std::optional<std::uint32_t> active_display_id,
    std::string_view configured_output,
    const bool stream_active,
    std::string_view active_capture_output,
    const bool display_claimed,
    const bool secondary_display_active
  ) {
    // Reject all mutations (disable, enable, or mode change) independently of active RTSP sessions
    // while display preparation / launch claim or a macOS secondary mirror session is active.
    if (display_claimed || secondary_display_active) {
      return virtual_display_apply_result_t {.ok = false, .http_status = 409, .error = "stream_active"};
    }

    if (stream_active && active_display_id && *active_display_id != 0) {
      const bool using_virtual = active_capture_output == std::to_string(*active_display_id) ||
                                 configured_output == "macos-virtual-sidelantern";
      if (using_virtual) {
        return virtual_display_apply_result_t {.ok = false, .http_status = 409, .error = "stream_active"};
      }
    }

    return std::nullopt;
  }

  virtual_display_apply_result_t set_macos_virtual_display(
    [[maybe_unused]] const virtual_display_request_t &request,
    [[maybe_unused]] std::string_view configured_output,
    [[maybe_unused]] const bool stream_active,
    [[maybe_unused]] std::string_view active_capture_output
  ) {
#ifdef __APPLE__
    // Fast-path reject before waiting on DD_DATA.mutex if stream preparation, claim, or secondary mode is active.
    if (stream_display_claimed() || platf::macos::secondary_display::is_active()) {
      return {.ok = false, .http_status = 409, .error = "stream_active"};
    }

    const bool mode_requested = request.width.has_value() || request.height.has_value() || request.refresh_rate.has_value();
    if (request.enabled && mode_requested && (!request.width || !request.height)) {
      return {.ok = false, .http_status = 400, .error = "Invalid virtual display mode"};
    }

    std::lock_guard lock {DD_DATA.mutex};
    const auto active_id = platf::macos::virtual_display::active_display_id();
    if (const auto blocked = check_macos_virtual_display_mutation_guard(
          active_id,
          configured_output,
          stream_active,
          active_capture_output,
          stream_display_claimed(),
          platf::macos::secondary_display::is_active()
        )) {
      return *blocked;
    }

    if (!request.enabled) {
      platf::macos::virtual_display::disable();
      return {.ok = true, .http_status = 200, .error = {}};
    }

    std::optional<platf::macos::virtual_display::mode_t> requested_mode;
    if (mode_requested) {
      requested_mode = platf::macos::virtual_display::mode_t {
        *request.width,
        *request.height,
        request.refresh_rate.value_or(platf::macos::virtual_display::DEFAULT_MODE.refresh_rate),
      };
    } else if (const auto existing = platf::macos::virtual_display::status().current_mode) {
      requested_mode = existing;
    }

    if (!platf::macos::virtual_display::enable(requested_mode)) {
      return {.ok = false, .http_status = 400, .error = "Failed to apply virtual display configuration"};
    }
    return {.ok = true, .http_status = 200, .error = {}};
#else
    return {.ok = false, .http_status = 400, .error = "unsupported"};
#endif
  }

  std::shared_ptr<platf::deinit_t> prepare_stream_display(
    stream_mode_e mode,
    const stream_display_t &target,
    std::optional<stream_request_mode_t> requested_mode
  ) {
    if (mode == stream_mode_e::primary) {
      flush_pending_revert();
    }
    if (target.device_id.empty() || explicit_capture_claimed.exchange(true)) {
      return {};
    }
    auto claim = std::make_shared<stream_display_claim_t>();
    claim->device_id = target.device_id;
    claim->stream_mode = mode;
    if (mode == stream_mode_e::primary) {
      return claim;
    }

    const bool sync_resolution = config::video.virtual_display_sync_resolution.load();
    std::lock_guard lock {DD_DATA.mutex};
#ifdef __APPLE__
    if (target.device_id == platf::macos::virtual_display::VIRTUAL_DISPLAY_ID) {
      if (mode != stream_mode_e::extend && mode != stream_mode_e::secondary) {
        return {};
      }
      if (mode == stream_mode_e::secondary) {
        // Ensure physical displays are awake before creating or mirroring onto the virtual display.
        (void) platf::macos::lock_screen::wake_display_and_wait();
      }
      claim->is_virtual = true;
      const auto client_mode = (sync_resolution && requested_mode) ?
                                 platf::macos::virtual_display::sanitize_requested_mode(requested_mode->width, requested_mode->height, requested_mode->fps) :
                                 std::nullopt;
      auto active_id = platf::macos::virtual_display::active_display_id();
      claim->virtual_display_was_active = active_id.has_value();
      if (!active_id) {
        std::optional<platf::macos::virtual_display::mode_t> preferred_mode;
        if (!DD_DATA.virtual_resolution_file.empty()) {
          if (const auto preferred = load_virtual_resolution(DD_DATA.virtual_resolution_file, target.device_id)) {
            preferred_mode = platf::macos::virtual_display::mode_t {
              preferred->m_width,
              preferred->m_height,
              platf::macos::virtual_display::DEFAULT_MODE.refresh_rate
            };
          }
        }
        const auto target_mode = platf::macos::virtual_display::resolve_extend_mode(
          (sync_resolution && requested_mode) ? requested_mode->width : 0,
          (sync_resolution && requested_mode) ? requested_mode->height : 0,
          (sync_resolution && requested_mode) ? requested_mode->fps : 0,
          preferred_mode
        );
        bool enabled = platf::macos::virtual_display::enable(target_mode);
        if (!enabled && preferred_mode && *preferred_mode != target_mode) {
          enabled = platf::macos::virtual_display::enable(*preferred_mode);
        }
        if (!enabled && target_mode != platf::macos::virtual_display::DEFAULT_MODE) {
          enabled = platf::macos::virtual_display::enable(platf::macos::virtual_display::DEFAULT_MODE);
        }
        if (!enabled) {
          return {};
        }
        active_id = platf::macos::virtual_display::active_display_id();
        if (!active_id) {
          return {};
        }
        if (DD_DATA.sm_instance) {
          const auto expected_name = std::to_string(*active_id);
          bool visible = false;
          for (int attempt = 0; attempt < 40; ++attempt) {
            const auto current_devices = DD_DATA.sm_instance->execute([](auto &settings_iface) {
              return settings_iface.enumAvailableDevices();
            });
            visible = std::ranges::any_of(current_devices, [&](const auto &device) {
              return device.m_info.has_value() && device.m_display_name == expected_name;
            });
            if (visible) {
              break;
            }
            std::this_thread::sleep_for(std::chrono::milliseconds {50});
          }
          if (!visible) {
            platf::macos::virtual_display::disable();
            return {};
          }
        }
        claim->destroy_macos_virtual_display = true;
      } else if (client_mode) {
        const auto previous_mode = platf::macos::virtual_display::status().current_mode;
        if (!previous_mode || *previous_mode != *client_mode) {
          if (platf::macos::virtual_display::enable(*client_mode)) {
            claim->restore_macos_virtual_display_mode = previous_mode;
          } else {
            BOOST_LOG(warning) << "Could not resize active macOS virtual display to client mode "
                               << client_mode->width << 'x' << client_mode->height << '@'
                               << client_mode->refresh_rate << "Hz; keeping existing mode.";
          }
        }
      }
      if (mode == stream_mode_e::secondary) {
        const auto rollback_macos_virtual = [&] {
          // Roll back under DD_DATA.mutex and clear claim flags so teardown finishes atomically before returning.
          if (claim->restore_macos_secondary_mirror) {
            claim->restore_macos_secondary_mirror = false;
            platf::macos::secondary_display::deactivate_and_restore();
          }
          if (claim->destroy_macos_virtual_display) {
            claim->destroy_macos_virtual_display = false;
            platf::macos::virtual_display::disable();
          } else if (claim->restore_macos_virtual_display_mode) {
            const auto restore_mode = *claim->restore_macos_virtual_display_mode;
            claim->restore_macos_virtual_display_mode.reset();
            (void) platf::macos::virtual_display::enable(restore_mode);
          }
        };
        if (!platf::macos::secondary_display::activate_secondary_mirror_and_dim(*active_id)) {
          BOOST_LOG(error) << "Failed to activate macOS secondary display mirror and dim for virtual display "
                           << *active_id << '.';
          rollback_macos_virtual();
          return {};
        }
        claim->restore_macos_secondary_mirror = true;
        const auto mirrored_id = platf::macos::virtual_display::active_display_id();
        const auto mirrored_status = platf::macos::virtual_display::status();
        bool capture_target_ok = mirrored_id.has_value() && *mirrored_id == *active_id && mirrored_status.enabled &&
                                 mirrored_status.current_mode.has_value() &&
                                 mirrored_status.current_mode->width > 0 && mirrored_status.current_mode->height > 0;
        if (capture_target_ok && DD_DATA.sm_instance) {
          const auto expected_name = std::to_string(*mirrored_id);
          const auto current_devices = DD_DATA.sm_instance->execute([](auto &settings_iface) {
            return settings_iface.enumAvailableDevices();
          });
          // While mirrored, CGDisplayCopyDisplayMode may return nullptr so libdisplaydevice omits m_info;
          // accept a matching display name once active status and pixel dimensions are verified above.
          capture_target_ok = std::ranges::any_of(current_devices, [&](const auto &device) {
            return device.m_display_name == expected_name;
          });
        }
        if (!capture_target_ok) {
          BOOST_LOG(error) << "macOS virtual display " << *active_id
                           << " failed post-mirror verification; rolling back.";
          rollback_macos_virtual();
          return {};
        }
      }
      if (!DD_DATA.virtual_resolution_file.empty() && !claim->restore_macos_virtual_display_mode.has_value()) {
        if (const auto current_mode = platf::macos::virtual_display::status().current_mode) {
          DD_DATA.virtual_resolution = virtual_resolution_observation_t {
            target.device_id,
            Resolution {current_mode->width, current_mode->height}
          };
          claim->remember_resolution = true;
        }
      }
      DD_DATA.active_stream_claim = claim;
      return claim;
    }
#endif
    if (!DD_DATA.sm_instance) {
      return {};
    }
    const auto applied = DD_DATA.sm_instance->execute([&](auto &settings_iface, auto &stop_token) {
      const auto before = settings_iface.enumAvailableDevices();
      StringSet check_virtual_targets;
      if (target.is_mttvdd) {
        check_virtual_targets.insert(target.device_id);
      }
#ifdef _WIN32
      if (mode == stream_mode_e::secondary) {
        const auto detected = enumerate_mttvdd_targets();
        check_virtual_targets.insert(detected.begin(), detected.end());
      }
#endif
      const bool has_existing_recovery = DD_DATA.secondary_recovery_state && DD_DATA.secondary_recovery_state->has_recovery();
      const auto current = select_stream_display(mode, before, target.device_id, check_virtual_targets, has_existing_recovery);
      if (!current.reason.empty()) {
        return false;
      }
      const bool virtual_resolution_enabled = target.is_mttvdd && !DD_DATA.virtual_resolution_file.empty();
      const auto requested_res = target.is_mttvdd ? normalized_requested_resolution(requested_mode) : std::nullopt;
      const auto requested_hdr = (target.is_mttvdd && requested_mode) ? requested_mode->enable_hdr : std::nullopt;
      const bool auto_match_virtual = sync_resolution && target.is_mttvdd && requested_res.has_value();
      claim->is_virtual = target.is_mttvdd;
      claim->virtual_display_was_active = target.is_mttvdd && !current.needs_activation;
      const auto track_resolution = [&](const EnumeratedDeviceList &devices, const std::optional<Resolution> &override_initial = std::nullopt) {
        if (virtual_resolution_enabled) {
          if (const auto resolution = override_initial.or_else([&] {
                return active_resolution(devices, target.device_id);
              })) {
            DD_DATA.virtual_resolution = virtual_resolution_observation_t {target.device_id, *resolution};
            claim->remember_resolution = true;
          }
        }
      };

      SingleDisplayConfiguration config;
      config.m_device_id = target.device_id;
      using enum SingleDisplayConfiguration::DevicePreparation;
      config.m_device_prep = mode == stream_mode_e::secondary ? EnsureOnlyDisplay : EnsureActive;

      const auto apply_stream_topology = [&](const std::optional<Resolution> &hint_res) {
        struct clear_hint_guard_t {
          const set_pending_single_display_mode_fn_t &setter;
          bool active {false};
          ~clear_hint_guard_t() {
            if (active && setter) {
              setter(std::nullopt);
            }
          }
        } clear_hint_guard {DD_DATA.set_pending_single_display_mode};

        if (mode == stream_mode_e::secondary && hint_res && DD_DATA.set_pending_single_display_mode) {
          DD_DATA.set_pending_single_display_mode(std::pair {target.device_id, *hint_res});
          clear_hint_guard.active = true;
        }
        return settings_iface.applySettings(config) == SettingsManagerInterface::ApplyResult::Ok;
      };

      if (mode == stream_mode_e::extend && !current.needs_activation) {
        const auto original_mode = active_mode(before, target.device_id);
        const EnumeratedDeviceList *mode_devices = &before;
        EnumeratedDeviceList post_hdr_devices;
        bool topology_reapplied = false;
        if (requested_hdr) {
          const auto previous_hdr = (DD_DATA.get_virtual_hdr_state ? DD_DATA.get_virtual_hdr_state(target.device_id) : std::nullopt).or_else([&] {
            return active_hdr_state(before, target.device_id);
          });
          if (apply_virtual_hdr_for_stream(target.device_id, *requested_hdr, previous_hdr, claim->restore_windows_virtual_display_hdr)) {
            post_hdr_devices = settings_iface.enumAvailableDevices();
            if (!is_stream_topology_prepared(mode, before, post_hdr_devices, target.device_id)) {
              BOOST_LOG(info) << "Stream display topology was reverted after virtual display HDR toggle; re-applying stream topology for "
                              << target.device_id << ".";
              stop_token.requestStop();
              DD_DATA.immediate_revert_active = false;
              DD_DATA.pending_virtual_restores_state->clear();
              claim->restore_layout = true;
              claim->restore_hdr_before_revert = true;
              if (!apply_stream_topology(std::nullopt)) {
                return false;
              }
              topology_reapplied = true;
              post_hdr_devices = settings_iface.enumAvailableDevices();
              if (!is_stream_topology_prepared(mode, before, post_hdr_devices, target.device_id)) {
                return false;
              }
            }
            mode_devices = &post_hdr_devices;
          }
        }
        if (auto_match_virtual) {
          std::optional<virtual_display_mode_t> live_current;
          const auto chosen = resolve_requested_virtual_mode(target.device_id, *requested_mode, live_current);
          const auto current_mode = live_current.or_else([&] {
            return active_mode(*mode_devices, target.device_id);
          });
          const auto restore_mode = topology_reapplied && original_mode ? original_mode : current_mode;
          if (chosen && (!current_mode || !virtual_display_modes_match(*chosen, *current_mode))) {
            const Resolution target_res {chosen->width, chosen->height};
            const auto target_fps = chosen->refresh_rate > 1 ? std::optional {chosen->refresh_rate} : std::nullopt;
            if (apply_direct_virtual_mode(settings_iface, config, target.device_id, target_res, target_fps)) {
              if (restore_mode) {
                claim->restore_windows_virtual_display_mode = make_windows_restore(target.device_id, *restore_mode);
              }
            } else {
              BOOST_LOG(warning) << "Could not resize active virtual display to " << target_res.m_width << "x" << target_res.m_height
                                 << (target_fps ? std::format("@{}Hz", *target_fps) : std::string {})
                                 << "; keeping existing mode.";
            }
          }
        } else {
          track_resolution(*mode_devices);
        }
        return true;
      }

      stop_token.requestStop();
      DD_DATA.immediate_revert_active = false;
      DD_DATA.pending_virtual_restores_state->clear();
      claim->restore_layout = true;

      if (mode == stream_mode_e::secondary && current.already_sole) {
        // Never overwrite an existing recovery snapshot with [[V]]; if none exists on disk yet,
        // synthesize one from inactive non-virtual display(s) so exiting restores the physical monitor.
        if (DD_DATA.secondary_recovery_state && !DD_DATA.secondary_recovery_state->has_recovery()) {
          if (auto synthesized = synthesize_secondary_recovery(before, target.device_id, check_virtual_targets)) {
            BOOST_LOG(info) << "Synthesized secondary display recovery snapshot for already-sole virtual display "
                            << target.device_id << " -> primary " << synthesized->original_primary_device_id << '.';
            DD_DATA.secondary_recovery_state->store(std::move(*synthesized));
          }
        }
        const auto original_mode = active_mode(before, target.device_id);
        const EnumeratedDeviceList *mode_devices = &before;
        EnumeratedDeviceList post_hdr_devices;
        bool topology_reapplied = false;
        if (requested_hdr) {
          const auto previous_hdr = (DD_DATA.get_virtual_hdr_state ? DD_DATA.get_virtual_hdr_state(target.device_id) : std::nullopt).or_else([&] {
            return active_hdr_state(before, target.device_id);
          });
          const bool hdr_toggled = apply_virtual_hdr_for_stream(target.device_id, *requested_hdr, previous_hdr, claim->restore_windows_virtual_display_hdr);
          if (claim->restore_windows_virtual_display_hdr.has_value() && DD_DATA.secondary_recovery_state) {
            if (const auto recovery = DD_DATA.secondary_recovery_state->get()) {
              const bool virtual_in_recovery = std::ranges::any_of(recovery->original_topology, [&](const auto &group) {
                return std::ranges::find(group, target.device_id) != group.end();
              });
              claim->restore_hdr_before_revert = !virtual_in_recovery;
            }
          }
          if (hdr_toggled) {
            post_hdr_devices = settings_iface.enumAvailableDevices();
            if (!is_stream_topology_prepared(mode, before, post_hdr_devices, target.device_id)) {
              BOOST_LOG(info) << "Stream display topology was reverted after virtual display HDR toggle; re-applying stream topology for "
                              << target.device_id << ".";
              std::optional<Resolution> recovery_hint;
              if (auto_match_virtual) {
                std::optional<virtual_display_mode_t> pre_live_current;
                const auto pre_chosen = resolve_requested_virtual_mode(target.device_id, *requested_mode, pre_live_current);
                recovery_hint = pre_chosen ? std::optional {Resolution {pre_chosen->width, pre_chosen->height}} : requested_res;
              }
              if (!apply_stream_topology(recovery_hint)) {
                return false;
              }
              topology_reapplied = true;
              post_hdr_devices = settings_iface.enumAvailableDevices();
              if (!is_stream_topology_prepared(mode, before, post_hdr_devices, target.device_id)) {
                return false;
              }
            }
            mode_devices = &post_hdr_devices;
          }
        }
        if (auto_match_virtual) {
          std::optional<virtual_display_mode_t> live_current;
          const auto chosen = resolve_requested_virtual_mode(target.device_id, *requested_mode, live_current);
          const auto current_mode = live_current.or_else([&] {
            return active_mode(*mode_devices, target.device_id);
          });
          const auto restore_mode = topology_reapplied && original_mode ? original_mode : current_mode;
          if (chosen && (!current_mode || !virtual_display_modes_match(*chosen, *current_mode))) {
            const Resolution target_res {chosen->width, chosen->height};
            const auto target_fps = chosen->refresh_rate > 1 ? std::optional {chosen->refresh_rate} : std::nullopt;
            if (apply_direct_virtual_mode(settings_iface, config, target.device_id, target_res, target_fps) && restore_mode) {
              claim->restore_windows_virtual_display_mode = make_windows_restore(target.device_id, *restore_mode);
            }
          }
        }
        return true;
      }

      bool created_recovery_snapshot = false;
      std::string saved_original_primary_id;
      if (mode == stream_mode_e::secondary && DD_DATA.secondary_recovery_state && !DD_DATA.secondary_recovery_state->has_recovery()) {
        const auto primary_it = std::ranges::find_if(before, [](const auto &device) {
          return device.m_info && !device.m_device_id.empty() && device.m_info->m_primary;
        });
        if (primary_it != before.end()) {
          topology_groups_t original_topology;
          if (DD_DATA.get_current_topology) {
            original_topology = DD_DATA.get_current_topology();
          }
          if (original_topology.empty()) {
            original_topology = build_topology_from_devices(before);
          }
          if (!original_topology.empty()) {
            saved_original_primary_id = primary_it->m_device_id;
            DD_DATA.secondary_recovery_state->store(secondary_display_recovery_t {
              .original_topology = std::move(original_topology),
              .original_primary_device_id = saved_original_primary_id,
              .virtual_device_id = target.device_id,
            });
            created_recovery_snapshot = true;
          }
        }
      }

      std::optional<HdrState> previous_hdr;
      if (requested_hdr && !current.needs_activation) {
        previous_hdr = (DD_DATA.get_virtual_hdr_state ? DD_DATA.get_virtual_hdr_state(target.device_id) : std::nullopt).or_else([&] {
          return active_hdr_state(before, target.device_id);
        });
      }

      std::optional<virtual_display_mode_t> previous_active_mode;
      std::optional<Resolution> hint_resolution;
      std::optional<Resolution> saved_preferred;
      if (auto_match_virtual) {
        if (!current.needs_activation) {
          std::optional<virtual_display_mode_t> pre_live_current;
          const auto pre_chosen = resolve_requested_virtual_mode(target.device_id, *requested_mode, pre_live_current);
          previous_active_mode = pre_live_current.or_else([&] {
            return active_mode(before, target.device_id);
          });
          if (pre_chosen) {
            hint_resolution = Resolution {pre_chosen->width, pre_chosen->height};
          } else {
            hint_resolution = requested_res;
          }
        } else {
          hint_resolution = requested_res;
          if (virtual_resolution_enabled) {
            saved_preferred = load_virtual_resolution(DD_DATA.virtual_resolution_file, target.device_id);
          }
        }
      } else if (virtual_resolution_enabled) {
        saved_preferred = active_resolution(before, target.device_id);
        if (!saved_preferred) {
          saved_preferred = load_virtual_resolution(DD_DATA.virtual_resolution_file, target.device_id);
        }
        hint_resolution = saved_preferred;
      }

      const auto cleanup_recovery_if_primary_active = [&] {
        if (created_recovery_snapshot && DD_DATA.secondary_recovery_state &&
            is_device_active_and_primary(settings_iface.enumAvailableDevices(), saved_original_primary_id)) {
          DD_DATA.secondary_recovery_state->clear();
        }
      };

      if (!apply_stream_topology(hint_resolution)) {
        cleanup_recovery_if_primary_active();
        return false;
      }

      auto devices = settings_iface.enumAvailableDevices();
      if (requested_hdr) {
        const auto post_previous_hdr = previous_hdr.or_else([&] {
          return active_hdr_state(devices, target.device_id);
        });
        const bool hdr_toggled = apply_virtual_hdr_for_stream(target.device_id, *requested_hdr, post_previous_hdr, claim->restore_windows_virtual_display_hdr);
        claim->restore_hdr_before_revert = current.needs_activation && claim->restore_windows_virtual_display_hdr.has_value();
        if (hdr_toggled) {
          devices = settings_iface.enumAvailableDevices();
          if (!is_stream_topology_prepared(mode, before, devices, target.device_id)) {
            BOOST_LOG(info) << "Stream display topology was reverted after virtual display HDR toggle; re-applying stream topology for "
                            << target.device_id << ".";
            if (!apply_stream_topology(hint_resolution)) {
              cleanup_recovery_if_primary_active();
              return false;
            }
            devices = settings_iface.enumAvailableDevices();
          }
        }
      }

      std::optional<Resolution> applied_resolution;
      if (auto_match_virtual) {
        std::optional<virtual_display_mode_t> live_current;
        const auto chosen = resolve_requested_virtual_mode(target.device_id, *requested_mode, live_current);
        const auto post_mode = live_current.or_else([&] {
          return active_mode(devices, target.device_id);
        });
        if (chosen) {
          const Resolution target_res {chosen->width, chosen->height};
          const auto target_fps = chosen->refresh_rate > 1 ? std::optional {chosen->refresh_rate} : std::nullopt;
          if (!post_mode || !virtual_display_modes_match(*chosen, *post_mode)) {
            if (apply_direct_virtual_mode(settings_iface, config, target.device_id, target_res, target_fps)) {
              applied_resolution = target_res;
            } else {
              BOOST_LOG(warning) << "Virtual desktop mode " << target_res.m_width << "x" << target_res.m_height
                                 << (target_fps ? std::format("@{}Hz", *target_fps) : std::string {})
                                 << " is unavailable. Continuing with the Windows-selected mode.";
            }
            devices = settings_iface.enumAvailableDevices();
          } else {
            applied_resolution = target_res;
          }
        } else if (current.needs_activation && saved_preferred && saved_preferred != active_resolution(devices, target.device_id)) {
          if (apply_direct_virtual_mode(settings_iface, config, target.device_id, *saved_preferred, std::nullopt)) {
            applied_resolution = saved_preferred;
          } else {
            BOOST_LOG(warning) << "Virtual desktop resolution is unavailable. Continuing with the Windows-selected mode.";
          }
          devices = settings_iface.enumAvailableDevices();
        }
        if (!current.needs_activation && previous_active_mode) {
          claim->restore_windows_virtual_display_mode = make_windows_restore(target.device_id, *previous_active_mode);
        }
      } else if (saved_preferred && saved_preferred != active_resolution(devices, target.device_id)) {
        // Apply the virtual display's desktop resolution directly so SettingsManager does not record
        // Windows' fallback mode (e.g. 1366x768) as an original mode to revert to when the stream ends.
        if (apply_direct_virtual_mode(settings_iface, config, target.device_id, *saved_preferred, std::nullopt)) {
          applied_resolution = saved_preferred;
        } else {
          BOOST_LOG(warning) << "Virtual desktop resolution is unavailable. Continuing with the Windows-selected mode.";
        }
        devices = settings_iface.enumAvailableDevices();
      }
      if (!is_stream_topology_prepared(mode, before, devices, target.device_id)) {
        return false;
      }
      // Do not overwrite virtual_display_resolutions.json when auto-adapting an already-active MttVDD.
      if (!(auto_match_virtual && !current.needs_activation)) {
        track_resolution(devices, applied_resolution);
      }
      return true;
    });
    if (!applied) {
      return {};
    }
    DD_DATA.active_stream_claim = claim;
    return claim;
  }

  bool sync_active_virtual_display_mode(const int width, const int height, const int fps) {
    if (!config::video.virtual_display_sync_resolution.load() || width <= 0 || height <= 0) {
      return false;
    }

    // Hold the promoted claim outside the mutex scope so destruction never re-enters DD_DATA.mutex while held.
    std::shared_ptr<stream_display_claim_t> claim;
    std::lock_guard lock {DD_DATA.mutex};
    claim = DD_DATA.active_stream_claim.lock();
    if (!claim || !claim->is_virtual || claim->device_id.empty()) {
      return false;
    }

#ifdef __APPLE__
    if (claim->device_id == platf::macos::virtual_display::VIRTUAL_DISPLAY_ID) {
      if (!platf::macos::virtual_display::active_display_id()) {
        return false;
      }
      const auto client_mode = platf::macos::virtual_display::sanitize_requested_mode(width, height, fps);
      if (!client_mode) {
        BOOST_LOG(warning) << "Skipping mid-stream macOS virtual display sync for invalid mode "
                           << width << 'x' << height << '@' << fps << "Hz.";
        return false;
      }
      const auto previous_mode = platf::macos::virtual_display::status().current_mode;
      if (previous_mode && *previous_mode == *client_mode) {
        return true;
      }
      if (!platf::macos::virtual_display::update_mode(*client_mode)) {
        BOOST_LOG(warning) << "Could not sync active macOS virtual display to "
                           << client_mode->width << 'x' << client_mode->height << '@'
                           << client_mode->refresh_rate << "Hz; keeping existing mode.";
        return false;
      }
      if (!claim->destroy_macos_virtual_display && !claim->restore_macos_virtual_display_mode && previous_mode) {
        claim->restore_macos_virtual_display_mode = previous_mode;
      }
      if (DD_DATA.virtual_resolution && DD_DATA.virtual_resolution->device_id == claim->device_id) {
        DD_DATA.virtual_resolution->initial = Resolution {client_mode->width, client_mode->height};
      }
      if (claim->stream_mode == stream_mode_e::secondary) {
        platf::macos::secondary_display::reapply_dim_if_active();
      }
      BOOST_LOG(info) << "Synced active macOS virtual display to "
                      << client_mode->width << 'x' << client_mode->height << '@'
                      << client_mode->refresh_rate << "Hz.";
      return true;
    }
#endif

    if (!DD_DATA.sm_instance) {
      return false;
    }
    const stream_request_mode_t req_mode {
      .width = width,
      .height = height,
      .fps = fps,
      .enable_hdr = std::nullopt,
    };
    return DD_DATA.sm_instance->execute([&](auto &settings_iface) {
      std::optional<virtual_display_mode_t> live_current;
      const auto chosen = resolve_requested_virtual_mode(claim->device_id, req_mode, live_current);
      if (!chosen) {
        BOOST_LOG(warning) << "Could not resolve a matching virtual display mode for mid-stream sync "
                           << width << 'x' << height << '@' << fps << "Hz; keeping existing mode.";
        return false;
      }
      const auto previous_mode = live_current.or_else([&] {
        return active_mode(settings_iface.enumAvailableDevices(), claim->device_id);
      });
      if (previous_mode && virtual_display_modes_match(*chosen, *previous_mode)) {
        return true;
      }

      SingleDisplayConfiguration config;
      config.m_device_id = claim->device_id;
      using enum SingleDisplayConfiguration::DevicePreparation;
      config.m_device_prep = claim->stream_mode == stream_mode_e::secondary ? EnsureOnlyDisplay : EnsureActive;
      const Resolution target_res {chosen->width, chosen->height};
      const auto target_fps = chosen->refresh_rate > 1 ? std::optional {chosen->refresh_rate} : std::nullopt;
      if (!apply_direct_virtual_mode(settings_iface, config, claim->device_id, target_res, target_fps)) {
        BOOST_LOG(warning) << "Could not sync active virtual display to "
                           << target_res.m_width << 'x' << target_res.m_height
                           << (target_fps ? std::format("@{}Hz", *target_fps) : std::string {})
                           << "; keeping existing mode.";
        return false;
      }
      if (claim->virtual_display_was_active && !claim->restore_windows_virtual_display_mode && previous_mode) {
        claim->restore_windows_virtual_display_mode = make_windows_restore(claim->device_id, *previous_mode);
      }
      if (DD_DATA.virtual_resolution && DD_DATA.virtual_resolution->device_id == claim->device_id) {
        DD_DATA.virtual_resolution->initial = target_res;
      }
      BOOST_LOG(info) << "Synced active virtual display to "
                      << target_res.m_width << 'x' << target_res.m_height
                      << (target_fps ? std::format("@{}Hz", *target_fps) : std::string {}) << '.';
      return true;
    });
  }

  std::variant<failed_to_parse_tag_t, configuration_disabled_tag_t, SingleDisplayConfiguration> parse_configuration(const config::video_t &video_config, const rtsp_stream::launch_session_t &session) {
    const auto device_prep {parse_device_prep_option(video_config)};
    if (!device_prep) {
      return configuration_disabled_tag_t {};
    }

    SingleDisplayConfiguration config;
    config.m_device_id = video_config.output_name;
    config.m_device_prep = *device_prep;

    const auto hdr_state {parse_hdr_option(video_config, session)};
#ifdef __APPLE__
    if (hdr_state) {
      BOOST_LOG(info) << "Ignoring HDR display device request on macOS because macOS HDR changes are not supported by libdisplaydevice.";
    }
#else
    config.m_hdr_state = hdr_state;
#endif

#ifdef __APPLE__
    if (config.m_device_prep != SingleDisplayConfiguration::DevicePreparation::VerifyOnly) {
      BOOST_LOG(warning) << "macOS libdisplaydevice currently supports only VerifyOnly display preparation. The requested preparation mode will fail.";
    }
#endif

    if (!parse_resolution_option(video_config, session, config)) {
      // Error already logged
      return failed_to_parse_tag_t {};
    }

    if (!parse_refresh_rate_option(video_config, session, config)) {
      // Error already logged
      return failed_to_parse_tag_t {};
    }

    if (!remap_display_mode_if_needed(video_config, session, config)) {
      // Error already logged
      return failed_to_parse_tag_t {};
    }

    return config;
  }

#ifdef SUNSHINE_TESTS
  namespace {
    /**
     * @brief In-memory persistence used by revert tests.
     */
    class memory_settings_persistence_t: public SettingsPersistenceInterface {
    public:
      /**
       * @copydoc SettingsPersistenceInterface::store
       */
      [[nodiscard]] bool store(const std::vector<std::uint8_t> &data) override {
        stored = data;
        return true;
      }

      /**
       * @copydoc SettingsPersistenceInterface::load
       */
      [[nodiscard]] std::optional<std::vector<std::uint8_t>> load() const override {
        return stored;
      }

      /**
       * @copydoc SettingsPersistenceInterface::clear
       */
      [[nodiscard]] bool clear() override {
        stored.clear();
        return true;
      }

    private:
      std::vector<std::uint8_t> stored;  ///< Last stored record, or empty after a clear.
    };
  }  // namespace

  std::shared_ptr<SettingsPersistenceInterface> test_make_watched_persistence() {
    return std::make_shared<watched_settings_persistence_t>(std::make_shared<memory_settings_persistence_t>());
  }

  void test_install_settings_manager(
    std::unique_ptr<SettingsManagerInterface> manager,
    const std::shared_ptr<SettingsPersistenceInterface> &persistence,
    const std::filesystem::path &resolution_file,
    std::function<bool(const std::string &, const Resolution &)> apply_virtual_resolution
  ) {
    std::lock_guard lock {DD_DATA.mutex};
    DD_DATA.sm_instance.reset();
    DD_DATA.persistence_watch = std::dynamic_pointer_cast<watched_settings_persistence_t>(persistence);
    DD_DATA.virtual_resolution_file = resolution_file;
    DD_DATA.apply_virtual_resolution = std::move(apply_virtual_resolution);
    DD_DATA.apply_virtual_mode = {};
    DD_DATA.enumerate_virtual_modes = {};
    DD_DATA.set_pending_single_display_mode = {};
    DD_DATA.get_virtual_hdr_state = {};
    DD_DATA.set_virtual_hdr_state = {};
    DD_DATA.get_current_topology = {};
    DD_DATA.try_restore_supplied_topology = {};
    DD_DATA.set_as_primary = {};
    DD_DATA.set_reverting_topology = {};
    DD_DATA.immediate_revert_active = false;
    if (!manager || !DD_DATA.persistence_watch) {
      return;
    }

    DD_DATA.sm_instance = std::make_unique<RetryScheduler<SettingsManagerInterface>>(std::move(manager));
  }

  void test_set_virtual_display_hooks(
    std::function<std::vector<virtual_display_mode_t>(const std::string &, std::optional<virtual_display_mode_t> &)> enumerate_virtual_modes,
    std::function<bool(const std::string &, const Resolution &, std::optional<unsigned int>)> apply_virtual_mode,
    std::function<void(std::optional<std::pair<std::string, Resolution>>)> set_pending_single_display_mode
  ) {
    std::lock_guard lock {DD_DATA.mutex};
    DD_DATA.enumerate_virtual_modes = std::move(enumerate_virtual_modes);
    DD_DATA.apply_virtual_mode = std::move(apply_virtual_mode);
    DD_DATA.set_pending_single_display_mode = std::move(set_pending_single_display_mode);
  }

  void test_set_virtual_display_hdr_hooks(
    std::function<std::optional<HdrState>(const std::string &)> get_virtual_hdr_state,
    std::function<bool(const std::string &, HdrState)> set_virtual_hdr_state
  ) {
    std::lock_guard lock {DD_DATA.mutex};
    DD_DATA.get_virtual_hdr_state = std::move(get_virtual_hdr_state);
    DD_DATA.set_virtual_hdr_state = std::move(set_virtual_hdr_state);
  }

  void test_set_revert_hooks(
    std::function<bool(const std::vector<std::vector<std::string>> &)> try_restore_supplied_topology,
    std::function<bool(const std::string &)> set_as_primary
  ) {
    std::lock_guard lock {DD_DATA.mutex};
    DD_DATA.try_restore_supplied_topology = std::move(try_restore_supplied_topology);
    DD_DATA.set_as_primary = std::move(set_as_primary);
  }

  void test_set_secondary_recovery_file(const std::filesystem::path &recovery_file) {
    std::lock_guard lock {DD_DATA.mutex};
    DD_DATA.secondary_recovery_state->set_file(recovery_file, true);
  }

  bool test_has_secondary_recovery() {
    return has_secondary_recovery();
  }

  void test_set_retry_interval(const std::chrono::milliseconds interval) {
    std::lock_guard lock {DD_DATA.mutex};
    DD_DATA.test_retry_interval = interval;
  }

  void test_set_config_revert_delay(const std::chrono::milliseconds delay) {
    std::lock_guard lock {DD_DATA.mutex};
    DD_DATA.config_revert_delay = delay;
  }

  bool test_revert_retry_is_scheduled() {
    std::lock_guard lock {DD_DATA.mutex};
    return is_sm_scheduled_unlocked();
  }

  void test_reset_display_device() {
    std::lock_guard lock {DD_DATA.mutex};
    if (DD_DATA.sm_instance) {
      DD_DATA.sm_instance->stop();
    }
    DD_DATA.sm_instance.reset();
    DD_DATA.persistence_watch.reset();
    DD_DATA.secondary_recovery_state->set_file({}, false);
    DD_DATA.pending_virtual_restores_state->clear();
    DD_DATA.active_stream_claim.reset();
    DD_DATA.immediate_revert_active = false;
    DD_DATA.config_revert_delay = std::chrono::milliseconds {0};
    DD_DATA.virtual_resolution_file.clear();
    DD_DATA.virtual_resolution.reset();
    DD_DATA.apply_virtual_resolution = {};
    DD_DATA.apply_virtual_mode = {};
    DD_DATA.enumerate_virtual_modes = {};
    DD_DATA.set_pending_single_display_mode = {};
    DD_DATA.get_virtual_hdr_state = {};
    DD_DATA.set_virtual_hdr_state = {};
    DD_DATA.get_current_topology = {};
    DD_DATA.try_restore_supplied_topology = {};
    DD_DATA.set_as_primary = {};
    DD_DATA.set_reverting_topology = {};
    DD_DATA.test_retry_interval.reset();
  }
#endif
}  // namespace display_device
