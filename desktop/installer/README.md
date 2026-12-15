# SideLantern Windows installer

The installer stages an AMD64 Electron distribution and a Sunshine engine into
a new directory chosen during Setup. The default is `%ProgramFiles%\SideLantern`.
Use a Windows build of this fork for the release
candidate. A copy of upstream Sunshine is useful for verifying the package
layout and lacks the fork's live session and display endpoints.
The Electron interface uses the engine's local management API. The installer
packages the engine's capture resources and default app entries.

## Build

Build on Windows x64 with the .NET Framework compiler available. Supply the
portable Electron version pinned in [package.json](../package.json), the
engine installation staging directory containing `sunshine.exe` and
`assets\apps.json`, and the NSIS compiler path. By default the script builds
the service from [desktop/native/service](../native/service). Supply
[rcedit 2.0.0](https://github.com/electron/rcedit/releases/tag/v2.0.0) to embed
the SideLantern icon and version metadata (`ProductName`, `FileDescription`,
`CompanyName`, `OriginalFilename`) in the Electron executable. The stock
Electron executable is Authenticode-signed by GitHub, Inc.; rcedit rebuilds
the resource section without preserving that signature, and this repository
has no Windows code-signing step, so the staged `SideLantern.exe` has no valid
Authenticode publisher.
Windows Firewall alerts read the executable's `FileDescription` and
`CompanyName`, so they show SideLantern as both the app and publisher. If
release signing is added later, sign after rcedit.

```powershell
.\desktop\installer\build.ps1 `
    -ElectronDirectory E:\tools\electron-win32-x64 `
    -EngineDirectory E:\build\sunshine-stage `
    -Makensis E:\tools\nsis\makensis.exe `
    -ResourceEditor E:\tools\rcedit-x64.exe `
    -OutputDirectory E:\build\side-lantern `
    -ViGEmBusInstaller E:\tools\ViGEmBus_1.22.0_x64_x86_arm64.exe `
    -VirtualDisplayArchive E:\tools\VirtualDisplayDriver-x86.Driver.Only.zip `
    -VirtualDisplayLicense E:\tools\MttVDD-25.7.23-LICENSE
```

`-ServiceExecutable` can supply a prebuilt AMD64 service. `-KeepStaging`
keeps the extracted staging tree for package inspection.
`-WithoutViGEmBus` produces a gamepad-free packaging test. The default
installer option installs the verified official ViGEmBus 1.22.0 installer if
the driver is absent. Compatible installed ViGEmBus 1.17 or later is reused.
Setup detects the driver before displaying the component list. Only a missing
driver is selected by default. A compatible copy is marked for reuse. An
existing driver of unknown or incompatible version is left in place.
[ViGEmBus release](https://github.com/nefarius/ViGEmBus/releases/tag/v1.22.0) ·
[Published hash and installer switches](https://github.com/microsoft/winget-pkgs/blob/master/manifests/v/ViGEm/ViGEmBus/1.22.0/ViGEm.ViGEmBus.installer.yaml)

Pass the official `VirtualDisplayDriver-x86.Driver.Only.zip` archive and the
license from **25.7.23** to include the AMD64 MttVDD virtual display component.
The builder verifies both digests and the catalog signature, and stages the
preset `vdd_settings.xml` (common desktop, laptop, tablet, ultrawide
resolutions, 60–165 Hz refresh rates, and 10-bit HDR10 support). On fresh
systems without MttVDD, the component is checked by default and writes
`C:\VirtualDisplayDriver\vdd_settings.xml` before driver installation only if
no existing `vdd_settings.xml` or `option.txt` is present at either
`HKLM\SOFTWARE\MikeTheTech\VirtualDisplayDriver\VDDPATH` or
`C:\VirtualDisplayDriver`. When an existing MttVDD adapter is already present,
Setup marks it for reuse and leaves both the driver and any existing
configuration untouched.
[MttVDD release](https://github.com/VirtualDrivers/Virtual-Display-Driver/releases/tag/25.7.23) ·
[Driver license](https://github.com/VirtualDrivers/Virtual-Display-Driver/blob/25.7.23/LICENSE)

## Behavior and verification

- Start Setup from the desktop account that will use SideLantern. Setup registers
  demand-start `SideLanternService` and grants that account service start and
  status access. Setup leaves the service stopped, so SideLantern can start it
  under its own lifetime management at first launch.
- Choose a new or empty folder on a fixed local NTFS drive (outside
  `C:\Windows`). `%ProgramFiles%\SideLantern` is the default, and custom folders
  on other drives (such as `D:\SideLantern` or `D:\Apps\SideLantern`) are
  accepted as long as no path segment uses junctions, links, or mount points.
  Setup locks down the installation directory's own ACLs (`Administrators` and
  `SYSTEM` full control, `Users` read-and-execute) so regular users cannot
  modify the installed binaries.
- The Finish page includes a **Launch SideLantern** checkbox (checked by
  default). When selected, Setup launches `SideLantern.exe` de-elevated under
  the interactive desktop shell user's token and environment via
  `SetupSupport.exe launch-app` so `SideLanternService` accepts the connection.
  Silent installs (`/S`) and installs requiring a reboot do not auto-launch
  the app.
- Setup allows inbound LAN and Internet traffic to the SideLantern engine on
  TCP 47984, 47989, 48010 and UDP 47998–48000, 48002 across Windows network
  profiles. Pairing is still required for streaming. The management port 47990
  stays local to the host. With a public IPv4 address on a NAT router, forward
  the streaming ports to the PC's LAN address. UPnP starts disabled.
- Setup creates a program-scoped inbound rule `SideLantern-Desktop-In-UDP-5353`
  for `SideLantern.exe` on UDP 5353 (the desktop app's LAN mDNS discovery
  socket) on Domain and Private profiles from `LocalSubnet` only, plus
  `SideLantern-Desktop-Block-Public-UDP-5353` on the Public profile. The
  explicit rules prevent Windows Firewall's first-launch alert on every
  profile without allowing LAN discovery traffic on untrusted Public networks.
  Upgrade verifies and reuses owned rules, install failure rolls back newly
  created rules, and uninstall removes them.
- Setup owns the SideLantern service and firewall rules it creates. Exit
  Sunshine yourself when you intend to switch hosts on the default streaming
  ports.
- Running a newer SideLantern Setup over an existing registered installation
  updates it in place: Setup verifies the protected install folder, stops the
  running SideLantern service and app processes, replaces the staged binaries,
  refreshes the service and firewall registration, and keeps user settings and
  shared drivers intact. Uninstall checks the service and firewall ownership,
  removes only staged program paths and keeps the per-user profile and shared
  drivers.
- The virtual display component registers a Windows virtual monitor adapter and
  provisions a default `C:\VirtualDisplayDriver\vdd_settings.xml` only on fresh
  systems without an existing MttVDD driver or config. Once installed,
  SideLantern can enable, disable, and change the virtual display's resolution
  and refresh rate from the Virtual display tab while keeping the primary
  display as the default Moonlight streaming source. Uninstall removes only
  staged copies under `$INSTDIR\resources\vdd-driver` and preserves both the
  shared MttVDD driver and `C:\VirtualDisplayDriver\vdd_settings.xml`.
- Inspect a different MttVDD candidate without bundling it by passing
  `-VirtualDisplayDirectory` and `-SignTool`.
- Build the candidate and inspect the staged programs and media assets.
  Installer compilation alone verifies the payload layout. Perform
  install, default component selection, standard-user start/stop, uninstall
  and reinstall checks on a disposable x64 Windows system before distribution.
  Release signing and distribution verification are separate release steps.
- To verify the default firewall rules without applying them, compile
  [SetupFirewallTest.cs](../test/SetupFirewallTest.cs) with the x64 .NET
  Framework compiler and reference `Microsoft.CSharp.dll`. Run the test with the
  staged `payload\resources\SetupSupport.exe` as its argument. The test checks
  the streaming, tsnet, and desktop LAN discovery allow/block rules.
