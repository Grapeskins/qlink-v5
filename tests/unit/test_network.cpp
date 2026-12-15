/**
 * @file tests/unit/test_network.cpp
 * @brief Test src/network.*
 */

// test includes
#include "../tests_common.h"

// local includes
#include <src/network.h>

TEST(NetworkClassificationTest, DeducedNetworkListsPreserveAddressScopes) {
  EXPECT_EQ(net::from_address("127.0.0.1"), net::PC);
  EXPECT_EQ(net::from_address("192.168.1.2"), net::LAN);
  EXPECT_EQ(net::from_address("100.64.0.1"), net::LAN);
  EXPECT_EQ(net::from_address("169.254.1.2"), net::LAN);
  EXPECT_EQ(net::from_address("8.8.8.8"), net::WAN);
  EXPECT_EQ(net::from_address("::1"), net::PC);
  EXPECT_EQ(net::from_address("fc00::1"), net::LAN);
  EXPECT_EQ(net::from_address("fe80::1"), net::LAN);
  EXPECT_EQ(net::from_address("2001:4860:4860::8888"), net::WAN);
}

/**
 * @brief Loopback and documentation addresses retain their classification when mapped to IPv6.
 */
TEST(NetworkClassificationTest, ClassifiesMappedIpv4AddressesWithoutChangingSubsequentLookups) {
  for (const auto *address : {"127.0.0.1", "192.0.2.1", "198.51.100.2", "203.0.113.3"}) {
    const auto expected = net::from_address(address);
    EXPECT_EQ(net::from_address(std::string {"::ffff:"} + address), expected);
    EXPECT_EQ(net::from_address(address), expected);
  }
}

struct MdnsInstanceNameTest: BaseTest, testing::WithParamInterface<std::tuple<std::string, std::string>> {};

TEST_P(MdnsInstanceNameTest, Run) {
  auto [input, expected] = GetParam();
  ASSERT_EQ(net::mdns_instance_name(input), expected);
}

INSTANTIATE_TEST_SUITE_P(
  MdnsInstanceNameTests,
  MdnsInstanceNameTest,
  testing::Values(
    std::make_tuple("shortname-123", "shortname-123"),
    std::make_tuple("space 123", "space-123"),
    std::make_tuple("hostname.domain.test", "hostname"),
    std::make_tuple("&", "Sunshine"),
    std::make_tuple("", "Sunshine"),
    std::make_tuple("😁", "Sunshine"),
    std::make_tuple(std::string(128, 'a'), std::string(63, 'a'))
  )
);

/**
 * @brief Test fixture for bind_address tests with setup/teardown
 */
class BindAddressTest: public BaseTest {
protected:
  std::string original_bind_address;

  void SetUp() override {
    BaseTest::SetUp();
    // Save the original bind_address config
    original_bind_address = config::sunshine.bind_address;
  }

  void TearDown() override {
    // Restore the original bind_address config
    config::sunshine.bind_address = original_bind_address;
    BaseTest::TearDown();
  }
};

/**
 * @brief Test that get_bind_address returns wildcard when bind_address is not configured
 */
TEST_F(BindAddressTest, DefaultBehaviorIPv4) {
  // Clear bind_address to test the default behavior
  config::sunshine.bind_address = "";

  const auto bind_addr = net::get_bind_address(net::af_e::IPV4);
  ASSERT_EQ(bind_addr, "0.0.0.0");
}

/**
 * @brief Test that get_bind_address returns wildcard when bind_address is not configured (IPv6)
 */
TEST_F(BindAddressTest, DefaultBehaviorIPv6) {
  // Clear bind_address to test the default behavior
  config::sunshine.bind_address = "";

  const auto bind_addr = net::get_bind_address(net::af_e::BOTH);
  ASSERT_EQ(bind_addr, "::");
}

/**
 * @brief Test that an empty bind address preserves the configured address family.
 */
