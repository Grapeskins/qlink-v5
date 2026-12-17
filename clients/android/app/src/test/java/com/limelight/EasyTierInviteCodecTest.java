package com.limelight;

import com.limelight.easytier.EasyTierInviteCodec;

import org.junit.Test;

import java.nio.charset.StandardCharsets;
import java.util.Arrays;
import java.util.Collections;
import java.util.List;

import static org.junit.Assert.assertArrayEquals;
import static org.junit.Assert.assertEquals;
import static org.junit.Assert.assertTrue;
import static org.junit.Assert.fail;

public class EasyTierInviteCodecTest {

    @Test
    public void roundtripEncodeAndDecodeSupportsIpv4HostnameAndIpv6() {
        List<String> peers = Arrays.asList(
                "tcp://node.example.com:11010",
                "udp://198.51.100.25:11010",
                "tcp://[240e:1234::1]:11010",
                "udp://[::ffff:192.0.2.128]:22020"
        );
        String token = EasyTierInviteCodec.encode("sl-a8f39c12e4b01234", "k9P2mX7vQ4rL8wN1zT6yB3cF5hJ0dE2g", peers);
        assertTrue(token.startsWith(EasyTierInviteCodec.PREFIX));

        EasyTierInviteCodec.InvitePayload decoded = EasyTierInviteCodec.decode(token);
        assertEquals("sl-a8f39c12e4b01234", decoded.networkName);
        assertEquals("k9P2mX7vQ4rL8wN1zT6yB3cF5hJ0dE2g", decoded.networkSecret);
        assertEquals(peers, decoded.peers);
    }

    @Test
    public void decodesDesktopM1TokenWithoutExplicitVersionField() {
        // Exact JSON format emitted by desktop/lib/easytier.cjs encodeInviteToken:
        // {"n":"sl-0123456789abcdef","s":"00112233445566778899aabbccddeeff","p":["tcp://my-node.example.com:11010","udp://[240e:1234::1]:11010"]}
        String desktopJson = "{\"n\":\"sl-0123456789abcdef\",\"s\":\"00112233445566778899aabbccddeeff\","
                + "\"p\":[\"tcp://my-node.example.com:11010\",\"udp://[240e:1234::1]:11010\"]}";
        String desktopToken = EasyTierInviteCodec.PREFIX
                + EasyTierInviteCodec.base64UrlEncode(desktopJson.getBytes(StandardCharsets.UTF_8));

        EasyTierInviteCodec.InvitePayload decoded = EasyTierInviteCodec.decode(desktopToken);
        assertEquals("sl-0123456789abcdef", decoded.networkName);
        assertEquals("00112233445566778899aabbccddeeff", decoded.networkSecret);
        assertEquals(Arrays.asList("tcp://my-node.example.com:11010", "udp://[240e:1234::1]:11010"), decoded.peers);
    }

    @Test
    public void pureJavaBase64UrlHandlesAllPaddingBoundariesAndUrlSafeChars() {
        byte[][] vectors = new byte[][]{
                new byte[]{0x00},
                new byte[]{(byte) 0xfb, (byte) 0xff},
                new byte[]{(byte) 0xfb, (byte) 0xef, (byte) 0xbe},
                "hello world!".getBytes(StandardCharsets.UTF_8),
                "SideLantern-自带节点-EasyTier".getBytes(StandardCharsets.UTF_8)
        };
        for (byte[] v : vectors) {
            String enc = EasyTierInviteCodec.base64UrlEncode(v);
            assertTrue("Must not contain + / =", !enc.contains("+") && !enc.contains("/") && !enc.contains("="));
            byte[] dec = EasyTierInviteCodec.base64UrlDecode(enc);
            assertArrayEquals(v, dec);
        }
    }

    @Test
    public void validatesPeerUrlsAndRejectsUnsupportedSchemesOrMalformedHosts() {
        assertEquals("tcp://1.2.3.4:1", EasyTierInviteCodec.validatePeerUrl("  TCP://1.2.3.4:1  "));
        assertEquals("udp://relay-1.my.home:65535", EasyTierInviteCodec.validatePeerUrl("UDP://relay-1.my.home:65535"));
        assertEquals("tcp://[::1]:11010", EasyTierInviteCodec.validatePeerUrl("tcp://[::1]:11010"));
        assertEquals("udp://[2001:db8:85a3::8a2e:370:7334]:11010",
                EasyTierInviteCodec.validatePeerUrl("udp://[2001:db8:85a3::8a2e:370:7334]:11010"));

        String[] invalid = new String[]{
                "",
                "   ",
                "quic://node.example.com:11012",
                "ws://node.example.com:11011",
                "wss://node.example.com:11011",
                "http://node.example.com:11010",
                "https://node.example.com:11010",
                "tcp://node.example.com",
                "tcp://:11010",
                "tcp://node.example.com:0",
                "tcp://node.example.com:65536",
                "tcp://node.example.com:-1",
                "tcp://240e:1234::1:11010",
                "tcp://[bad-ipv6]:11010",
                "tcp://[2001:db8::1::2]:11010",
                "tcp://[2001:db8:::1]:11010",
                "tcp://[240e:1234::1]",
                "tcp://999.1.1.1:11010",
                "tcp://user@node.example.com:11010",
                "tcp://node.example.com:11010/path"
        };
        for (String bad : invalid) {
            try {
                EasyTierInviteCodec.validatePeerUrl(bad);
                fail("Expected IllegalArgumentException for invalid peer URL: " + bad);
            } catch (IllegalArgumentException expected) {
                // expected
            }
        }
    }

