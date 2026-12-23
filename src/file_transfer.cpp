/**
 * @file src/file_transfer.cpp
 * @brief File transfer protocol and bounded upload state for paired devices.
 */
// standard includes
#include <algorithm>
#include <array>
#include <charconv>
#include <chrono>
#include <cstdint>
#include <fstream>
#include <iterator>
#include <mutex>
#include <optional>
#include <utility>
#include <vector>

// lib includes
#include <nlohmann/json.hpp>
#include <openssl/rand.h>

// local includes
#include "file_transfer.h"
#include "platform/windows/file_transfer_fs.h"

namespace file_transfer {
  namespace fs = std::filesystem;
  using json = nlohmann::json;
  using clock = std::chrono::steady_clock;
  using namespace std::literals;

  namespace {
    constexpr std::size_t max_settings_bytes = 64 * 1024;  ///< Bound the internal settings read.
    constexpr std::size_t upload_chunk_bytes = 2 * 1024 * 1024;  ///< 2 MiB chunks for high-throughput Keep-Alive uploads.
    constexpr std::size_t download_chunk_bytes = 1024 * 1024;  ///< Bound each buffered download reply.
    constexpr std::uint64_t max_upload_bytes = 8ULL * 1024 * 1024 * 1024;  ///< Maximum advertised file size.
    constexpr std::uint64_t max_pending_bytes = 16ULL * 1024 * 1024 * 1024;  ///< Total size reserved by pending uploads.
    constexpr std::size_t page_entries = 100;  ///< Directory entries per response.
    constexpr std::uint64_t max_list_offset = 100000;  ///< Bound work spent skipping earlier directory entries.
    constexpr std::size_t max_jobs = 64;  ///< Bound memory for pending and recently completed jobs.
    constexpr std::size_t max_pending_per_device = 4;  ///< Limit incomplete uploads from each paired device.
    constexpr auto job_timeout = 30min;  ///< Idle time after which upload state is discarded.

    /** @brief A rejected request with a stable client-readable error. */
    struct rejection {
      int status;  ///< HTTP status.
      const char *code;  ///< Machine-readable error identifier.
    };

    /** @brief Host-approved location. */
    struct share {
      std::string label;  ///< Label shown to the paired client.
      fs::path path;  ///< Absolute local path, private to the host.
    };

    /** @brief Effective host settings loaded from disk for each request. */
    struct settings {
      std::map<std::string, share, std::less<>> roots;  ///< Share identifier to configured location.
      fs::path inbox;  ///< Empty when receiving files is disabled.
      std::optional<std::vector<std::string>> devices;  ///< Explicit allowed paired-device IDs, if configured.
      bool browse_drives = true;  ///< Use local drives by default unless an older profile defined shares.

      /** @brief Check whether the paired device may access files. */
      bool allows(std::string_view device) const {
        return !device.empty() && (!devices || std::ranges::find(*devices, device) != devices->end());
      }
    };

    /** @brief Remember ownership and the last acknowledged upload offset. */
    struct upload_job {
      std::string owner;  ///< UUID of the paired client that opened the upload.
      std::string name;  ///< Final Windows filename.
      fs::path inbox;  ///< Folder authorized when the upload was created.
      fs::path final_path;  ///< Final committed path on disk.
      bool copy_to_clipboard = false;  ///< Whether to place committed file into CF_HDROP clipboard.
      std::string drop_kind;  ///< Resolved drop destination category.
      std::string drop_label;  ///< Client-safe resolved folder display label.
      std::string drop_batch_id;  ///< Batch ID for multi-file clipboard drops.
      std::uint64_t size;  ///< Declared number of bytes.
      std::uint64_t offset = 0;  ///< Number of bytes accepted from the client.
      clock::time_point touched = clock::now();  ///< Last successful request.
      std::unique_ptr<storage::upload> file;  ///< Pending file, null once published.
    };