TEST_F(BindAddressTest, EmptyAddressPreservesConfiguredFamily) {
  config::sunshine.bind_address = "";

  EXPECT_EQ(net::get_effective_address_family(net::af_e::IPV4), net::af_e::IPV4);
  EXPECT_EQ(net::get_effective_address_family(net::af_e::BOTH), net::af_e::BOTH);
}

/**
 * @brief Test that an explicit IPv4 bind address selects an IPv4 socket.
 */
TEST_F(BindAddressTest, IPv4AddressSelectsIPv4Family) {
  config::sunshine.bind_address = "192.0.2.101";

  EXPECT_EQ(net::get_effective_address_family(net::af_e::IPV4), net::af_e::IPV4);
  EXPECT_EQ(net::get_effective_address_family(net::af_e::BOTH), net::af_e::IPV4);
}

/**
 * @brief Test that an explicit IPv6 bind address does not override the configured family.
 */
TEST_F(BindAddressTest, IPv6AddressPreservesConfiguredFamily) {
  config::sunshine.bind_address = "2001:db8::1";

  EXPECT_EQ(net::get_effective_address_family(net::af_e::IPV4), net::af_e::IPV4);
  EXPECT_EQ(net::get_effective_address_family(net::af_e::BOTH), net::af_e::BOTH);
}

/**
 * @brief Test that invalid bind addresses preserve the configured family for downstream error reporting.
 */
TEST_F(BindAddressTest, InvalidAddressPreservesConfiguredFamily) {
  config::sunshine.bind_address = "not-an-address";

  EXPECT_EQ(net::get_effective_address_family(net::af_e::IPV4), net::af_e::IPV4);
  EXPECT_EQ(net::get_effective_address_family(net::af_e::BOTH), net::af_e::BOTH);
}

/**
 * @brief Test that bind addresses are formatted for use as URL hosts.
 */
TEST_F(BindAddressTest, AddressFormatsAsUrlHost) {
  config::sunshine.bind_address = "";
  EXPECT_EQ(net::get_bind_address_url_host(), "localhost");

  config::sunshine.bind_address = "198.51.100.56";
  EXPECT_EQ(net::get_bind_address_url_host(), "198.51.100.56");

  config::sunshine.bind_address = "2001:db8::1";
  EXPECT_EQ(net::get_bind_address_url_host(), "[2001:db8::1]");

  config::sunshine.bind_address = "not-an-address";
  EXPECT_EQ(net::get_bind_address_url_host(), "not-an-address");
}

/**
 * @brief Test that get_bind_address returns configured IPv4 address
 */
TEST_F(BindAddressTest, ConfiguredIPv4Address) {
  // Set a specific IPv4 address
  config::sunshine.bind_address = "192.168.1.100";

  const auto bind_addr = net::get_bind_address(net::af_e::IPV4);
  ASSERT_EQ(bind_addr, "192.168.1.100");
}

/**
 * @brief Test that get_bind_address returns configured IPv6 address
 */
TEST_F(BindAddressTest, ConfiguredIPv6Address) {
  // Set a specific IPv6 address
  config::sunshine.bind_address = "::1";

  const auto bind_addr = net::get_bind_address(net::af_e::BOTH);
  ASSERT_EQ(bind_addr, "::1");
}

/**
 * @brief Test that get_bind_address returns configured address regardless of address family
 */
TEST_F(BindAddressTest, ConfiguredAddressOverridesFamily) {
  // Set a specific IPv6 address but request IPv4 family
  // The configured address should still be returned
  config::sunshine.bind_address = "2001:db8::1";

  const auto bind_addr = net::get_bind_address(net::af_e::IPV4);
  ASSERT_EQ(bind_addr, "2001:db8::1");
}

/**
 * @brief Test with loopback addresses
 */
TEST_F(BindAddressTest, LoopbackAddresses) {
  // Test IPv4 loopback
  config::sunshine.bind_address = "127.0.0.1";
  const auto bind_addr_v4 = net::get_bind_address(net::af_e::IPV4);
  ASSERT_EQ(bind_addr_v4, "127.0.0.1");

  // Test IPv6 loopback
  config::sunshine.bind_address = "::1";
  const auto bind_addr_v6 = net::get_bind_address(net::af_e::BOTH);
  ASSERT_EQ(bind_addr_v6, "::1");
}

