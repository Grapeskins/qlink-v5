/**
 * @file src/confighttp.h
 * @brief Declarations for the Web UI Config HTTP server.
 */
#pragma once

// standard includes
#include <filesystem>
#include <functional>
#include <memory>
#include <string>
#include <string_view>

// lib includes
#include <libvirtualhid/license.hpp>
#include <nlohmann/json.hpp>
#include <Simple-Web-Server/server_https.hpp>

// local includes
#include "network.h"
#include "thread_safe.h"

/**
 * @def WEB_DIR
 * @brief Macro for WEB DIR.
 */
#define WEB_DIR SUNSHINE_ASSETS_DIR "/web/"

namespace confighttp {
  constexpr auto PORT_HTTPS = 1;  ///< GameStream port offset for port https.

  // Type aliases for HTTPS server components
  using https_server_t = SimpleWeb::Server<SimpleWeb::HTTPS>;
  using resp_https_t = std::shared_ptr<typename SimpleWeb::ServerBase<SimpleWeb::HTTPS>::Response>;
  using req_https_t = std::shared_ptr<typename SimpleWeb::ServerBase<SimpleWeb::HTTPS>::Request>;

  // Main server start function
  void start();

  /**
   * @brief Resolve the listening address for the configuration HTTPS server.
   *
   * Returns an explicit bind address when configured. Otherwise binds to IPv4
   * loopback (`"127.0.0.1"`) when Web UI access is restricted to the local PC,
   * or falls back to the wildcard address for the configured address family.
   * `net::PC` intentionally binds IPv4 loopback `"127.0.0.1"` even for
   * `net::BOTH` because `Simple-Web-Server` binds a single socket and the local
   * desktop client connects on `127.0.0.1`.
   *
   * @param address_family Configured listening address family.
   * @param origin_allowed Allowed origin scope for Web UI requests.
   * @param configured_bind_address Explicit bind address override, or empty for automatic selection.
   * @return Address string passed to the HTTPS server configuration.
   */
  std::string resolve_bind_address(net::af_e address_family, net::net_e origin_allowed, std::string_view configured_bind_address);

  void print_req(const req_https_t &request);
  void send_response(const resp_https_t &response, const nlohmann::json &output_tree);
  void send_unauthorized(const resp_https_t &response, const req_https_t &request);
  void send_redirect(const resp_https_t &response, const req_https_t &request, const char *path);
  bool authenticate(const resp_https_t &response, const req_https_t &request);
  void not_found(const resp_https_t &response, const std::string &error_message = "Not Found");
  void bad_request(const resp_https_t &response, const std::string &error_message = "Bad Request");
  /**
   * @brief Check content type.
   *
   * @param response HTTP response object to populate.
   * @param request HTTP request data from the client.
   * @param contentType Expected HTTP content type.
   * @return True when the request passes validation and processing may continue.
   */
  bool check_content_type(const resp_https_t &response, const req_https_t &request, const std::string_view &contentType);
  std::string generate_csrf_token(const std::string &client_id);
  /**
   * @brief Validate CSRF token.
   *
   * @param response HTTP response object to populate.
   * @param request HTTP request data from the client.
   * @param client_id Client identifier used to look up the CSRF token.
   * @return True when the request passes validation and processing may continue.
   */
  bool validate_csrf_token(const resp_https_t &response, const req_https_t &request, const std::string &client_id);
  std::string get_client_id(const req_https_t &request);
  /**
   * @brief Validate an application index and report an invalid index through the response.
   *
   * @param response HTTP response object to populate.
   * @param index Zero-based index of the item being addressed.
   * @return True when the index identifies an existing application.
   */
  bool check_app_index(const resp_https_t &response, int index);
  /**
   * @brief Serve the Web UI single-page application entry document.
   *
   * @param response HTTP response object to populate.
   * @param request HTTP request data from the client.
   * @param require_auth Whether HTTP authentication is required.
   * @param redirect_if_username Whether configured users should be redirected to the authenticated home route.
   */
  void getPage(const resp_https_t &response, const req_https_t &request, bool require_auth = true, bool redirect_if_username = false);
  /**
   * @brief Serve the SPA entry for browser routes and preserve 404 responses for server-owned route prefixes.
   *
   * @param response HTTP response object to populate.
   * @param request HTTP request data from the client.
   */
  void getFallbackPage(const resp_https_t &response, const req_https_t &request);
  void getAsset(const resp_https_t &response, const req_https_t &request);
  void browseDirectory(const resp_https_t &response, const req_https_t &request);
  void getLocale(const resp_https_t &response, const req_https_t &request);
  /**
   * @brief Return persisted Sunshine configuration key-value pairs as JSON.
   *
   * @param response HTTP response object to populate.
   * @param request HTTP request data from the client.
   */
  void getConfig(const resp_https_t &response, const req_https_t &request);
  /**
   * @brief Persist Sunshine configuration key-value pairs submitted as JSON.
   *
   * @param response HTTP response object to populate.
   * @param request HTTP request data from the client.
   */
  void saveConfig(const resp_https_t &response, const req_https_t &request);
  void getCSRFToken(const resp_https_t &response, const req_https_t &request);

