/**
 * @file src/platform/macos/secondary_display_helpers.h
 * @brief Pure cross-platform helpers for macOS secondary-display recovery and dimming policies.
 */
#pragma once

// standard includes
#include <algorithm>
#include <cmath>
#include <cstdint>
#include <filesystem>
#include <fstream>
#include <optional>
#include <ranges>
#include <sstream>
#include <string>
#include <string_view>
#include <unordered_set>
#include <vector>

// lib includes
#include <nlohmann/json.hpp>

namespace platf::macos::secondary_display {
  /** @brief Current JSON schema version for macOS secondary-display recovery snapshots. */
  inline constexpr std::uint32_t RECOVERY_SCHEMA_VERSION = 1;

  /** @brief Brightness threshold below which a display is considered still dimmed by SideLantern. */
  inline constexpr float DIM_RESTORE_THRESHOLD = 0.05f;

  /** @brief Snapshot of a physical macOS display touched by a secondary-mode session. */
  struct recovery_display_entry_t {
    std::uint32_t display_id {0};  ///< CoreGraphics display identifier of the physical display.
    bool is_builtin {false};  ///< True when CoreGraphics reports the panel as built-in.
    std::optional<float> original_brightness;  ///< Pre-session hardware backlight brightness (0.0..1.0), if readable.
    std::uint32_t original_mirror_of {0};  ///< Pre-session mirror master ID, or zero if unmirrored.

    /** @brief Compare two recovery entries for equality. */
    bool operator==(const recovery_display_entry_t &) const = default;
  };

  /** @brief Persisted state written atomically before mirroring and dimming physical displays. */
  struct recovery_state_t {
    std::uint32_t schema_version {RECOVERY_SCHEMA_VERSION};  ///< Recovery file format version.
    std::uint32_t virtual_display_id {0};  ///< CoreGraphics ID of the mirror-master virtual display.
    std::vector<recovery_display_entry_t> displays;  ///< Physical displays modified during the session.

    /** @brief Compare two recovery states for equality. */
    bool operator==(const recovery_state_t &) const = default;
  };

  /** @brief Live metadata gathered for an online CoreGraphics display. */
  struct online_display_info_t {
    std::uint32_t display_id {0};  ///< CoreGraphics display identifier.
    bool is_builtin {false};  ///< True when CoreGraphics reports the display as built-in.
    std::uint32_t mirror_of {0};  ///< Current mirror master ID, or zero if unmirrored.
    std::optional<float> brightness;  ///< Current DisplayServices brightness (0.0..1.0), if supported.
  };

  /**
   * @brief Filter online displays down to unique physical displays eligible for mirroring/dimming.
   *
   * Excludes zero IDs and the SideLantern virtual display itself. Pre-existing mirror targets
   * pointing to the virtual display or to the display itself are normalized to zero so restoration
   * never mirrors back onto a destroyed virtual display.
   *
   * @param online_displays Snapshot of currently online displays.
   * @param virtual_display_id CoreGraphics ID of the SideLantern virtual display.
   * @return Deduplicated physical display entries in input order.
   */
  [[nodiscard]] inline std::vector<recovery_display_entry_t> select_physical_displays(
    const std::vector<online_display_info_t> &online_displays,
    std::uint32_t virtual_display_id
  ) {
    std::vector<recovery_display_entry_t> result;
    std::unordered_set<std::uint32_t> seen;
    result.reserve(online_displays.size());

    for (const auto &info : online_displays) {
      if (info.display_id == 0 || info.display_id == virtual_display_id || !seen.insert(info.display_id).second) {
        continue;
      }

      std::optional<float> clamped_brightness;
      if (info.brightness && std::isfinite(*info.brightness)) {
        clamped_brightness = std::clamp(*info.brightness, 0.0f, 1.0f);
      }

      std::uint32_t safe_mirror_of = info.mirror_of;
      if (safe_mirror_of == virtual_display_id || safe_mirror_of == info.display_id) {
        safe_mirror_of = 0;
      }

      result.push_back(recovery_display_entry_t {
        .display_id = info.display_id,
        .is_builtin = info.is_builtin,
        .original_brightness = clamped_brightness,
        .original_mirror_of = safe_mirror_of,
      });
    }

    return result;
  }