/**
 * @brief Test with link-local addresses
 */
TEST_F(BindAddressTest, LinkLocalAddresses) {
  // Test IPv4 link-local
  config::sunshine.bind_address = "169.254.1.1";
  const auto bind_addr_v4 = net::get_bind_address(net::af_e::IPV4);
  ASSERT_EQ(bind_addr_v4, "169.254.1.1");

  // Test IPv6 link-local
  config::sunshine.bind_address = "fe80::1";
  const auto bind_addr_v6 = net::get_bind_address(net::af_e::BOTH);
  ASSERT_EQ(bind_addr_v6, "fe80::1");
}

/**
 * @brief Test that af_to_any_address_string still works correctly
 */
TEST_F(BindAddressTest, WildcardAddressFunction) {
  ASSERT_EQ(net::af_to_any_address_string(net::af_e::IPV4), "0.0.0.0");
  ASSERT_EQ(net::af_to_any_address_string(net::af_e::BOTH), "::");
}

/**
 * @brief Verify Tailscale CGNAT and ULA address range classification including boundary and mapped IPv6 addresses.
 */
TEST(NetworkEncryptionModeTest, ClassifiesTailscaleOverlayRanges) {
  namespace ip = boost::asio::ip;

  EXPECT_FALSE(net::is_tailscale_address(ip::make_address("100.63.255.255")));
  EXPECT_TRUE(net::is_tailscale_address(ip::make_address("100.64.0.0")));
  EXPECT_TRUE(net::is_tailscale_address(ip::make_address("100.64.0.10")));
  EXPECT_TRUE(net::is_tailscale_address(ip::make_address("100.127.255.255")));
  EXPECT_FALSE(net::is_tailscale_address(ip::make_address("100.128.0.0")));
  EXPECT_TRUE(net::is_tailscale_address(ip::make_address("::ffff:100.64.0.10")));
  EXPECT_FALSE(net::is_tailscale_address(ip::make_address("::ffff:192.168.1.2")));

  EXPECT_TRUE(net::is_tailscale_address(ip::make_address("fd7a:115c:a1e0::1")));
  EXPECT_TRUE(net::is_tailscale_address(ip::make_address("fd7a:115c:a1e0:ab12::42")));
  EXPECT_FALSE(net::is_tailscale_address(ip::make_address("fd7a:115c:a1e1::1")));
  EXPECT_FALSE(net::is_tailscale_address(ip::make_address("fc00::1")));
  EXPECT_FALSE(net::is_tailscale_address(ip::make_address("127.0.0.1")));
  EXPECT_FALSE(net::is_tailscale_address(ip::make_address("192.168.1.2")));
  EXPECT_FALSE(net::is_tailscale_address(ip::make_address("8.8.8.8")));
}

/**
 * @brief Verify external Tailscale peers avoid redundant encryption only when WAN encryption is opportunistic.
 */