    /** @brief Serialize a JSON response with caching disabled. */
    reply json_reply(int status, json body) {
      return {status, body.dump(), {{"Content-Type", "application/json"}, {"Cache-Control", "no-store"}}};
    }

    /** @brief Read a unique query value or return the supplied fallback. */
    std::string_view arg(const query_t &query, std::string_view key, std::string_view fallback = {}) {
      const auto [first, last] = query.equal_range(key);
      if (first == last) {
        return fallback;
      }
      if (std::next(first) != last) {
        throw rejection {400, "invalid_query"};
      }
      return first->second;
    }

    /** @brief Parse an unsigned base-10 query value. */
    std::uint64_t number_arg(const query_t &query, std::string_view key, std::string_view fallback = {}) {
      const auto value = arg(query, key, fallback);
      std::uint64_t result = 0;
      if (value.empty()) {
        throw rejection {400, "invalid_query"};
      }
      const auto end = value.data() + value.size();
      const auto [parsed, error] = std::from_chars(value.data(), end, result);
      if (error != std::errc {} || parsed != end) {
        throw rejection {400, "invalid_query"};
      }
      return result;
    }

    /** @brief Validate a stable share identifier safe to expose in URLs. */
    bool valid_root_id(std::string_view text) {
      return !text.empty() && text.size() <= 64 && std::ranges::all_of(text, [](char c) {
        return (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9') || c == '-' || c == '_';
      });
    }

    /** @brief Convert a UTF-8 configured path into the platform filesystem representation. */
    fs::path parse_path(const json &value) {
      const auto text = value.get<std::string>();
      if (text.empty() || text.find('\0') != std::string::npos) {
        throw rejection {503, "invalid_configuration"};
      }
      const fs::path path {std::u8string(text.begin(), text.end())};
      if (!path.is_absolute()) {
        throw rejection {503, "invalid_configuration"};
      }
      return path;
    }

    /** @brief Receive uploads in the user's Windows Downloads folder when none is configured. */
    void apply_default_inbox(settings &config, const fs::path &helper_state_file) {
      if (config.inbox.empty()) {
        const auto quick = storage::read_session_quick_folders(helper_state_file);
        if (!quick.downloads.empty()) {
          config.inbox = quick.downloads;
        } else {
          config.inbox = storage::downloads_directory().value_or(fs::path {});
        }
      }
    }

    /** @brief Load optional file settings. A fresh profile uses automatic local drive browsing. */
    settings read_settings(const fs::path &path, const fs::path &helper_state_file) {
      settings config;
      std::ifstream stream {path, std::ios::binary};
      if (!stream) {
        std::error_code ec;
        if (!fs::exists(path, ec) && !ec) {
          apply_default_inbox(config, helper_state_file);
          return config;
        }
        throw rejection {503, "invalid_configuration"};
      }
      std::string data(max_settings_bytes + 1, '\0');
      stream.read(data.data(), static_cast<std::streamsize>(data.size()));
      if (stream.bad() || stream.gcount() > static_cast<std::streamsize>(max_settings_bytes)) {
        throw rejection {503, "invalid_configuration"};
      }
      data.resize(stream.gcount());

      try {
        const auto document = json::parse(data);
        if (!document.is_object()) {
          throw rejection {503, "invalid_configuration"};
        }
        if (document.contains("devices")) {
          config.devices = document.at("devices").get<std::vector<std::string>>();
        }
        if (document.contains("inbox")) {
          config.inbox = parse_path(document.at("inbox"));
        }
        if (document.contains("roots")) {
          config.browse_drives = false;
          const auto &roots = document.at("roots");
          if (!roots.is_array()) {
            throw rejection {503, "invalid_configuration"};
          }
          for (const auto &item : roots) {
            const auto id = item.at("id").get<std::string>();
            const auto label = item.at("label").get<std::string>();
            if (!valid_root_id(id) || label.empty() || label.size() > 256 ||
                !config.roots.emplace(id, share {label, parse_path(item.at("path"))}).second) {
              throw rejection {503, "invalid_configuration"};
            }
          }
        }
        apply_default_inbox(config, helper_state_file);
        return config;
      } catch (const json::exception &) {
        throw rejection {503, "invalid_configuration"};
      } catch (const fs::filesystem_error &) {
        throw rejection {503, "invalid_configuration"};
      }
    }

    /** @brief Return browse roots without disclosing paths to the client. */
    json public_roots(const settings &config) {
      auto roots = json::array();
      if (config.browse_drives) {
        for (const auto &root : storage::local_drive_roots()) {
          const auto name = root.root_name().string();
          roots.push_back({{"id", "drive-" + name.substr(0, 1)}, {"label", name}, {"kind", "drive"}});
        }
      } else {
        for (const auto &[id, root] : config.roots) {
          roots.push_back({{"id", id}, {"label", root.label}, {"kind", "share"}});
        }
      }
      return roots;
    }

    /** @brief Find a configured location or derive a drive root that storage will validate. */
    fs::path resolve_root(const settings &config, std::string_view id) {
      if (config.browse_drives) {
        if (id.size() == 7 && id.starts_with("drive-") && id.back() >= 'A' && id.back() <= 'Z') {
          return fs::path(std::string(1, id.back()) + ":/");
        }
      } else if (const auto root = config.roots.find(id); root != config.roots.end()) {
        return root->second.path;
      }
      throw rejection {404, "root_not_found"};
    }

    /** @brief Convert an absolute host directory into a browse-root + relative path pair. */
    json quick_paths_json(const settings &config, const fs::path &helper_state_file) {
      auto arr = json::array();
      if (!config.browse_drives) return arr;
      const auto quick = storage::read_session_quick_folders(helper_state_file);
      auto push_dir = [&](std::string_view id, std::string_view label, const fs::path &dir) {
        if (dir.empty() || !dir.is_absolute()) return;
        const auto root_name = dir.root_name().string();
        if (root_name.size() < 2 || root_name[1] != ':') return;
        char letter = root_name[0];
        if (letter >= 'a' && letter <= 'z') letter = static_cast<char>(letter - 'a' + 'A');
        if (letter < 'A' || letter > 'Z') return;
        const auto rel_u8 = dir.relative_path().generic_u8string();
        const std::string rel(reinterpret_cast<const char *>(rel_u8.data()), rel_u8.size());
        arr.push_back({{"id", id}, {"label", label}, {"root", std::string("drive-") + letter}, {"path", rel}});
      };
      push_dir("desktop", "\xe6\xa1\x8c\xe9\x9d\xa2", !quick.desktop.empty() ? quick.desktop : storage::desktop_directory().value_or(fs::path {}));
      push_dir("downloads", "\xe4\xb8\x8b\xe8\xbd\xbd", !quick.downloads.empty() ? quick.downloads : storage::downloads_directory().value_or(fs::path {}));
      if (!quick.documents.empty()) {
        push_dir("documents", "\xe6\x96\x87\xe6\xa1\xa3", quick.documents);
      }
      return arr;
    }

    /** @brief Return the public fields of an upload without exposing the owner's identity. */
    json upload_status(std::string_view id, const upload_job &job) {
      json out = {{"id", id}, {"name", job.name}, {"size", job.size}, {"offset", job.offset}, {"complete", !job.file}};
      if (!job.drop_kind.empty()) out["drop_kind"] = job.drop_kind;
      if (!job.drop_label.empty()) out["drop_label"] = job.drop_label;
      if (job.copy_to_clipboard) out["copied_to_clipboard"] = true;
      return out;
    }

    /** @brief Reject uploads with an unexpected media type. */
    void require_type(std::string_view actual, std::string_view expected) {
      if (actual.substr(0, actual.find(';')) != expected) {
        throw rejection {415, "invalid_content_type"};
      }
    }

    /** @brief Generate an unguessable upload ID and reserved staging filename suffix. */
    std::string new_upload_id() {
      std::array<unsigned char, 16> bytes {};
      if (RAND_bytes(bytes.data(), static_cast<int>(bytes.size())) != 1) {
        throw rejection {500, "file_io_error"};
      }
      bytes[6] = (bytes[6] & 0x0f) | 0x40;
      bytes[8] = (bytes[8] & 0x3f) | 0x80;
      constexpr std::string_view hex = "0123456789abcdef";
      std::string id;
      id.reserve(36);
      for (std::size_t i = 0; i < bytes.size(); ++i) {
        if (i == 4 || i == 6 || i == 8 || i == 10) {
          id += '-';
        }
        id += hex[bytes[i] >> 4];
        id += hex[bytes[i] & 0x0f];
      }
      return id;
    }

    /** @brief Map filesystem failures to public status codes. */
    rejection storage_rejection(storage::error_code code) {
      using enum storage::error_code;
      switch (code) {
        case invalid: return {400, "invalid_path"};
        case not_found: return {404, "not_found"};
        case forbidden: return {403, "path_forbidden"};
        case changed: return {409, "file_changed"};
        case conflict: return {409, "file_exists"};
        case io: return {500, "file_io_error"};
      }
      return {500, "file_io_error"};
    }
  }  // namespace