  /**
   * @brief Report whether a physical display supports DisplayServices dimming.
   *
   * Third-party external monitors without readable DisplayServices brightness are skipped so
   * software gamma blackout is never applied over the mirrored virtual framebuffer.
   *
   * @param entry Physical display snapshot entry.
   * @return True when hardware backlight dimming should be applied.
   */
  [[nodiscard]] inline bool should_dim_display(const recovery_display_entry_t &entry) {
    return entry.original_brightness.has_value() && std::isfinite(*entry.original_brightness);
  }

  /**
   * @brief Decide what brightness value to restore for a physical display during teardown or crash recovery.
   *
   * Respects manual user brightness adjustments made mid-stream: only restores `original_brightness`
   * when it was at least `DIM_RESTORE_THRESHOLD` and the display is still dimmed below that threshold.
   *
   * @param entry Recorded pre-session display entry.
   * @param current_brightness Current brightness read from DisplayServices, if available.
   * @return Clamped brightness value to apply, or `std::nullopt` if no write should occur.
   */
  [[nodiscard]] inline std::optional<float> resolve_brightness_to_restore(
    const recovery_display_entry_t &entry,
    std::optional<float> current_brightness
  ) {
    if (!entry.original_brightness || !std::isfinite(*entry.original_brightness)) {
      return std::nullopt;
    }
    const float original = std::clamp(*entry.original_brightness, 0.0f, 1.0f);
    if (original < DIM_RESTORE_THRESHOLD) {
      return std::nullopt;
    }
    if (!current_brightness || !std::isfinite(*current_brightness)) {
      return std::nullopt;
    }
    if (*current_brightness >= DIM_RESTORE_THRESHOLD) {
      return std::nullopt;
    }
    return original;
  }

  /**
   * @brief Decide what mirror master ID to restore for a physical display.
   *
   * During normal teardown, restores only displays that are still mirroring `session_virtual_id`.
   * During crash recovery, also unmirrors displays pointing to a missing/offline master.
   * Pre-existing mirror masters are only restored if they are currently online and distinct from
   * both the display itself and `session_virtual_id`.
   *
   * @param entry Recorded pre-session display entry.
   * @param current_mirror_of Display's current `CGDisplayMirrorsDisplay` value.
   * @param session_virtual_id Virtual display ID recorded for the session.
   * @param online_display_ids Currently online CoreGraphics display IDs.
   * @param is_crash_recovery True when executing startup recovery after an unclean exit.
   * @return Target mirror master ID (`0` to unmirror), or `std::nullopt` to leave unchanged.
   */
  [[nodiscard]] inline std::optional<std::uint32_t> resolve_mirror_target_to_restore(
    const recovery_display_entry_t &entry,
    std::uint32_t current_mirror_of,
    std::uint32_t session_virtual_id,
    const std::vector<std::uint32_t> &online_display_ids,
    bool is_crash_recovery = false
  ) {
    const auto is_online = [&](std::uint32_t id) {
      return id != 0 && std::ranges::find(online_display_ids, id) != online_display_ids.end();
    };

    const bool mirroring_session_virtual = session_virtual_id != 0 && current_mirror_of == session_virtual_id;
    const bool mirroring_missing_display = is_crash_recovery && current_mirror_of != 0 && !is_online(current_mirror_of);

    if (!mirroring_session_virtual && !mirroring_missing_display) {
      return std::nullopt;
    }

    const std::uint32_t desired = entry.original_mirror_of;
    const std::uint32_t safe_target = (desired != 0 &&
                                       desired != entry.display_id &&
                                       desired != session_virtual_id &&
                                       is_online(desired)) ?
                                        desired :
                                        0U;
    if (safe_target == current_mirror_of) {
      return std::nullopt;
    }
    return safe_target;
  }

  /**
   * @brief Serialize a recovery snapshot to pretty-printed JSON.
   *
   * @param state Recovery state to serialize.
   * @return JSON document string ending in a newline.
   */
  [[nodiscard]] inline std::string serialize_recovery_state(const recovery_state_t &state) {
    nlohmann::json displays_json = nlohmann::json::array();
    for (const auto &entry : state.displays) {
      nlohmann::json item {
        {"display_id", entry.display_id},
        {"is_builtin", entry.is_builtin},
        {"original_mirror_of", entry.original_mirror_of},
      };
      if (entry.original_brightness && std::isfinite(*entry.original_brightness)) {
        item["original_brightness"] = std::clamp(*entry.original_brightness, 0.0f, 1.0f);
      } else {
        item["original_brightness"] = nullptr;
      }
      displays_json.push_back(std::move(item));
    }

    const nlohmann::json doc {
      {"schema_version", state.schema_version},
      {"virtual_display_id", state.virtual_display_id},
      {"displays", std::move(displays_json)},
    };
    return doc.dump(2) + '\n';
  }

