#import <Foundation/Foundation.h>
#import "TailscaleState.h"
#include <assert.h>

int main(void) {
    @autoreleasepool {
        // URL validation
        assert(TailscaleIsValidAuthURLString(@"https://login.tailscale.com/a/12345"));
        assert(TailscaleIsValidAuthURLString(@"https://tailscale.com/login"));
        assert(!TailscaleIsValidAuthURLString(@"http://login.tailscale.com/a/12345"));
        assert(!TailscaleIsValidAuthURLString(@"https://evil-tailscale.com/a/12345"));
        assert(!TailscaleIsValidAuthURLString(@"https://tailscale.com.evil.org/login"));
        assert(!TailscaleIsValidAuthURLString(@"javascript:alert(1)"));
        assert(!TailscaleIsValidAuthURLString(@""));
        assert(!TailscaleIsValidAuthURLString(nil));

        // Loopback detection
        assert(TailscaleIsLoopbackAddress(@"127.0.0.1"));
        assert(TailscaleIsLoopbackAddress(@"127.0.0.1:47989"));
        assert(TailscaleIsLoopbackAddress(@"[::1]:47989"));
        assert(TailscaleIsLoopbackAddress(@"localhost:47989"));
        assert(!TailscaleIsLoopbackAddress(@"192.168.1.10:47989"));
        assert(!TailscaleIsLoopbackAddress(@"100.64.0.1"));
        assert(!TailscaleIsLoopbackAddress(nil));

        // Tailscale CGNAT (100.64.0.0/10) detection
        assert(TailscaleIsCGNATAddress(@"100.64.0.1"));
        assert(TailscaleIsCGNATAddress(@"100.127.255.254:47989"));
        assert(TailscaleIsCGNATAddress(@"100.100.50.10"));
        assert(!TailscaleIsCGNATAddress(@"100.63.255.255"));
        assert(!TailscaleIsCGNATAddress(@"100.128.0.1"));
        assert(!TailscaleIsCGNATAddress(@"192.168.1.10:47989"));
        assert(!TailscaleIsCGNATAddress(@"127.0.0.1:47989"));
        assert(!TailscaleIsCGNATAddress(nil));

        // Private LAN detection (excludes loopback, link-local 169.254.0.0/16, and 100.64.0.0/10 CGNAT)
        assert(TailscaleIsPrivateLANAddress(@"192.168.1.10:47989"));
        assert(TailscaleIsPrivateLANAddress(@"10.0.0.5"));
        assert(TailscaleIsPrivateLANAddress(@"172.16.0.1:47989"));
        assert(!TailscaleIsPrivateLANAddress(@"169.254.1.2"));
        assert(!TailscaleIsPrivateLANAddress(@"169.254.254.254:47989"));
        assert(TailscaleIsPrivateLANAddress(@"mac-studio.local:47989"));
        assert(!TailscaleIsPrivateLANAddress(@"127.0.0.1"));
        assert(!TailscaleIsPrivateLANAddress(@"127.0.0.1:47989"));
        assert(!TailscaleIsPrivateLANAddress(@"localhost:47989"));
        assert(!TailscaleIsPrivateLANAddress(@"100.64.1.9"));
        assert(!TailscaleIsPrivateLANAddress(@"100.100.1.9:47989"));
        assert(!TailscaleIsPrivateLANAddress(@"203.0.113.10:47989"));
        assert(!TailscaleIsPrivateLANAddress(@"[2001:db8::1]:47989"));
        assert(!TailscaleIsPrivateLANAddress(nil));

        // Hostname formatting (<deviceName>-sl-ios, DNS-safe ASCII lowercase, <= 63 chars)
        assert([TailscaleFormatHostname(@"Perry's iPhone 16 Pro") isEqualToString:@"perry-s-iphone-16-pro-sl-ios"]);
        assert([TailscaleFormatHostname(@"My-iPad.local") isEqualToString:@"my-ipad-sl-ios"]);
        assert([TailscaleFormatHostname(@"iPhone.LOCAL") isEqualToString:@"iphone-sl-ios"]);
        assert([TailscaleFormatHostname(@"我的手机") isEqualToString:@"sidelantern-sl-ios"]);
        assert([TailscaleFormatHostname(@"   ---  ") isEqualToString:@"sidelantern-sl-ios"]);
        assert([TailscaleFormatHostname(nil) isEqualToString:@"sidelantern-sl-ios"]);
        NSString *veryLong = TailscaleFormatHostname(@"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa");
        assert(veryLong.length == 63);
        assert([veryLong hasSuffix:@"-sl-ios"]);
        assert(![veryLong hasPrefix:@"-"]);

        // Malformed / empty JSON falls back to stopped
        TailscaleState *empty = [TailscaleState stateFromJSONString:nil];
        assert(empty.phase == TailscalePhaseStopped && empty.peers.count == 0);
        TailscaleState *bad = [TailscaleState stateFromJSONString:@"{not-json"];
        assert(bad.phase == TailscalePhaseStopped);

        // Full running state with sorting and authUrl validation
        NSString *json = @"{"
            "\"phase\":\"running\","
            "\"ip\":\"100.64.1.2\","
            "\"dnsName\":\"iphone.tailnet.ts.net.\","
            "\"hostname\":\"iphone-sl\","
            "\"authUrl\":\"https://login.tailscale.com/a/abc\","
            "\"targetIp\":\"100.64.1.9\","
            "\"targetBasePort\":47989,"
            "\"connectionMode\":\"direct\","
            "\"relay\":\"\","
            "\"error\":\"\","
            "\"peers\":["
                "{\"id\":\"3\",\"hostname\":\"other-box\",\"dnsName\":\"other.ts.net.\",\"ip\":\"100.64.1.5\",\"os\":\"linux\",\"online\":true,\"isSideLantern\":false,\"connectionMode\":\"relay\",\"relay\":\"hkg\"},"
                "{\"id\":\"2\",\"hostname\":\"mac-offline-sl-server\",\"dnsName\":\"mac-off.ts.net.\",\"ip\":\"100.64.1.8\",\"os\":\"macOS\",\"online\":false,\"isSideLantern\":true},"
                "{\"id\":\"1\",\"hostname\":\"mac-studio-sl-server\",\"dnsName\":\"mac.ts.net.\",\"ip\":\"100.64.1.9\",\"os\":\"macOS\",\"online\":true,\"isSideLantern\":true,\"connectionMode\":\"direct\",\"relay\":\"\"}"
            "]"
        "}";
        TailscaleState *state = [TailscaleState stateFromJSONString:json];
        assert(state.phase == TailscalePhaseRunning);
        assert([state.ip isEqualToString:@"100.64.1.2"]);
        assert([state.targetIp isEqualToString:@"100.64.1.9"]);
        assert(state.targetBasePort == 47989);
        assert([state.connectionMode isEqualToString:@"direct"]);
        assert([state.relay isEqualToString:@""]);
        assert([state.authUrl isEqualToString:@"https://login.tailscale.com/a/abc"]);
        assert(state.errorMessage == nil);
        assert(state.peers.count == 3);
        // Sorted: isSideLantern online first, then isSideLantern offline, then non-SideLantern
        assert([state.peers[0].hostname isEqualToString:@"mac-studio-sl-server"]);
        assert(state.peers[0].isSideLantern && state.peers[0].online);
        assert([state.peers[0].connectionMode isEqualToString:@"direct"]);
        assert([state.peers[0].relay isEqualToString:@""]);
        assert([state.peers[1].hostname isEqualToString:@"mac-offline-sl-server"]);
        assert(state.peers[1].isSideLantern && !state.peers[1].online);
        assert([state.peers[1].connectionMode isEqualToString:@"idle"]);
        assert([state.peers[1].relay isEqualToString:@""]);
        assert([state.peers[2].hostname isEqualToString:@"other-box"]);
        assert(!state.peers[2].isSideLantern);
        assert([state.peers[2].connectionMode isEqualToString:@"relay"]);
        assert([state.peers[2].relay isEqualToString:@"hkg"]);

        // Relay top-level state
        NSString *relayJson = @"{\"phase\":\"running\",\"targetIp\":\"100.64.1.5\",\"connectionMode\":\"relay\",\"relay\":\"tok\",\"peers\":[]}";
        TailscaleState *relayState = [TailscaleState stateFromJSONString:relayJson];
        assert([relayState.connectionMode isEqualToString:@"relay"]);
        assert([relayState.relay isEqualToString:@"tok"]);

        // Recovering phase parsing & phase transition helper
        NSString *recoveringJson = @"{\"phase\":\"recovering\",\"ip\":\"100.64.1.2\",\"targetIp\":\"100.64.1.9\",\"peers\":[]}";
        TailscaleState *recoveringState = [TailscaleState stateFromJSONString:recoveringJson];
        assert(recoveringState.phase == TailscalePhaseRecovering);
        assert([recoveringState.phaseString isEqualToString:@"recovering"]);
        assert([recoveringState.targetIp isEqualToString:@"100.64.1.9"]);

        TailscaleState *derivedRecovering = [state stateWithPhase:TailscalePhaseRecovering phaseString:@"recovering"];
        assert(derivedRecovering.phase == TailscalePhaseRecovering);
        assert([derivedRecovering.ip isEqualToString:@"100.64.1.2"]);
        assert([derivedRecovering.targetIp isEqualToString:@"100.64.1.9"]);
        assert(derivedRecovering.peers.count == 3);

        // Untrusted authUrl is stripped
        NSString *badAuthJson = @"{\"phase\":\"needs_login\",\"authUrl\":\"https://phishing.example.com/login\",\"error\":\"sign in\"}";
        TailscaleState *needsLogin = [TailscaleState stateFromJSONString:badAuthJson];
        assert(needsLogin.phase == TailscalePhaseNeedsLogin);
        assert(needsLogin.authUrl == nil);
        assert([needsLogin.errorMessage isEqualToString:@"sign in"]);

        // Peer basePort parsing (custom valid port, explicit default 47989, omitted legacy, out-of-range fallback)
        NSString *customPortJson = @"{\"phase\":\"running\",\"peers\":["
            @"{\"id\":\"p1\",\"hostname\":\"custom-sl-server\",\"ip\":\"100.64.2.1\",\"online\":true,\"isSideLantern\":true,\"basePort\":48989},"
            @"{\"id\":\"p2\",\"hostname\":\"legacy-sl-server\",\"ip\":\"100.64.2.2\",\"online\":true,\"isSideLantern\":true},"
            @"{\"id\":\"p3\",\"hostname\":\"badport-sl-server\",\"ip\":\"100.64.2.3\",\"online\":true,\"isSideLantern\":true,\"basePort\":80},"
            @"{\"id\":\"p4\",\"hostname\":\"reset-sl-server\",\"ip\":\"100.64.2.4\",\"online\":true,\"isSideLantern\":true,\"basePort\":47989}"
            @"]}";
        TailscaleState *customPortState = [TailscaleState stateFromJSONString:customPortJson];
        assert(customPortState.peers.count == 4);
        for (TailscalePeer *p in customPortState.peers) {
            if ([p.peerID isEqualToString:@"p1"]) {
                assert(p.basePort == 48989 && p.hasDiscoveredBasePort);
                assert([p resolvedBasePortWithFallback:47989] == 48989);
            } else if ([p.peerID isEqualToString:@"p2"]) {
                // Omitted basePort (legacy / tsnet-mobile-v0.3.0) preserves persisted binding
                assert(p.basePort == 47989 && !p.hasDiscoveredBasePort);
                assert([p resolvedBasePortWithFallback:48989] == 48989);
            } else if ([p.peerID isEqualToString:@"p3"]) {
                assert(p.basePort == 47989 && !p.hasDiscoveredBasePort);
                assert([p resolvedBasePortWithFallback:48989] == 48989);
            } else if ([p.peerID isEqualToString:@"p4"]) {
                // Explicitly advertised 47989 overrides stale 48989 persisted binding
                assert(p.basePort == 47989 && p.hasDiscoveredBasePort);
                assert([p resolvedBasePortWithFallback:48989] == 47989);
            }
        }

        puts("Tailscale state protocol checks passed");
    }
    return 0;
}
