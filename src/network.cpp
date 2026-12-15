/**
 * @file src/network.cpp
 * @brief Definitions for networking related functions.
 */
// standard includes
#include <algorithm>
#include <cstdint>
#include <mutex>
#include <sstream>

// local includes
#include "config.h"
#include "logging.h"
#include "network.h"
#include "utility.h"

using namespace std::literals;

namespace ip = boost::asio::ip;

namespace net {
  /**
   * @brief IPv4 loopback networks used for local-client classification.
   */
  std::vector pc_ips_v4 {
    ip::make_network_v4("127.0.0.0/8"sv),
  };
  /**
   * @brief IPv4 private and link-local networks used for LAN classification.
   */
  std::vector lan_ips_v4 {
    ip::make_network_v4("192.168.0.0/16"sv),
    ip::make_network_v4("172.16.0.0/12"sv),
    ip::make_network_v4("10.0.0.0/8"sv),
    ip::make_network_v4("100.64.0.0/10"sv),
    ip::make_network_v4("169.254.0.0/16"sv),
  };

  /**
   * @brief IPv6 loopback networks used for local-client classification.
   */
  std::vector pc_ips_v6 {
    ip::make_network_v6("::1/128"sv),
  };
  /**
   * @brief IPv6 private and link-local networks used for LAN classification.
   */
  std::vector lan_ips_v6 {
    ip::make_network_v6("fc00::/7"sv),
    ip::make_network_v6("fe80::/64"sv),
  };

  /**
   * @brief Convert configuration text to a network enum value.
   */
  net_e from_enum_string(const std::string_view &view) {
    if (view == "wan") {
      return WAN;
    }
    if (view == "lan") {
      return LAN;
    }

    return PC;
  }

  /**
   * @brief Classify an address using the configured loopback and LAN ranges without modifying them.
   */
  net_e from_address(const std::string_view &view) {
    if (auto addr = normalize_address(ip::make_address(view)); addr.is_v6()) {
      for (const auto &range : pc_ips_v6) {
        if (range.hosts().find(addr.to_v6()) != range.hosts().end()) {
          return PC;
        }
      }

      for (const auto &range : lan_ips_v6) {
        if (range.hosts().find(addr.to_v6()) != range.hosts().end()) {
          return LAN;
        }
      }
    } else {
      for (const auto &range : pc_ips_v4) {
        if (range.hosts().find(addr.to_v4()) != range.hosts().end()) {
          return PC;
        }
      }

      for (const auto &range : lan_ips_v4) {
        if (range.hosts().find(addr.to_v4()) != range.hosts().end()) {
          return LAN;
        }
      }
    }

    return WAN;
  }

  /**
   * @brief Convert a network enum value to configuration text.
   */
  std::string_view to_enum_string(net_e net) {
    switch (net) {
      case PC:
        return "pc"sv;
      case LAN:
        return "lan"sv;
      case WAN:
        return "wan"sv;
    }

    // avoid warning
    return "wan"sv;
  }

  af_e af_from_enum_string(const std::string_view &view) {
    if (view == "ipv4") {
      return IPV4;
    }
    if (view == "both") {
      return BOTH;
    }

    // avoid warning
    return BOTH;
  }

  af_e get_effective_address_family(const af_e af) {
    if (af != BOTH || config::sunshine.bind_address.empty()) {
      return af;
    }

    boost::system::error_code ec;
    const auto bind_address = ip::make_address(config::sunshine.bind_address, ec);
    return !ec && bind_address.is_v4() ? IPV4 : af;
  }

  std::string_view af_to_any_address_string(const af_e af) {
    switch (af) {
      case IPV4:
        return "0.0.0.0"sv;
      case BOTH:
        return "::"sv;
    }

    // avoid warning
    return "::"sv;
  }

  std::string get_bind_address(const af_e af) {
    // If bind_address is configured, use it
    if (!config::sunshine.bind_address.empty()) {
      return config::sunshine.bind_address;
    }

    // Otherwise use the wildcard address for the given address family
    return std::string(af_to_any_address_string(af));
  }

  boost::asio::ip::address normalize_address(boost::asio::ip::address address) {
    // Convert IPv6-mapped IPv4 addresses into regular IPv4 addresses
    if (address.is_v6()) {
      auto v6 = address.to_v6();
      if (v6.is_v4_mapped()) {
        return boost::asio::ip::make_address_v4(boost::asio::ip::v4_mapped, v6);
      }
    }

    return address;
  }

  std::string addr_to_normalized_string(boost::asio::ip::address address) {
    return normalize_address(address).to_string();
  }