  /**
   * @brief Parse and validate a recovery snapshot JSON document.
   *
   * @param content Raw JSON string to parse.
   * @return Validated recovery state, or `std::nullopt` if malformed or unsupported schema.
   */
  [[nodiscard]] inline std::optional<recovery_state_t> parse_recovery_state(std::string_view content) {
    const auto doc = nlohmann::json::parse(content, nullptr, false);
    if (!doc.is_object()) {
      return std::nullopt;
    }

    const auto schema_it = doc.find("schema_version");
    const auto virtual_it = doc.find("virtual_display_id");
    const auto displays_it = doc.find("displays");
    if (schema_it == doc.end() || !schema_it->is_number_unsigned() || virtual_it == doc.end() || !virtual_it->is_number_unsigned() || displays_it == doc.end() || !displays_it->is_array()) {
      return std::nullopt;
    }

    const auto schema_version = schema_it->get<std::uint64_t>();
    if (schema_version != RECOVERY_SCHEMA_VERSION) {
      return std::nullopt;
    }

    const auto virtual_id_raw = virtual_it->get<std::uint64_t>();
    if (virtual_id_raw > UINT32_MAX) {
      return std::nullopt;
    }

    recovery_state_t state {
      .schema_version = static_cast<std::uint32_t>(schema_version),
      .virtual_display_id = static_cast<std::uint32_t>(virtual_id_raw),
    };
    state.displays.reserve(displays_it->size());

    for (const auto &item : *displays_it) {
      if (!item.is_object()) {
        return std::nullopt;
      }
      const auto id_it = item.find("display_id");
      const auto builtin_it = item.find("is_builtin");
      const auto brightness_it = item.find("original_brightness");
      const auto mirror_it = item.find("original_mirror_of");

      if (id_it == item.end() || !id_it->is_number_unsigned()) {
        return std::nullopt;
      }
      const auto display_id_raw = id_it->get<std::uint64_t>();
      if (display_id_raw == 0 || display_id_raw > UINT32_MAX) {
        return std::nullopt;
      }

      if (builtin_it == item.end() || !builtin_it->is_boolean()) {
        return std::nullopt;
      }

      std::uint32_t original_mirror_of = 0;
      if (mirror_it != item.end()) {
        if (!mirror_it->is_number_unsigned()) {
          return std::nullopt;
        }
        const auto mirror_raw = mirror_it->get<std::uint64_t>();
        if (mirror_raw > UINT32_MAX) {
          return std::nullopt;
        }
        original_mirror_of = static_cast<std::uint32_t>(mirror_raw);
      }

      std::optional<float> original_brightness;
      if (brightness_it != item.end() && !brightness_it->is_null()) {
        if (!brightness_it->is_number()) {
          return std::nullopt;
        }
        const double value = brightness_it->get<double>();
        if (!std::isfinite(value)) {
          return std::nullopt;
        }
        original_brightness = std::clamp(static_cast<float>(value), 0.0f, 1.0f);
      }

      state.displays.push_back(recovery_display_entry_t {
        .display_id = static_cast<std::uint32_t>(display_id_raw),
        .is_builtin = builtin_it->get<bool>(),
        .original_brightness = original_brightness,
        .original_mirror_of = original_mirror_of,
      });
    }

    return state;
  }

  /**
   * @brief Atomically persist a recovery snapshot to disk.
   *
   * Writes to a sibling `.tmp` file before renaming it into place so partial writes never corrupt
   * the recovery record.
   *
   * @param path Target recovery file path.
   * @param state Recovery state to write.
   * @return True when the file was successfully written and renamed into place.
   */
  [[nodiscard]] inline bool write_recovery_file(const std::filesystem::path &path, const recovery_state_t &state) {
    if (path.empty()) {
      return false;
    }
    std::error_code ec;
    if (path.has_parent_path()) {
      std::filesystem::create_directories(path.parent_path(), ec);
      if (ec) {
        return false;
      }
    }

    auto temp_path = path;
    temp_path += ".tmp";

    std::ofstream out {temp_path, std::ios::binary | std::ios::trunc};
    if (!out) {
      return false;
    }
    out << serialize_recovery_state(state);
    out.flush();
    out.close();
    if (!out) {
      std::filesystem::remove(temp_path, ec);
      return false;
    }

    std::filesystem::rename(temp_path, path, ec);
    if (ec) {
      std::filesystem::remove(temp_path, ec);
      return false;
    }
    return true;
  }