TEST(NetworkEncryptionModeTest, HandlesTailscaleOpportunisticAndMandatoryEncryptionPolicies) {
  namespace ip = boost::asio::ip;

  const auto original_stream = config::stream;
  const auto restore_stream = util::fail_guard([original_stream]() {
    config::stream = original_stream;
  });

  const auto ts_v4 = ip::make_address("100.64.0.10");
  const auto ts_v4_mapped = ip::make_address("::ffff:100.100.100.100");
  const auto ts_v6 = ip::make_address("fd7a:115c:a1e0::1");
  const auto loopback = ip::make_address("127.0.0.1");
  const auto lan_v4 = ip::make_address("192.168.1.2");
  const auto lan_ula_v6 = ip::make_address("fc00::1");
  const auto public_v4 = ip::make_address("8.8.8.8");
  const auto public_v6 = ip::make_address("2001:4860:4860::8888");

  // Default policy: LAN never encrypts, WAN opportunistic -> Tailscale avoids redundant encryption, public WAN stays opportunistic.
  config::stream.lan_encryption_mode = config::ENCRYPTION_MODE_NEVER;
  config::stream.wan_encryption_mode = config::ENCRYPTION_MODE_OPPORTUNISTIC;
  EXPECT_EQ(net::encryption_mode_for_address(ts_v4), config::ENCRYPTION_MODE_NEVER);
  EXPECT_EQ(net::encryption_mode_for_address(ts_v4_mapped), config::ENCRYPTION_MODE_NEVER);
  EXPECT_EQ(net::encryption_mode_for_address(ts_v6), config::ENCRYPTION_MODE_NEVER);
  EXPECT_EQ(net::encryption_mode_for_address(loopback), config::ENCRYPTION_MODE_NEVER);
  EXPECT_EQ(net::encryption_mode_for_address(lan_v4), config::ENCRYPTION_MODE_NEVER);
  EXPECT_EQ(net::encryption_mode_for_address(lan_ula_v6), config::ENCRYPTION_MODE_NEVER);
  EXPECT_EQ(net::encryption_mode_for_address(public_v4), config::ENCRYPTION_MODE_OPPORTUNISTIC);
  EXPECT_EQ(net::encryption_mode_for_address(public_v6), config::ENCRYPTION_MODE_OPPORTUNISTIC);

  // Mandatory WAN policy: strictly enforced for external Tailscale peers and public WAN, while LAN/loopback still follow LAN policy.
  config::stream.lan_encryption_mode = config::ENCRYPTION_MODE_NEVER;
  config::stream.wan_encryption_mode = config::ENCRYPTION_MODE_MANDATORY;
  EXPECT_EQ(net::encryption_mode_for_address(ts_v4), config::ENCRYPTION_MODE_MANDATORY);
  EXPECT_EQ(net::encryption_mode_for_address(ts_v4_mapped), config::ENCRYPTION_MODE_MANDATORY);
  EXPECT_EQ(net::encryption_mode_for_address(ts_v6), config::ENCRYPTION_MODE_MANDATORY);
  EXPECT_EQ(net::encryption_mode_for_address(loopback), config::ENCRYPTION_MODE_NEVER);
  EXPECT_EQ(net::encryption_mode_for_address(lan_v4), config::ENCRYPTION_MODE_NEVER);
  EXPECT_EQ(net::encryption_mode_for_address(lan_ula_v6), config::ENCRYPTION_MODE_NEVER);
  EXPECT_EQ(net::encryption_mode_for_address(public_v4), config::ENCRYPTION_MODE_MANDATORY);
  EXPECT_EQ(net::encryption_mode_for_address(public_v6), config::ENCRYPTION_MODE_MANDATORY);

  // If LAN encryption itself is mandatory and WAN is opportunistic, Tailscale follows LAN encryption mode.
  config::stream.lan_encryption_mode = config::ENCRYPTION_MODE_MANDATORY;
  config::stream.wan_encryption_mode = config::ENCRYPTION_MODE_OPPORTUNISTIC;
  EXPECT_EQ(net::encryption_mode_for_address(ts_v4), config::ENCRYPTION_MODE_MANDATORY);
  EXPECT_EQ(net::encryption_mode_for_address(ts_v6), config::ENCRYPTION_MODE_MANDATORY);
  EXPECT_EQ(net::encryption_mode_for_address(public_v4), config::ENCRYPTION_MODE_OPPORTUNISTIC);

  // If WAN encryption is disabled, Tailscale also returns NEVER.
  config::stream.lan_encryption_mode = config::ENCRYPTION_MODE_MANDATORY;
  config::stream.wan_encryption_mode = config::ENCRYPTION_MODE_NEVER;
  EXPECT_EQ(net::encryption_mode_for_address(ts_v4), config::ENCRYPTION_MODE_NEVER);
  EXPECT_EQ(net::encryption_mode_for_address(ts_v6), config::ENCRYPTION_MODE_NEVER);
  EXPECT_EQ(net::encryption_mode_for_address(public_v4), config::ENCRYPTION_MODE_NEVER);
}