  /**
   * @brief List paired clients with active streams.
   * @param response HTTP response object to populate.
   * @param request HTTP request data from the client.
   */
  void getActiveSessions(const resp_https_t &response, const req_https_t &request);

  /**
   * @brief List the display IDs and platform names available to the host.
   * @param response HTTP response object to populate.
   * @param request HTTP request data from the client.
   */
  void getDisplays(const resp_https_t &response, const req_https_t &request);

  /**
   * @brief Query the SideLantern-managed virtual display status and supported modes.
   * @param response HTTP response object to populate.
   * @param request HTTP request data from the client.
   */
  void getVirtualDisplay(const resp_https_t &response, const req_https_t &request);

  /**
   * @brief Enable, disable, or update the mode of the SideLantern-managed virtual display.
   * @param response HTTP response object to populate.
   * @param request HTTP request data from the client.
   */
  void setVirtualDisplay(const resp_https_t &response, const req_https_t &request);

  /**
   * @brief Query Windows/macOS virtual microphone driver and endpoint readiness.
   * @param response HTTP response object to populate.
   * @param request HTTP request data from the client.
   */
  void getVirtualMic(const resp_https_t &response, const req_https_t &request);

  /**
   * @brief Trigger Windows Steam virtual microphone driver registration (`DiInstallDriverW`).
   * @param response HTTP response object to populate.
   * @param request HTTP request data from the client.
   */
  void setVirtualMic(const resp_https_t &response, const req_https_t &request);

  /**
   * @brief Query the runtime remote-access overlay addresses registered with the host.
   * @param response HTTP response object to populate.
   * @param request HTTP request data from the client.
   */
  void getRemoteAccess(const resp_https_t &response, const req_https_t &request);

  /**
   * @brief Register or clear runtime remote-access overlay addresses on the host.
   * @param response HTTP response object to populate.
   * @param request HTTP request data from the client.
   */
  void setRemoteAccess(const resp_https_t &response, const req_https_t &request);

  /**
   * @brief List authenticated pairing requests awaiting operator approval.
   *
   * @param response HTTP response object to populate.
   * @param request HTTP request data from the client.
   */
  void getPendingPairings(const resp_https_t &response, const req_https_t &request);

  /**
   * @brief Cancel an explicitly selected pairing request.
   *
   * @param response HTTP response object to populate.
   * @param request HTTP request data from the client.
   */
  void cancelPairing(const resp_https_t &response, const req_https_t &request);

  /**
   * @brief Apply a PIN to an explicitly selected pairing request.
   *
   * @param response HTTP response object to populate.
   * @param request HTTP request data from the client.
   */
  void savePin(const resp_https_t &response, const req_https_t &request);

  /**
   * @brief Check whether a detected driver version identifies a development build.
   *
   * Numeric versions beginning with `0.0` and containing at least three
   * components are development builds.
   *
   * @param version Detected driver version.
   * @return True when the version identifies a development build.
   */
  bool is_driver_version_development(std::string_view version);

  /**
   * @brief Check whether a detected driver version satisfies a minimum version.
   *
   * Empty minimum versions accept any detected version. Non-empty minimum versions
   * require a fully numeric dotted version string. Development versions beginning
   * with `0.0` are always accepted.
   *
   * @param version Detected driver version.
   * @param minimum_version Minimum supported driver version, or empty for any version.
   * @return True when the driver version is supported.
   */
  bool is_driver_version_supported(std::string_view version, std::string_view minimum_version);

  /**
   * @brief Build a standard driver status response.
   *
   * @param installed Whether the driver was detected.
   * @param version Detected driver version.
   * @param minimum_version Minimum supported driver version, or empty for any version.
   * @return Driver status JSON object.
   */
  nlohmann::json build_driver_status(bool installed, const std::string &version, std::string_view minimum_version);

  /**
   * @brief Convert a libvirtualhid license result into a Web UI response.
   *
   * @param result License operation result.
   * @return License status JSON object without the submitted license key.
   */
  nlohmann::json build_virtualhid_license_status(const lvh::LicenseResult &result);

  /**
   * @brief Build Virtual HID Broker version and installation status.
   *
   * @return Virtual HID Broker status JSON.
   */
  nlohmann::json get_virtualhid_driver_status();

  /**
   * @brief Build ViGEmBus fallback driver version and installation status.
   *
   * @return ViGEmBus fallback driver status JSON.
   */
  nlohmann::json get_vigembus_driver_status();

  void getVirtualInputStatus(const resp_https_t &response, const req_https_t &request);

  /**
   * @brief Return the host's permission statuses to the Web UI.
   *
   * @param response HTTPS response receiving the status JSON.
   * @param request Authenticated HTTPS request.
   */
  void getPermissions(const resp_https_t &response, const req_https_t &request);