  /**
   * @brief Read and parse a persisted recovery snapshot from disk.
   *
   * @param path Recovery file path.
   * @return Parsed recovery state, or `std::nullopt` if missing or invalid.
   */
  [[nodiscard]] inline std::optional<recovery_state_t> read_recovery_file(const std::filesystem::path &path) {
    if (path.empty()) {
      return std::nullopt;
    }
    std::ifstream in {path, std::ios::binary};
    if (!in) {
      return std::nullopt;
    }
    std::ostringstream buffer;
    buffer << in.rdbuf();
    return parse_recovery_state(buffer.str());
  }

  /**
   * @brief Remove a persisted recovery snapshot file if it exists.
   *
   * @param path Recovery file path.
   */
  inline void remove_recovery_file(const std::filesystem::path &path) {
    if (path.empty()) {
      return;
    }
    std::error_code ec;
    std::filesystem::remove(path, ec);
  }

  /** @brief Per-display restoration failures recorded during teardown, rollback, or crash recovery. */
  struct restoration_failures_t {
    std::unordered_set<std::uint32_t> brightness_failed_ids;  ///< Display IDs whose brightness write failed.
    std::unordered_set<std::uint32_t> mirror_failed_ids;  ///< Display IDs whose mirror topology restoration failed.

    /** @brief Report whether all attempted restorations succeeded. */
    [[nodiscard]] bool all_succeeded() const {
      return brightness_failed_ids.empty() && mirror_failed_ids.empty();
    }
  };

  /**
   * @brief Build a reduced recovery snapshot containing only displays whose restoration failed.
   *
   * Displays that were restored cleanly, already restored, or offline are omitted. For displays
   * where only mirror restoration failed, `original_brightness` is cleared so subsequent startup
   * recovery will not overwrite brightness that was already restored.
   *
   * @param original Recovery snapshot being restored.
   * @param failures Brightness and mirror failures observed during restoration.
   * @return Remaining recovery snapshot, or `std::nullopt` when all affected displays were restored.
   */
  [[nodiscard]] inline std::optional<recovery_state_t> build_remaining_recovery_state(
    const recovery_state_t &original,
    const restoration_failures_t &failures
  ) {
    if (failures.all_succeeded()) {
      return std::nullopt;
    }

    recovery_state_t remaining {
      .schema_version = original.schema_version,
      .virtual_display_id = original.virtual_display_id,
    };
    remaining.displays.reserve(original.displays.size());

    for (const auto &entry : original.displays) {
      const bool brightness_failed = failures.brightness_failed_ids.contains(entry.display_id);
      const bool mirror_failed = failures.mirror_failed_ids.contains(entry.display_id);
      if (!brightness_failed && !mirror_failed) {
        continue;
      }

      recovery_display_entry_t kept = entry;
      if (!brightness_failed) {
        kept.original_brightness.reset();
      }
      remaining.displays.push_back(kept);
    }

    if (remaining.displays.empty()) {
      return std::nullopt;
    }
    return remaining;
  }

  /**
   * @brief Remove the recovery snapshot on complete restoration, or retain/rewrite remaining entries on failure.
   *
   * Deletes `path` only when every affected online display was restored cleanly. If any brightness or
   * mirror restoration failed, atomically rewrites `path` with only the remaining unrestored entries
   * (preserving the previous file on disk if rewriting fails) so startup recovery can retry later.
   *
   * @param path Persisted recovery snapshot path.
   * @param original Recovery snapshot that was being restored.
   * @param failures Brightness and mirror failures observed during restoration.
   * @return True when restoration completed and the recovery file was removed, false when retained.
   */
  [[nodiscard]] inline bool finalize_recovery_file(
    const std::filesystem::path &path,
    const recovery_state_t &original,
    const restoration_failures_t &failures
  ) {
    const auto remaining = build_remaining_recovery_state(original, failures);
    if (!remaining) {
      remove_recovery_file(path);
      return true;
    }
    if (!path.empty()) {
      // Rewrite with only the remaining unrestored entries; keep the prior file if rewrite fails.
      (void) write_recovery_file(path, *remaining);
    }
    return false;
  }
}  // namespace platf::macos::secondary_display