  /** @brief Bounds the upload queue and serializes each job's filesystem updates. */
  struct service::impl {
    fs::path settings_file;  ///< Local file configured by the Windows user.
    fs::path helper_state_file;  ///< Session 1 drop/clipboard helper state file.
    fs::path private_directory;  ///< Host profile excluded from browse requests.
    std::mutex mutex;  ///< Protects the upload map from concurrent requests.
    std::map<std::string, upload_job, std::less<>> jobs;  ///< Upload state scoped to the current engine process.

    /** @brief Initialize storage for the given host settings path. */
    explicit impl(fs::path path, fs::path private_path):
        settings_file {std::move(path)},
        helper_state_file {settings_file.parent_path() / "session-drop-helper.json"},
        private_directory {std::move(private_path)} {}

    /** @brief Discard expired jobs and files whose owner or inbox has lost access. */
    void prune(const settings &config) {
      const auto now = clock::now();
      std::erase_if(jobs, [&](const auto &item) {
        const auto &job = item.second;
        return job.touched + job_timeout <= now || job.inbox != config.inbox || !config.allows(job.owner);
      });
    }

    /** @brief Start a staged upload under the host's configured inbox. */
    reply create(std::string_view device, const settings &config, std::string_view type, std::string_view body) {
      if (config.inbox.empty()) {
        throw rejection {403, "upload_disabled"};
      }
      require_type(type, "application/json");
      if (body.size() > 4096) {
        throw rejection {413, "request_too_large"};
      }
      const auto request = json::parse(body);
      const auto name = request.at("name").get<std::string>();
      const auto &bytes = request.at("size");
      if (!bytes.is_number_unsigned()) {
        throw rejection {400, "invalid_size"};
      }
      const auto size = bytes.get<std::uint64_t>();
      if (size > max_upload_bytes) {
        throw rejection {413, "file_too_large"};
      }
      std::string relative_dir;
      if (request.contains("relative_dir") && request["relative_dir"].is_string()) {
        relative_dir = request["relative_dir"].get<std::string>();
        if (relative_dir.size() > 2048) {
          throw rejection {400, "invalid_path"};
        }
      }
      fs::path target_dir = config.inbox;
      bool copy_to_clipboard = false;
      std::string drop_kind;
      std::string drop_label;
      std::string drop_batch_id;
      if (request.contains("drop_batch_id") && request["drop_batch_id"].is_string()) {
        drop_batch_id = request["drop_batch_id"].get<std::string>().substr(0, 64);
      }
      if (request.contains("target_root") && request["target_root"].is_string()) {
        const auto root_id = request["target_root"].get<std::string>();
        if (!root_id.empty()) {
          target_dir = resolve_root(config, root_id);
          if (request.contains("target_path") && request["target_path"].is_string()) {
            const auto tp = request["target_path"].get<std::string>();
            if (!tp.empty()) {
              relative_dir = relative_dir.empty() ? tp : (tp + "/" + relative_dir);
            }
          }
        }
      } else if (request.contains("drop_x") && request.contains("drop_y") &&
                 request["drop_x"].is_number() && request["drop_y"].is_number()) {
        if (auto resolved = storage::resolve_drop_directory(request["drop_x"].get<double>(), request["drop_y"].get<double>(), helper_state_file)) {
          target_dir = std::move(resolved->directory);
          copy_to_clipboard = resolved->fallback_to_clipboard;
          drop_kind = std::move(resolved->kind);
          drop_label = std::move(resolved->label);
        }
      }
      std::size_t owner_pending = 0;
      std::uint64_t pending_bytes = 0;
      auto oldest = jobs.end();
      for (auto it = jobs.begin(); it != jobs.end(); ++it) {
        const auto &job = it->second;
        if (job.file) {
          pending_bytes += job.size;
          owner_pending += job.owner == device;
        } else if (oldest == jobs.end() || job.touched < oldest->second.touched) {
          oldest = it;
        }
      }
      if (owner_pending >= max_pending_per_device || pending_bytes > max_pending_bytes - size) {
        throw rejection {429, "upload_limit"};
      }
      if (jobs.size() >= max_jobs) {
        if (oldest == jobs.end()) {
          throw rejection {429, "upload_limit"};
        }
        jobs.erase(oldest);
      }
      auto id = new_upload_id();
      while (jobs.contains(id)) {
        id = new_upload_id();
      }
      auto file = std::make_unique<storage::upload>(target_dir, name, id, relative_dir);
      const auto final_path = file->final_path();
      const auto it = jobs.try_emplace(id, upload_job {
        .owner = std::string {device},
        .name = name,
        .inbox = config.inbox,
        .final_path = final_path,
        .copy_to_clipboard = copy_to_clipboard,
        .drop_kind = std::move(drop_kind),
        .drop_label = std::move(drop_label),
        .drop_batch_id = std::move(drop_batch_id),
        .size = size,
        .file = std::move(file),
      }).first;
      return json_reply(201, upload_status(id, it->second));
    }