    @Test
    public void validatesUncompressedIpv4MappedIpv6PeerUrls() {
        assertEquals("tcp://[0:0:0:0:0:ffff:192.0.2.128]:11010",
                EasyTierInviteCodec.validatePeerUrl("tcp://[0:0:0:0:0:ffff:192.0.2.128]:11010"));
        assertEquals("udp://[0:0:0:0:0:0:192.0.2.128]:22020",
                EasyTierInviteCodec.validatePeerUrl("udp://[0:0:0:0:0:0:192.0.2.128]:22020"));

        String[] invalidIpv4Mapped = new String[]{
                "tcp://[0:0:0:0:ffff:192.0.2.128]:11010",       // only 7 groups
                "tcp://[0:0:0:0:0:0:ffff:192.0.2.128]:11010",   // 9 groups
                "tcp://[192.0.2.128:0:0:0:0:0:ffff]:11010",     // IPv4 not in tail position
                "tcp://[0:0:0:0:0:ffff:999.0.2.128]:11010"      // invalid IPv4 octet
        };
        for (String bad : invalidIpv4Mapped) {
            try {
                EasyTierInviteCodec.validatePeerUrl(bad);
                fail("Expected IllegalArgumentException for invalid IPv4-mapped IPv6 URL: " + bad);
            } catch (IllegalArgumentException expected) {
                // expected
            }
        }
    }

    @Test
    public void parsePeersTextDeduplicatesAndIgnoresBlankLines() {
        List<String> parsed = EasyTierInviteCodec.parsePeersText(
                "\n tcp://a.example.com:11010 , udp://[240e::1]:11010\n\ntcp://a.example.com:11010\r\n");
        assertEquals(Arrays.asList("tcp://a.example.com:11010", "udp://[240e::1]:11010"), parsed);
    }

    @Test
    public void rejectsMalformedInviteTokens() {
        String wrongVersionJson = "{\"v\":2,\"n\":\"sl-abc\",\"s\":\"secret\",\"p\":[\"tcp://a.com:11010\"]}";
        String wrongVersionToken = EasyTierInviteCodec.PREFIX
                + EasyTierInviteCodec.base64UrlEncode(wrongVersionJson.getBytes(StandardCharsets.UTF_8));

        String emptyPeersJson = "{\"v\":1,\"n\":\"sl-abc\",\"s\":\"secret\",\"p\":[]}";
        String emptyPeersToken = EasyTierInviteCodec.PREFIX
                + EasyTierInviteCodec.base64UrlEncode(emptyPeersJson.getBytes(StandardCharsets.UTF_8));

        String controlCharJson = "{\"v\":1,\"n\":\"sl-abc\\u0007\",\"s\":\"secret\",\"p\":[\"tcp://a.com:11010\"]}";
        String controlCharToken = EasyTierInviteCodec.PREFIX
                + EasyTierInviteCodec.base64UrlEncode(controlCharJson.getBytes(StandardCharsets.UTF_8));

        String[] badTokens = new String[]{
                null,
                "",
                "http://v1/abc",
                EasyTierInviteCodec.PREFIX,
                EasyTierInviteCodec.PREFIX + "not-valid-base64!!!",
                EasyTierInviteCodec.PREFIX + EasyTierInviteCodec.base64UrlEncode("not json".getBytes(StandardCharsets.UTF_8)),
                wrongVersionToken,
                emptyPeersToken,
                controlCharToken
        };
        for (String bad : badTokens) {
            try {
                EasyTierInviteCodec.decode(bad);
                fail("Expected IllegalArgumentException for malformed token: " + bad);
            } catch (IllegalArgumentException expected) {
                // expected
            }
        }

        try {
            EasyTierInviteCodec.encode("sl-abc", "secret", Collections.emptyList());
            fail("Expected encode with empty peers to throw");
        } catch (IllegalArgumentException expected) {
            // expected
        }
    }
}