  std::string addr_to_url_escaped_string(boost::asio::ip::address address) {
    address = normalize_address(address);
    if (address.is_v6()) {
      std::stringstream ss;
      ss << '[' << address.to_string() << ']';
      return ss.str();
    } else {
      return address.to_string();
    }
  }

  std::string get_bind_address_url_host() {
    if (config::sunshine.bind_address.empty()) {
      return "localhost";
    }

    boost::system::error_code ec;
    const auto bind_address = ip::make_address(config::sunshine.bind_address, ec);
    return ec ? config::sunshine.bind_address : addr_to_url_escaped_string(bind_address);
  }

  namespace {
    struct overlay_networks_state_t {
      std::mutex mutex;
      std::vector<ip::network_v4> v4;
      std::vector<ip::network_v6> v6;
    };

    overlay_networks_state_t &overlay_networks_state() {
      static overlay_networks_state_t state;
      return state;
    }

    bool parse_ip_or_cidr(std::string_view value, std::vector<ip::network_v4> &v4_out, std::vector<ip::network_v6> &v6_out) {
      if (value.empty()) {
        return false;
      }

      boost::system::error_code ec;
      if (value.find('/') != std::string_view::npos) {
        const auto net4 = ip::make_network_v4(value, ec);
        if (!ec) {
          if (net4.prefix_length() == 0) {
            return false;
          }
          v4_out.push_back(net4.canonical());
          return true;
        }
        ec.clear();
        const auto net6 = ip::make_network_v6(value, ec);
        if (!ec) {
          if (net6.prefix_length() == 0) {
            return false;
          }
          v6_out.push_back(net6.canonical());
          return true;
        }
        return false;
      }

      const auto addr = ip::make_address(value, ec);
      if (ec) {
        return false;
      }
      const auto normalized = normalize_address(addr);
      if (normalized.is_v4()) {
        v4_out.emplace_back(normalized.to_v4(), 32);
      } else {
        v6_out.emplace_back(normalized.to_v6(), 128);
      }
      return true;
    }

    bool ipv4_in_network(const ip::address_v4 &addr, const ip::network_v4 &network) {
      const auto prefix = network.prefix_length();
      if (prefix == 0) {
        return false;
      }
      const std::uint32_t mask = prefix == 32 ? 0xFFFFFFFFU : (~0U << (32 - prefix));
      return (addr.to_uint() & mask) == (network.network().to_uint() & mask);
    }

    bool ipv6_in_network(const ip::address_v6 &addr, const ip::network_v6 &network) {
      const auto prefix = network.prefix_length();
      if (prefix == 0) {
        return false;
      }
      const auto addr_bytes = addr.to_bytes();
      const auto net_bytes = network.network().to_bytes();
      const std::size_t full_bytes = prefix / 8;
      const unsigned int rem_bits = prefix % 8;
      for (std::size_t i = 0; i < full_bytes; ++i) {
        if (addr_bytes[i] != net_bytes[i]) {
          return false;
        }
      }
      if (rem_bits > 0) {
        const auto mask = static_cast<std::uint8_t>(0xFFU << (8 - rem_bits));
        if ((addr_bytes[full_bytes] & mask) != (net_bytes[full_bytes] & mask)) {
          return false;
        }
      }
      return true;
    }
  }  // namespace

  bool is_tailscale_address(boost::asio::ip::address address) {
    const auto normalized = normalize_address(address);
    if (normalized.is_v4()) {
      const auto bytes = normalized.to_v4().to_bytes();
      // RFC 6598 CGNAT: 100.64.0.0/10 (100.64.0.0 - 100.127.255.255)
      return bytes[0] == 100U && (bytes[1] & 0xC0U) == 0x40U;
    }

    const auto bytes = normalized.to_v6().to_bytes();
    // Tailscale ULA IPv6: fd7a:115c:a1e0::/48
    return bytes[0] == 0xFDU && bytes[1] == 0x7AU &&
           bytes[2] == 0x11U && bytes[3] == 0x5CU &&
           bytes[4] == 0xA1U && bytes[5] == 0xE0U;
  }

  bool is_valid_ip_or_cidr(std::string_view value) {
    std::vector<ip::network_v4> v4;
    std::vector<ip::network_v6> v6;
    return parse_ip_or_cidr(value, v4, v6);
  }