    /** @brief Inspect, append to, finalize, or discard an owned upload. */
    reply handle_upload(std::string_view device, operation action, const query_t &query, std::string_view type, std::string_view body) {
      const auto id = arg(query, "id");
      const auto it = jobs.find(id);
      if (it == jobs.end() || it->second.owner != device) {
        throw rejection {404, "upload_not_found"};
      }
      auto &job = it->second;
      if (action == operation::cancel_upload) {
        if (!job.file) {
          throw rejection {409, "upload_already_complete"};
        }
        jobs.erase(it);
        return json_reply(200, {{"cancelled", true}});
      }
      if (action == operation::append_upload) {
        if (!job.file) {
          throw rejection {409, "upload_already_complete"};
        }
        require_type(type, "application/octet-stream");
        const auto offset = number_arg(query, "offset");
        if (offset != job.offset) {
          throw rejection {409, "offset_mismatch"};
        }
        if (body.size() > upload_chunk_bytes) {
          throw rejection {413, "chunk_too_large"};
        }
        if (body.empty() || body.size() > job.size - job.offset) {
          throw rejection {400, "invalid_chunk_size"};
        }
        try {
          job.file->append(offset, body);
        } catch (const storage::error &) {
          jobs.erase(it);
          throw;
        }
        job.offset += body.size();
      } else if (action == operation::complete_upload && job.file) {
        if (job.offset != job.size) {
          throw rejection {409, "upload_incomplete"};
        }
        try {
          job.file->commit();
        } catch (const storage::error &) {
          jobs.erase(it);
          throw;
        }
        job.file.reset();
        if (job.copy_to_clipboard && !job.final_path.empty()) {
          storage::copy_file_to_clipboard(job.final_path, job.drop_batch_id, helper_state_file);
        }
      }
      job.touched = clock::now();
      return json_reply(200, upload_status(id, job));
    }
  };