  /**
   * @brief Initiate a native permission request from the Web UI.
   *
   * @param response HTTPS response receiving the request result.
   * @param request Authenticated, CSRF protected request.
   */
  void requestPermission(const resp_https_t &response, const req_https_t &request);

  void getVirtualInputLicense(const resp_https_t &response, const req_https_t &request);

  void updateVirtualInputLicense(const resp_https_t &response, const req_https_t &request);

  void resetPortalToken(const resp_https_t &response, const req_https_t &request);

  /**
   * @brief Save an application with optional fields normalized before persistence.
   */
  void saveApp(const resp_https_t &response, const req_https_t &request);

#ifdef SUNSHINE_TESTS
  /**
   * @brief Provider hook returning virtual microphone status JSON for HTTP tests.
   */
  using virtual_mic_status_provider_t = std::function<nlohmann::json()>;

  /**
   * @brief Provider hook executing virtual microphone install and returning result JSON for HTTP tests.
   */
  using virtual_mic_install_provider_t = std::function<nlohmann::json()>;

  /**
   * @brief Override virtual microphone status/install providers for deterministic HTTP tests.
   *
   * @param status_provider Status JSON provider (may be empty to keep default).
   * @param install_provider Install JSON provider (may be empty to keep default).
   */
  void set_virtual_mic_providers_for_testing(
    virtual_mic_status_provider_t status_provider,
    virtual_mic_install_provider_t install_provider
  );

  /**
   * @brief Restore production virtual microphone status and install handlers after HTTP tests.
   */
  void reset_virtual_mic_providers_for_testing();

  /**
   * @brief Replace native permission statuses for deterministic HTTP tests.
   *
   * @param permissions JSON array returned by the status endpoint.
   */
  void set_permission_statuses_for_testing(nlohmann::json permissions);

  /**
   * @brief Restore native permission status queries after HTTP tests.
   */
  void reset_permission_statuses_for_testing();

  using virtual_input_license_status_provider_t = std::function<lvh::LicenseResult()>;  ///< Test provider for current libvirtualhid license status.
  using portal_token_path_provider_t = std::function<std::filesystem::path()>;  ///< Test provider for the XDG Portal token path.

  /**
   * @brief Replace the virtual-input license status provider for unit tests.
   *
   * @param status_provider Provider returning the license status for the response.
   */
  void set_virtual_input_license_status_provider_for_testing(virtual_input_license_status_provider_t status_provider);

  /**
   * @brief Restore the production virtual-input license status provider after a unit test.
   */
  void reset_virtual_input_license_status_provider_for_testing();

  /**
   * @brief Replace the XDG Portal token path provider for unit tests.
   *
   * @param path_provider Provider returning the token path used by the reset endpoint.
   */
  void set_portal_token_path_provider_for_testing(portal_token_path_provider_t path_provider);

  /**
   * @brief Restore the production XDG Portal token path provider after a unit test.
   */
  void reset_portal_token_path_provider_for_testing();

  /**
   * @brief Exercise request-local sensitive string clearing for unit tests.
   *
   * @param value Mutable sensitive string to overwrite and clear.
   */
  void clear_sensitive_string_for_testing(std::string &value);
#endif

  // Browse helper functions (also exposed for unit testing)
  /**
   * @brief Checks whether a directory entry qualifies as an executable file.
   * @param entry The directory entry to check.
   * @param status The cached file status for the entry.
   * @return True if the file should be included in an executable-type listing.
   */
  bool is_browsable_executable(const std::filesystem::directory_entry &entry, const std::filesystem::file_status &status);

  /**
   * @brief Lists, filters, and sorts the entries of a directory for the browse API.
   * @param dir_path The directory to list.
   * @param type_str Filter type: "directory", "executable", "file", or "any".
   * @return Sorted JSON array of entry objects with name/type/path fields.
   */
  nlohmann::json build_browse_entries(const std::filesystem::path &dir_path, const std::string &type_str);

#ifdef _WIN32
  /**
   * @brief Builds a JSON array of available Windows drive letters.
   * @return JSON array of drive-letter entries.
   */
  nlohmann::json get_windows_drives();
#endif
}  // namespace confighttp

// mime types map
/**
 * @brief File-extension to MIME-type mapping used when serving the Web UI.
 */
const std::map<std::string, std::string, std::less<>> mime_types = {
  {"css", "text/css"},
  {"gif", "image/gif"},
  {"htm", "text/html"},
  {"html", "text/html"},
  {"ico", "image/x-icon"},
  {"jpeg", "image/jpeg"},
  {"jpg", "image/jpeg"},
  {"js", "application/javascript"},
  {"json", "application/json"},
  {"png", "image/png"},
  {"svg", "image/svg+xml"},
  {"ttf", "font/ttf"},
  {"txt", "text/plain"},
  {"woff2", "font/woff2"},
  {"xml", "text/xml"},
};