  void set_overlay_networks(const std::vector<std::string> &networks) {
    std::vector<ip::network_v4> parsed_v4;
    std::vector<ip::network_v6> parsed_v6;
    for (const auto &entry : networks) {
      parse_ip_or_cidr(entry, parsed_v4, parsed_v6);
    }
    auto &state = overlay_networks_state();
    std::lock_guard lock {state.mutex};
    state.v4 = std::move(parsed_v4);
    state.v6 = std::move(parsed_v6);
  }

  bool is_encrypted_overlay_address(boost::asio::ip::address address) {
    const auto normalized = normalize_address(address);
    if (is_tailscale_address(normalized)) {
      return true;
    }

    auto &state = overlay_networks_state();
    std::lock_guard lock {state.mutex};
    if (normalized.is_v4()) {
      const auto v4_addr = normalized.to_v4();
      return std::ranges::any_of(state.v4, [&](const ip::network_v4 &net) {
        return ipv4_in_network(v4_addr, net);
      });
    }

    const auto v6_addr = normalized.to_v6();
    return std::ranges::any_of(state.v6, [&](const ip::network_v6 &net) {
      return ipv6_in_network(v6_addr, net);
    });
  }

  int encryption_mode_for_address(boost::asio::ip::address address) {
    const auto normalized = normalize_address(address);
    if (is_encrypted_overlay_address(normalized)) {
      // Encrypted overlays (Tailscale WireGuard, EasyTier, etc.) already encrypt transport traffic.
      // Avoid redundant double AES-GCM video encryption when WAN encryption is opportunistic,
      // while strictly honoring mandatory encryption when the host administrator requires app-layer encryption.
      if (config::stream.wan_encryption_mode == config::ENCRYPTION_MODE_OPPORTUNISTIC) {
        return config::stream.lan_encryption_mode;
      }
      return config::stream.wan_encryption_mode;
    }

    auto nettype = net::from_address(normalized.to_string());
    if (nettype == net::net_e::PC || nettype == net::net_e::LAN) {
      return config::stream.lan_encryption_mode;
    } else {
      return config::stream.wan_encryption_mode;
    }
  }

  /**
   * @brief Create an ENet host with the requested address family.
   */
  host_t host_create(af_e af, ENetAddress &addr, std::uint16_t port) {
    static std::once_flag enet_init_flag;
    std::call_once(enet_init_flag, []() {
      enet_initialize();
    });

    af = get_effective_address_family(af);
    const auto bind_addr = net::get_bind_address(af);
    enet_address_set_host(&addr, bind_addr.c_str());
    enet_address_set_port(&addr, port);

    // Maximum of 128 clients, which should be enough for anyone
    auto host = host_t {enet_host_create(af == IPV4 ? AF_INET : AF_INET6, &addr, 128, 0, 0, 0)};

    // Enable opportunistic QoS tagging (automatically disables if the network appears to drop tagged packets)
    enet_socket_set_option(host->socket, ENET_SOCKOPT_QOS, 1);

    return host;
  }

  /**
   * @brief Destroy an ENet host allocated by host_create().
   */
  void free_host(ENetHost *host) {
    std::for_each(host->peers, host->peers + host->peerCount, [](ENetPeer &peer_ref) {
      ENetPeer *peer = &peer_ref;

      if (peer) {
        enet_peer_disconnect_now(peer, 0);
      }
    });

    enet_host_destroy(host);
  }

  std::uint16_t map_port(int port) {
    // calculate the port from the config port
    auto mapped_port = (std::uint16_t) ((int) config::sunshine.port + port);

    // Ensure port is in the range of 1024-65535
    if (mapped_port < 1024 || mapped_port > 65535) {
      BOOST_LOG(warning) << "Port out of range: "sv << mapped_port;
    }

    return mapped_port;
  }

  /**
   * @brief Returns a string for use as the instance name for mDNS.
   * @param hostname The hostname to use for instance name generation.
   * @return Hostname-based instance name or "Sunshine" if hostname is invalid.
   */
  std::string mdns_instance_name(const std::string_view &hostname) {
    // Start with the unmodified hostname
    std::string instancename {hostname.data(), hostname.size()};

    // Truncate to 63 characters per RFC 6763 section 7.2.
    if (instancename.size() > 63) {
      instancename.resize(63);
    }

    for (auto i = 0; i < instancename.size(); i++) {
      // Replace any spaces with dashes
      if (instancename[i] == ' ') {
        instancename[i] = '-';
      } else if (!std::isalnum(instancename[i]) && instancename[i] != '-') {
        // Stop at the first invalid character
        instancename.resize(i);
        break;
      }
    }

    return !instancename.empty() ? instancename : "Sunshine";
  }
}  // namespace net