/**
 * @brief Verify dynamic overlay CIDR/IP registration and classification via is_encrypted_overlay_address().
 */
TEST(NetworkEncryptionModeTest, ClassifiesDynamicEncryptedOverlayCidrsAndAddresses) {
  namespace ip = boost::asio::ip;

  const auto original_stream = config::stream;
  const auto cleanup = util::fail_guard([original_stream]() {
    net::set_overlay_networks({});
    config::stream = original_stream;
  });

  EXPECT_TRUE(net::is_valid_ip_or_cidr("10.126.126.1"));
  EXPECT_TRUE(net::is_valid_ip_or_cidr("10.126.126.0/24"));
  EXPECT_TRUE(net::is_valid_ip_or_cidr("fd12:3456:789a::/48"));
  EXPECT_FALSE(net::is_valid_ip_or_cidr(""));
  EXPECT_FALSE(net::is_valid_ip_or_cidr("not-an-ip"));
  EXPECT_FALSE(net::is_valid_ip_or_cidr("10.126.126.0/33"));
  EXPECT_FALSE(net::is_valid_ip_or_cidr("0.0.0.0/0"));
  EXPECT_FALSE(net::is_valid_ip_or_cidr("::/0"));

  // /0 catch-all CIDRs must never be accepted or disable opportunistic encryption globally.
  net::set_overlay_networks({"0.0.0.0/0", "::/0"});
  EXPECT_FALSE(net::is_encrypted_overlay_address(ip::make_address("8.8.8.8")));
  EXPECT_FALSE(net::is_encrypted_overlay_address(ip::make_address("2001:4860:4860::8888")));
  net::set_overlay_networks({});

  // Built-in Tailscale ranges always match even with no dynamic overlay networks registered.
  EXPECT_TRUE(net::is_encrypted_overlay_address(ip::make_address("100.64.0.10")));
  EXPECT_FALSE(net::is_encrypted_overlay_address(ip::make_address("10.126.126.5")));
  EXPECT_FALSE(net::is_encrypted_overlay_address(ip::make_address("fd12:3456:789a::42")));

  net::set_overlay_networks({"10.126.126.0/24", "198.18.0.5", "fd12:3456:789a::/48"});

  EXPECT_TRUE(net::is_encrypted_overlay_address(ip::make_address("10.126.126.1")));
  EXPECT_TRUE(net::is_encrypted_overlay_address(ip::make_address("10.126.126.254")));
  EXPECT_TRUE(net::is_encrypted_overlay_address(ip::make_address("::ffff:10.126.126.42")));
  EXPECT_FALSE(net::is_encrypted_overlay_address(ip::make_address("10.126.127.1")));
  EXPECT_TRUE(net::is_encrypted_overlay_address(ip::make_address("198.18.0.5")));
  EXPECT_FALSE(net::is_encrypted_overlay_address(ip::make_address("198.18.0.6")));
  EXPECT_TRUE(net::is_encrypted_overlay_address(ip::make_address("fd12:3456:789a::42")));
  EXPECT_FALSE(net::is_encrypted_overlay_address(ip::make_address("fd12:3456:789b::42")));

  config::stream.lan_encryption_mode = config::ENCRYPTION_MODE_NEVER;
  config::stream.wan_encryption_mode = config::ENCRYPTION_MODE_OPPORTUNISTIC;
  EXPECT_EQ(net::encryption_mode_for_address(ip::make_address("198.18.0.5")), config::ENCRYPTION_MODE_NEVER);
  EXPECT_EQ(net::encryption_mode_for_address(ip::make_address("198.18.0.6")), config::ENCRYPTION_MODE_OPPORTUNISTIC);

  config::stream.wan_encryption_mode = config::ENCRYPTION_MODE_MANDATORY;
  EXPECT_EQ(net::encryption_mode_for_address(ip::make_address("198.18.0.5")), config::ENCRYPTION_MODE_MANDATORY);
}
