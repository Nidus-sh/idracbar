<img src="assets/icon.svg" width="64" height="64" alt="">

# iDRACBar

A macOS menu bar app for controlling a Dell PowerEdge server through its iDRAC over IPMI. It runs as a menu bar item only, with no Dock icon.

- **Power:** shows whether the server is on or off and offers Power On, Graceful Shutdown, and Force Off. Both shutdown actions ask for confirmation first.
- **Fans:** switches between Auto and Manual mode. In Manual mode a slider sets the speed from 15% to 100%, with a default of 30%.
- **Sensors:** shows fan RPM and inlet, CPU, and exhaust temperatures. A warning appears when the inlet or CPU temperature goes over a threshold you set (70 °C by default).
- **Updates:** status and sensors refresh every 15 seconds and each time you open the menu.

Requires macOS 13 Ventura or later. The app uses no third-party Swift packages. It runs commands through the `ipmitool` command-line tool.

There's also an **iOS/iPadOS app** (`iDRACMobile`) with the same power, fan, and sensor controls. It talks IPMI directly, so it doesn't need ipmitool. See [iOS app](#ios-app).

> [!WARNING]
> Manual fan control turns off the iDRAC's thermal protection. If the fans spin too slowly, the hardware can overheat. If the app crashes or is force-quit while the fans are in Manual mode, **they stay at that fixed speed**. See [Safety](#safety).

---

## Setup

### 1. Install ipmitool

```sh
brew install ipmitool
```

The app looks for `/opt/homebrew/bin/ipmitool` (Apple silicon) first, then `/usr/local/bin/ipmitool` (Intel).

### 2. Enable IPMI over LAN in the iDRAC

**iDRAC 9 (14th gen and later):**
1. Log in to the iDRAC web interface.
2. Go to **iDRAC Settings → Connectivity → Network → IPMI Settings**.
3. Check **Enable IPMI Over LAN**, set **Channel Privilege Level Limit** to **Administrator**, and leave **Encryption Key** at its default (all zeros) unless you've changed it.
4. Click **Apply**.

**iDRAC 7/8 (12th/13th gen):** go to **iDRAC Settings → Network → IPMI Settings**, and follow the same steps.

**From the command line instead (racadm):**
```sh
racadm set iDRAC.IPMILan.Enable 1
racadm set iDRAC.IPMILan.PrivLimit 4      # 4 = Administrator
```

The iDRAC user also needs **IPMI LAN privilege: Administrator**. Check this under **iDRAC Settings → Users**. Changing fan settings requires Administrator. Reading status works with Operator.

Test the connection from Terminal before using the app:

```sh
read -s IPMI_PASSWORD && export IPMI_PASSWORD
ipmitool -I lanplus -H 192.168.1.120 -U root -E chassis power status
ipmitool -I lanplus -H 192.168.1.120 -U root -E sdr type Temperature
```

### 3. Build and run

1. Open `iDRACBar.xcodeproj` in Xcode (16 or later).
2. Select the **iDRACBar** scheme and press **⌘R**.

You can also build from the command line:
```sh
xcodebuild -project iDRACBar.xcodeproj -scheme iDRACBar -configuration Release build
```

The project signs ad hoc ("Sign to Run Locally"). If you'd rather sign with your own team, choose it under **Signing & Capabilities**. App Sandbox is turned off on purpose: a sandboxed app can't run `/opt/homebrew/bin/ipmitool`.

### 4. Configure

Click the menu bar icon, then click **Settings…**. Enter the iDRAC host or IP, the username, and the password, then click **Test Connection**. When the test succeeds, click **Save**. The password goes into your login Keychain (service `iDRACBar.ipmi`). The host, username, and warning threshold go into UserDefaults.

After an ad-hoc-signed rebuild, macOS may ask whether iDRACBar can access its Keychain item. Click **Always Allow**.

---

## Connecting over Tailscale

The iDRAC can't run Tailscale itself, so the Mac reaches it through a **subnet router**: another device on the server's network that runs Tailscale and forwards traffic to that network. IPMI uses **UDP port 623**, which a subnet route carries without any extra setup.

1. On a machine on the iDRAC's LAN (a Raspberry Pi, a NAS, a VM, or the server's own OS if it can reach the iDRAC's network), turn on IP forwarding and advertise the subnet:
   ```sh
   # Linux: enable forwarding first (see Tailscale's subnet-router docs)
   echo 'net.ipv4.ip_forward = 1' | sudo tee -a /etc/sysctl.d/99-tailscale.conf
   sudo sysctl -p /etc/sysctl.d/99-tailscale.conf
   sudo tailscale up --advertise-routes=192.168.1.0/24
   ```
2. In the Tailscale admin console, open that machine's **Edit route settings…** and approve the route.
3. On the Mac, accept subnet routes: in the Tailscale menu, turn on **Use Tailscale subnets**, or run `tailscale up --accept-routes`.
4. If you use Tailscale ACLs or grants, allow your Mac to reach `192.168.1.0/24` on **udp:623**.
5. In iDRACBar's Settings, enter the iDRAC's **LAN IP** (for example `192.168.1.120`). MagicDNS names won't work here, because they only cover machines running Tailscale.

To check it, run the `ipmitool … chassis power status` command above from the Mac. If it times out, the route isn't working yet. Check that the route is approved, that the Mac accepts routes, and that the router's firewall forwards traffic.

---

## Safety

- **Minimum floor:** the app never sends a fan speed below `FanController.minimumFanPercent` (15%). Every speed command is clamped to it, whatever the slider shows.
- **Debounced writes:** the speed is sent only after you release the slider, and only after a short pause (`applyDebounce`, 350 ms), so dragging doesn't send a burst of IPMI commands.
- **Auto on quit:** when you click **Quit**, or the app gets SIGTERM/SIGINT, it sends `raw 0x30 0x30 0x01 0x01` to restore automatic thermal control before it exits.
- **Auto on launch:** at launch, and whenever you save new connection settings, the app sends the restore command. This makes the display match the hardware, and it fixes a server that an earlier crash left in Manual mode.
- **Temperature warning:** when the inlet or CPU temperature is above the threshold set in Settings, the menu shows a warning and a **Switch to Auto** button. The menu bar icon also changes to a warning triangle.

**If the app crashes or is force-quit (SIGKILL) while the fans are in Manual mode, nothing restores Auto.** Relaunch the app, which restores Auto at launch, or run:
```sh
ipmitool -I lanplus -H <host> -U <user> -E raw 0x30 0x30 0x01 0x01
```
or reboot the server or reset the iDRAC.

### Firmware compatibility

The `raw 0x30 0x30 …` fan commands are Dell OEM extensions. They work on 12th- and 13th-gen servers (iDRAC 7/8), and on iDRAC 9 firmware older than 3.34.34.34. Later iDRAC 9 firmware is widely reported to reject them. If yours does, the menu shows the error from ipmitool, and power control and sensor readings still work.

---

## iOS app

The `iDRACMobile` target is an iPhone and iPad app (iOS 17 or later) with the same features as the menu bar app: power state and actions (shutdowns ask for confirmation), Auto/Manual fan control with the same 15% floor and debounced slider, fan RPM, temperatures, and the over-temperature warning. Pull down to refresh. It also polls every 15 seconds while it's open.

iOS apps can't run `ipmitool`, so the app includes its own IPMI 2.0 (RMCP+) client in `iDRACMobile/IPMI/`. It uses the same cipher suite as `ipmitool -I lanplus` (suite 3: RAKP-HMAC-SHA1, HMAC-SHA1-96, AES-CBC-128) over UDP port 623, so the iDRAC setup in [step 2](#2-enable-ipmi-over-lan-in-the-idrac) applies unchanged. The sensor list is read from the iDRAC's SDR repository on the first refresh (this takes a few seconds) and is reused after that.

**Build and run:** select the **iDRACMobile** scheme, pick a simulator or your device, and press **⌘R**. To install on a real iPhone, choose your team under **Signing & Capabilities** first. The first time the app connects, iOS asks for **Local Network** access. Allow it, or the app can't reach an iDRAC on your LAN.

**Settings:** tap the gear icon. The host field accepts `host`, `host:port`, or `[ipv6]:port`. The password is stored in the iOS Keychain. To use the app away from home, connect the phone to Tailscale with **Use Tailscale subnets** turned on (see [Connecting over Tailscale](#connecting-over-tailscale)).

### Fan safety on iOS

On iOS, **a manual fan speed is permanent by default.** It stays in place after you leave or close the app, until you switch back to Auto. The app remembers the speed, since IPMI can't read the fan mode back, and shows it at the next launch. It also re-sends the speed at launch and whenever the app returns to the foreground, because an iDRAC reset or reboot quietly puts the fans back on Auto.

**While the app is closed, nothing watches temperatures and the iDRAC's thermal protection stays off.** The temperature warning only appears while the app is open. To have the fans go back to Auto whenever you leave the app instead, turn on **Settings → Return fans to Auto when leaving the app**. The Mac app is unchanged: it restores Auto on quit.

---

## Project layout

Code shared by both apps is in `Shared/`. Mac-only code is in `iDRACBar/`, and iOS-only code is in `iDRACMobile/`. Each app has its own `IDRACClient` with the same API, so the shared controllers work with either one.

| File | Role |
| --- | --- |
| `Shared/IDRACConfig.swift` | Connection details, and `IDRACError` with its readable error hints. |
| `Shared/AppModel.swift` | Coordinates the controllers and the 15-second poll. |
| `Shared/AppSettings.swift` | UserDefaults keys and loading the saved config. |
| `iDRACBar/IDRACClient.swift` | Runs `ipmitool` with `Process` on a serial background queue. Passes the password in `IPMI_PASSWORD` with `-E`, enforces a timeout, and turns stderr into readable errors. |
| `Shared/PowerController.swift` | Power status polling and the On, Soft, and Off actions. |
| `Shared/FanController.swift` | Fan mode, debounced speed control, the minimum-speed floor, and the SDR parser for fan and temperature readings. |
| `Shared/KeychainStore.swift` | Saves and reads the password in the Keychain. |
| `iDRACBar/SettingsView.swift` | The Settings window and Test Connection. |
| `iDRACBar/MenuContentView.swift` | The menu bar window UI. |
| `iDRACBar/iDRACBarApp.swift` | App entry point and the app delegate (restores Auto on quit). |
| `iDRACMobile/IDRACClient.swift` | iOS client. Accepts the same ipmitool-style commands and returns ipmitool-style output, using the native IPMI client. |
| `iDRACMobile/IPMI/RMCPPlusSession.swift` | IPMI 2.0 RMCP+ session: Open Session, RAKP 1–4, AES-encrypted and HMAC-signed messages, retries. |
| `iDRACMobile/IPMI/SensorRepository.swift` | Walks the SDR repository, reads sensors, and converts raw readings. |
| `iDRACMobile/IPMI/UDPSocket.swift` | Connected UDP socket with deadline-based receive. |
| `iDRACMobile/ContentView.swift`, `MobileSettingsView.swift` | iOS UI. |
| `iDRACMobile/iDRACMobileApp.swift` | iOS entry point and background fan safety (`FanLifecycle`). |

Created in [T3 Code](https://t3.codes).