  service::service(fs::path settings_file, fs::path private_directory):
      data {std::make_unique<impl>(std::move(settings_file), std::move(private_directory))} {}

  service::~service() = default;

  void service::revoke(std::string_view device) {
    std::lock_guard lock {data->mutex};
    std::erase_if(data->jobs, [&](const auto &item) { return item.second.owner == device; });
  }

  reply service::execute(std::string_view device, operation action, const query_t &query, std::string_view type, std::string_view body) {
    std::lock_guard lock {data->mutex};
    try {
      const auto config = read_settings(data->settings_file, data->helper_state_file);
      data->prune(config);
      if (!config.allows(device)) {
        throw rejection {403, "device_forbidden"};
      }
      if (action == operation::capabilities) {
        auto roots = public_roots(config);
        auto quick = quick_paths_json(config, data->helper_state_file);
        const bool enabled = !config.inbox.empty() || !roots.empty();
        return json_reply(200, {
          {"version", 1}, {"enabled", enabled}, {"roots", std::move(roots)}, {"quick_paths", std::move(quick)}, {"upload", !config.inbox.empty()},
          {"upload_chunk_bytes", upload_chunk_bytes}, {"download_chunk_bytes", download_chunk_bytes},
          {"max_upload_bytes", max_upload_bytes}, {"upload_idle_seconds", std::chrono::duration_cast<std::chrono::seconds>(job_timeout).count()},
        });
      }
      if (!config.browse_drives && config.inbox.empty() && config.roots.empty()) {
        throw rejection {403, "file_transfer_disabled"};
      }
      if (action == operation::list || action == operation::download) {
        const auto root = resolve_root(config, arg(query, "root"));
        const auto path = arg(query, "path");
        const auto offset = number_arg(query, "offset", "0");
        if (path.size() > 4096) {
          throw rejection {400, "invalid_path"};
        }
        if (action == operation::list) {
          if (offset > max_list_offset) {
            throw rejection {400, "invalid_query"};
          }
          const auto page = storage::list(root, path, offset, page_entries, data->private_directory);
          auto entries = json::array();
          for (const auto &entry : page.entries) {
            entries.push_back({{"name", entry.name}, {"kind", entry.directory ? "directory" : "file"},
                               {"size", entry.size}, {"modified_unix_ms", entry.modified_unix_ms}, {"version", entry.version}});
          }
          const auto next = page.next_offset && *page.next_offset <= max_list_offset ? json(*page.next_offset) : json(nullptr);
          return json_reply(200, {{"entries", std::move(entries)}, {"next_offset", next},
                                 {"truncated", page.next_offset && *page.next_offset > max_list_offset}});
        }
        const auto length = number_arg(query, "length", "1048576");
        const auto version = arg(query, "version");
        if (length == 0 || length > download_chunk_bytes || (offset != 0 && version.empty())) {
          throw rejection {400, "invalid_query"};
        }
        auto chunk = storage::read(root, path, offset, static_cast<std::size_t>(length), version, data->private_directory);
        return {200, std::move(chunk.bytes), {
          {"Content-Type", "application/octet-stream"}, {"Cache-Control", "no-store"},
          {"X-SideLantern-File-Size", std::to_string(chunk.size)}, {"X-SideLantern-File-Version", std::move(chunk.version)},
        }};
      }
      if (action == operation::create_upload) {
        return data->create(device, config, type, body);
      }
      return data->handle_upload(device, action, query, type, body);
    } catch (const storage::error &error) {
      const auto mapped = storage_rejection(error.code);
      return json_reply(mapped.status, {{"error", mapped.code}});
    } catch (const rejection &error) {
      return json_reply(error.status, {{"error", error.code}});
    } catch (const json::exception &) {
      return json_reply(400, {{"error", "invalid_request"}});
    }
  }
}  // namespace file_transfer
