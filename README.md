# ScreenRobin

**Every screen within reach.**

A remote desktop client for Windows, macOS, Linux, iPhone, iPad and Android. Keep computers, SSH terminals, [Proxmox VE consoles](#connect-to-proxmox-ve), Hermes Agent Screens, [OpenClaw](#connect-with-openclaw) and [Agent Zero](#connect-with-agent-zero) in one library. The library starts empty.

### Upgrading from Hermes Screens

Close the old app and install ScreenRobin under the same user account. Your library and pairings carry over. On Windows, the first launch moves the old profile to the new name and leaves an existing ScreenRobin profile untouched. If you used **Open at login** on Windows or Linux, turn it on again in ScreenRobin to update the launch path.

## Host a screen from the same app

Hosting starts only when you choose **Start hosting**. No Hermes server or user account is required.

### Get help over the internet

1. On the device that needs help, use the welcome screen or the sharing icon in the library. Choose **Host this Mac**, **Host this computer** or **Share this phone**. On a computer, turn on **Allow remote control** only if you want your helper to use the mouse, keyboard and clipboard and request files.
2. Keep **Allow remote support** enabled. Choose **Start hosting** and approve the operating system prompt. On Windows and Linux select a display. On Wayland choose a single monitor in the system dialog.
3. **Pair permanently** starts checked. Uncheck it for one connection. Read the new eight-character code aloud to someone you trust. Never give it to an unexpected caller.
4. The helper chooses **Enter a code** in the library or **Add server → Enter a code**, types the code and chooses **Connect**. Spaces, the hyphen and capitalization are optional. A code can be redeemed once within ten minutes. Five incorrect submissions to the host cancel the invitation.
5. **Get new pairing code** and changing **Pair permanently** both disconnect the active viewer and revoke every existing pairing on this host, including local ones. A permanent pairing can reconnect after stopping and restarting hosting. With permanent pairing off, the host keeps the ticket only in memory for up to ten minutes and consumes it on the first valid connection request. A failed connection after this point needs a fresh code.

### Help someone on a phone

**Android.** Choose **Share this phone**. For watching, leave **Allow remote control** off and choose the app or display to share. For control, turn it on, read the disclosure and select **Open Accessibility**. Enable **ScreenRobin remote control** in the Android Accessibility settings and return to the app. Check that control is on before you choose **Start hosting**. Approve sharing the full screen. Only allow people you trust, including any previously paired devices. Use a new code to revoke old pairings.

While that share is running, click **Connect** on the saved card to control the phone. Click to tap, hold to long-press, drag to swipe, scroll with a wheel or two fingers, and right-click to go back. The viewer also offers Android Back, Home and Recent apps. On Android 13 or later, focus a compatible text field before typing or sending plain text. The editor bridge skips password fields. On older phones, use the phone’s on-screen keyboard. To transfer files or exchange clipboard contents, keep ScreenRobin open on the phone and approve the request there.

**Stop hosting** or lock the phone to end control. Permanent pairing remembers who can connect. Android still requires local approval for each new [screen capture](https://developer.android.com/media/grow/media-projection). Control starts off in a new sharing dialog. The [accessibility service](https://developer.android.com/guide/topics/ui/accessibility/service) dispatches gestures and uses the active editor while controlling. It does not inspect the UI tree or monitor local key presses. Disable it in Android Accessibility at any time. Android or individual apps may block sharing, input or sensitive screens.

**iPhone and iPad.** Hosting is view-only. Keep ScreenRobin in the foreground for code-based app sharing. **Local iOS broadcast** uses the separate LAN broadcast workflow. Apple’s [FaceTime remote control](https://support.apple.com/guide/iphone/iph5d70f34a3/ios) is separate, subject to availability and requires local approval. iOS viewers can control Android hosts.

### Desktop hosting

Windows control is limited to the interactive desktop. On Mac, grant Screen Recording and, for control, permission to send input in Privacy & Security. Reopen the app if macOS asks.

The [relay](relay/) handles code lookup, signaling and WebRTC datagrams via outbound WebSockets to `wss://remote.arminnikdel.com/v1`. The service holds the online host directory in memory. It sees connection addresses, timing, traffic volume, a code digest and certificate fingerprints. Initial code lookup trusts the service to provide the correct fingerprint. Subsequent sessions pin the host certificate. Device credentials stay on the devices. The service has no recording or general-purpose network dial feature. Both peers need a usable network interface. A relay restart interrupts remote connections. Hosts register again while sharing is on. A self-hosted build can set `--dart-define=HERMES_RELAY=wss://your-host.example/v1`.

### Keep a Mac available

**Host this Mac → Resume hosting automatically** is on by default when you start hosting. Closing the library window leaves hosting in the menu bar. Quitting the app ends the current session. When the app reopens, it reuses your view or control choice, relay setting and permanent pairings. It never restores an open session or issues a new code on its own. Locking, sleeping and switching users disconnect the viewer and pause hosting until the Mac is awake and unlocked. **Stop hosting** also cancels automatic resume.

### Open at login

The first time you successfully start hosting on a supported desktop, ScreenRobin asks whether to open when you sign in. Choosing **No thanks** or dismissing the prompt keeps startup off. To change your choice later, open **Host this computer** (or **Host this Mac**) and use **Open at login**. The setting applies to your user account.

- **Windows** adds a shortcut to your Startup folder. Check Settings → Apps → Startup if Windows has disabled it.
- **Linux** uses your desktop’s XDG autostart directory. If you move the app on Windows or Linux, turn the switch on again in the new copy.
- **macOS 13 or later** uses Login Items. Approve the change if macOS asks. On macOS 12, add the app manually in System Preferences → Users & Groups → Login Items.

**Open at login** and **Resume hosting automatically** are separate settings. On Windows and Linux X11, automatic resume starts off. Enable it for the chosen display to restore hosting after relaunch or an observed lock and unlock. ScreenRobin checks both the saved display ID and name before sharing. If either changes, choose a display again. X11 lock detection depends on desktop screensaver signals. Wayland requires a fresh selection. **Stop hosting** clears the resume preference.

### Connect locally

Turn off **Allow remote support** before starting to keep the host local only. The host listens on all interfaces, including ones added later. It accepts direct connections from local or private LAN and VPN addresses over IPv4 and IPv6. Open **Local connection** for current addresses and the SHA-256 fingerprint. On a LAN with Bonjour, save the Mac’s .local hostname so a DHCP address change doesn’t require editing the card. A saved numeric IP still points at that address. A network change can interrupt live video. The listener stays up and remote support reconnects to the relay with the same host identity when the network returns. On the viewer choose **Add server → ScreenRobin · WebRTC**, enter the address and select **Continue**. Compare the entire fingerprint before entering the code. **Remember pairing** stores a permanent credential in secure storage. Keep signaling port 5943 and WebRTC media ports private.

The host accepts one viewer at a time. **Disconnect** ends that session. **Revoke** also removes the viewer’s permission to reconnect. Use **Stop hosting** in the library or the Mac menu bar to turn the server off. Stop sharing before leaving a Windows or Linux host unattended. Quitting the host app ends sharing on all platforms.

When you return to a WebRTC screen, the viewer checks that the host still responds. A healthy session continues immediately. If the connection dropped, the selected screen retries automatically up to five times, keeping Watch or Control as selected. Hidden screens wait until you bring them forward. One-time access still ends when the connection ends.

Update both ends for reliable recovery. The host checks that an automatic retry belongs to the most recent interrupted session and still requires a valid permanent pairing. **Disconnect**, **Revoke**, a new pairing code or a newer session blocks automatic return. Older hosts cannot distinguish a disconnect during suspension from a network interruption. Use **Revoke** to remove access on those hosts.

On macOS 13 or later, **Keep capture ready** starts a single approved capture while hosting. The system sharing indicator stays on. Between authenticated viewers, ScreenRobin throttles capture and discards samples locally. Stop hosting, lock the Mac or stop sharing in macOS to end capture. **Resume hosting automatically** remembers the choice, and macOS may ask for permission again on resume. This does not allow access through a locked screen.

WebRTC prefers H.264. WebRTC negotiates the codec and hardware acceleration depends on the devices. The sender targets up to 60 fps, adapts to processor load and requests 1 fps when the viewer is hidden. For phone and tablet connections to a Mac, the long edge defaults to at most 1920 pixels. Choose Full color · 45 fps and reconnect for native resolution. When controlling a Mac running macOS 13 or later, update both apps to 1.12 or later for a locally moving pointer. The Mac sends the cursor image and click point when its shape changes, including over links, text and resize handles. The viewer moves it immediately, even between video frames. Watch mode, older versions and other desktop hosts keep the cursor in the video. The viewer sends the first movement immediately and groups subsequent movements by display refresh. Android touch control uses a local arrow. RTT in the statistics overlay measures the control channel round trip. It excludes video processing and display time. There is no audio stream. Signaling, clipboard and file data use pinned HTTPS. WebRTC encrypts video and input traffic.

### Move files and clipboard items between devices

Update both ends of a ScreenRobin WebRTC connection to 2.7 or later. These actions work over LAN and the internet relay on macOS, Windows, Linux, iOS and Android.

- **Send or receive**. Open **Screen settings → File transfer**. Choose files or a folder and follow the system pickers. Desktop hosts require control. A phone host must keep ScreenRobin in the foreground and approve each request. Remote input pauses while the host chooses. Desktop downloads go into a new folder at your chosen destination. Older desktop hosts retain the single-file picker.
- **Copy from one desktop to another**. On each desktop host, enable **Allow remote control** and **File clipboard for trusted devices** before connecting. Pair permanently. Select files in the first desktop’s file manager and press Cmd+C or Ctrl+C, or tap Copy on the viewer. Wait for the files to arrive, switch to another screen, focus the destination folder, paste and confirm. Only permanently paired controllers can use this shortcut. Leave it off to require the host’s picker every time.
- **Drag and drop**. Drop files onto the viewer to send them. With trusted file clipboard enabled, the active remote folder receives a Paste command. Drag the copied items from the viewer’s file shelf into a local file manager or another supported viewer. Mobile drag support depends on the source and destination apps. You can also tap the shelf to save a copy on your phone. Clipboard files are temporary, so paste or save them within 30 minutes.
- **Text and media**. Desktop hosts can sync supported clipboard changes automatically. Windows and Linux support text and PNG clipboard images. Use file transfer for other formats. For a phone host, choose **Send my clipboard** or **Copy phone clipboard**. The phone owner approves one exchange at a time. This also works during a view-only phone share and grants no input access.

Each file batch can contain up to 1,024 entries and 512 MiB total. Use portable names. Dotfiles and symbolic links inside folders are skipped. Keep the session open. Interrupted blocks retry during the same session. Cancel discards the unfinished batch. A disconnected transfer must be started again. Automatic clipboard sync never uploads files.

### Linux desktops

Download the **linux-x64** or **linux-arm64** archive matching your computer. Extract it and run `./screenrobin` from the extracted directory. Keep the `lib` and `data` directories beside the executable. Both builds target Ubuntu 24.04 or compatible systems.

- **Wayland** uses the [Remote Desktop portal](https://flatpak.github.io/xdg-desktop-portal/docs/doc-org.freedesktop.portal.RemoteDesktop.html) for control and the [ScreenCast portal](https://flatpak.github.io/xdg-desktop-portal/docs/doc-org.freedesktop.portal.ScreenCast.html) for view-only sessions. Leave the desired monitor selected and allow remote interaction for keyboard and mouse control. Select just one monitor. If your compositor offers only screen capture, turn off **Allow remote control**. A new hosting session requires desktop approval again.
- **X11** uses XTEST for control. Select your monitor in the app. X11 hosting and the viewer can run without the optional Wayland module’s libraries.
- **Troubleshooting**. Use a graphical login with an unlocked Secret Service keyring and a working PulseAudio service or PipeWire’s PulseAudio compatibility service. The WebRTC engine initializes the audio device even for a video-only connection. For Wayland, the session also needs PipeWire, a session manager and a desktop portal backend with screen sharing support. On Ubuntu 24.04, runtime packages include `libpipewire-0.3-0t64`, `libyuv0`, and `xdg-desktop-portal`. Use the matching backend for the desktop, such as `xdg-desktop-portal-gnome` or `xdg-desktop-portal-kde`. Portal features vary by compositor. Check the installed module’s dependencies with `ldd lib/libhs_wayland.so`.
- **Stop hosting** closes the desktop grant. **Disconnect** keeps the grant while hosting stays on, so a trusted viewer can reconnect. The system’s stop-sharing action ends hosting. Clipboard access depends on desktop focus and clipboard formats.

## Edit a saved connection

To keep multiple desktops on the same host and port, use **Add server** again and enter a different username after verifying the host. RDP (including xrdp), SSH, VeNCrypt and Hermes support separate account cards. Give each a name or search by username. Editing the username on an existing card changes that card instead of adding another. The remote server decides whether accounts get separate desktops and can connect simultaneously.

Choose **… → Edit connection** on a device or server. In **All servers**, the main menu’s **Edit connections** lists every saved host, including those without a running screen.

Change the name, address, port, username or password and select **Save**. Leave the password blank to keep it for the same device and account. When moving a card, enter fresh credentials and verify the new fingerprint for SSH, RDP, VeNCrypt, secure WebSocket or Hermes. For Hermes, a successful login replaces the local session. Editing a card never changes your account password on the host.

Reopen an active viewer to apply new credentials. Disconnect its screens first when moving a card or changing the Hermes account.

Use **… → Swap left and right mouse buttons** on any controllable desktop card, or toggle it in the open viewer’s settings. The choice is saved separately for each Hermes profile, VNC desktop and RDP connection on this device. On a phone it also swaps one-finger and two-finger taps. Middle-click and scrolling stay the same.

## Feature coverage

The same **Add server** menu is available on macOS, Windows, Linux, iOS and Android. All five clients include the following features.

| Area | Available on every client |
| --- | --- |
| Agent desktops | Hermes Agent Screens, OpenClaw and Agent Zero, including handoff where the agent integration supports it |
| Direct connections | RDP including xrdp, VNC, VeNCrypt, websockify, Proxmox VE consoles, ScreenRobin WebRTC over LAN or relay |
| SSH | Terminal, password and private key authentication, SFTP and saved SSH gateways |
| Session tools | Cached library, favorites, previews, multiple open sessions, screen switcher, zoom, pointer settings and adaptive streaming |
| Hermes | Watch restore, attention alerts, clipboard and workspace file transfers |

The protocol and the host determine what each session can do. For example, use the workspace tools with Hermes, SFTP with SSH or file transfer with a ScreenRobin host. RDP and VNC do not gain file transfer from those features. Desktop and mobile clients use different window, keyboard and pointer controls. See [desktop hosting](#desktop-hosting) and the [clipboard table](#automatic-clipboard-sync) for platform differences.

## SSH terminals and files

Choose **Add server → SSH · Terminal & SFTP**. Enter a hostname or IP address, optionally followed by a port (default 22). Compare the SHA-256 host key fingerprint with a trusted copy from the host administrator. If it matches, enter a username and password or turn on **Use SSH private key** and import a private key with its passphrase if required. Only choose **Remember** on a trusted device. The app uses secure storage for saved credentials. A changed host key blocks the connection.

- Tap the folder icon to browse the host over SFTP, then the terminal icon to return to the same shell. The host must allow the corresponding SSH channels. Choose regular files to upload. On mobile, tap a remote file to download it. The app refuses to overwrite an existing file. Choose a different name or destination if a transfer conflicts. The upload button and single-file downloads accept regular, non-hidden files.
- On desktop, drop local files or folders from your file manager into the SFTP window. Check the current directory and confirm **Upload**. Folder uploads exclude dotfiles, hidden directories and links. Original files stay on your device.
- Drag an item or selection onto a remote folder, a sidebar location or **Parent folder** to move it. Hold Option or Ctrl while dropping to copy. On phones, select items and drag the grip on a selected item to move them. Long press still opens the action menu.
- On desktop, drag remote items onto **Download** and choose a local destination. On Mac, drag a file, folder or selected group straight into Finder from either view. Grab the name, icon or row, then cross the window edge. The transfer starts when you drop. Downloads stop on unsupported names, dotfiles or links. No existing item is replaced.
- Right-click an item on desktop or press and hold on mobile. Choose **Rename**, **Copy**, **Cut**, **Delete** or **Select**. In selection mode, tap more rows or use **Select all**.
- On desktop, click once to select and double-click to open a folder or download a file. Drag from empty space to select with a rectangle. Move to the top or bottom edge to scroll. Command/Ctrl-click toggles items and Shift-click selects a range. Click empty space to clear the selection. Command/Ctrl with A, C, X or V selects all, copies, cuts or pastes.
- Copy and cut work within the current SFTP connection. Cut stays on that connection. Browse to the destination and choose **Paste**, or open a folder’s menu and choose **Paste into folder**. Copies include nested folders and hidden files and use a new name on conflicts. A symbolic link stops a copy. Moves require a server rename and never replace an existing item. Deletion requires confirmation and permanently removes folder contents, including links themselves. Canceling a batch leaves completed changes in place.
- Use **List view** or **Icon view**. Search filters this folder locally. Select a column heading to change the sort order, or use **View options** to sort and show or hide hidden files. Select the folder title or path to jump to a remote directory. Wide windows have a collapsible sidebar. Pinned folders and recent locations are saved per SSH profile in secure storage.
- Use Command on Mac or Ctrl on other desktops with **1** for icons, **2** for the list, **F** to search, **Shift-G** to go to a folder, **Up** for its parent, **R** to refresh and **Shift-period** to toggle hidden files.
- Use **New folder** to create a folder inside the current directory. The listing refreshes automatically every 10 seconds while visible and when you return to it. Use **Refresh files** to check immediately. Background checks pause during transfers and while the folder dialog is open.
- Select a file and press **Space** or choose **Quick Look**. Arrow keys move between files. Preview UTF-8 text up to 2 MiB and images up to 24 MiB. **Open preview** sends a temporary PDF, audio file or video up to 256 MiB to the platform viewer. Available formats depend on your device. Icon view loads small image previews on demand. Turn these off in **View options**.
- Choose **Edit text** to edit a UTF-8 file up to 2 MiB. Use **Save** or Command/Ctrl+S. On desktop, **Open in editor…** lets you select a trusted editor. Keep the dialog open while editing. ScreenRobin watches the temporary file and automatically uploads saved changes. Close the editor before choosing **Done**. If the remote file changed, use **Save a copy**. In-place saving requires the OpenSSH atomic rename extension and compatible ownership and permissions. SFTP cannot lock out simultaneous writers. Replacement creates a new file and may not preserve ACLs, extended attributes or hard links.
- Open SFTP on both connections. **Copy** in one, then **Paste** in the other and confirm the destination. On Mac you can also drag from one SFTP window to another. Data streams through this device without staging a local copy. Keep both SSH connections open. Each top-level item is published separately. Links and conflicting names stop that item. Hidden files inside folders are included.
- Open **Transfers** in the toolbar for progress, speed, remaining time and controls across open SFTP sessions. Transfers run while you browse or switch tabs. Pause and resume work within a session. Retry starts a new attempt when the original source and destination remain available. Temporary picker imports and Finder promises require a fresh selection. Closing a connection or OS suspension can interrupt transfers.
- On Windows and Linux, choose **Prepare drag out**, then drag the prepared copies from the strip into your file manager. Wait for the file manager to finish before discarding the temporary copies. On wide desktops use **View options → Split view** for two folders on one connection. Hold a drag over a folder to open it.
- Command/Ctrl+D duplicates, Command/Ctrl+I shows permissions and file details, Command/Ctrl+Shift+N creates a folder, and Command/Ctrl+Z reverses the last supported move or rename if the original name is free. Deletion remains permanent. On Mac, Return renames and Command+Down opens.
- SSH and SFTP previews show the visible terminal or folder in the library and switcher. These can contain private text and file names. **Hide previews** stops capture and clears saved images.
- On iOS and Android, swipe across the key row for arrows and navigation keys. Ctrl and Alt apply to the next input. On Mac, use Command-C for a selection, Command-V to paste and Control-C for the shell. The terminal asks before pasting multiple lines.
- Choose the key in the system file picker. On Android the selected key is read directly from the document provider. ScreenRobin does not request access to the whole storage volume.

### Use a saved SSH connection as a gateway

On a classic VNC or RDP card, select **SSH gateway → Via** and enter the desktop address as seen from the gateway. For example, use `127.0.0.1:5900` for VNC on the SSH host itself. The gateway must permit TCP forwarding to that destination. Desktop credentials are separate from the gateway login. RDP still verifies the desktop certificate. VNC travels in an SSH channel and RDP uses a temporary loopback port. Closing a viewer closes its tunnel.

SSH protects the connection up to the gateway. If a classic VNC server is on another machine, the last hop still needs a trusted network. An unavailable gateway stops the connection. Change the gateway on dependent cards before removing it.

## Connect by RDP

On Windows, Linux, macOS, Android, iPhone or iPad, choose **Add server → RDP · Windows / xrdp**. Enter the computer’s IP address or hostname. The port defaults to 3389. For a different port, enter `desktop.example.com:3390`. Use a private LAN or VPN.

1. Enable Remote Desktop on the Windows host, or configure [xrdp](https://github.com/neutrinolabs/xrdp) with TLS on Linux. Use an account allowed to sign in remotely.
2. Select **Continue**. Compare the displayed SHA-256 certificate fingerprint with the one supplied by the administrator through a trusted channel. Cancel if you cannot verify it.
3. Enter your username, `DOMAIN\user` or `user@domain` and your account password. **Remember password** is optional and uses the device’s secure storage. Select **Save & connect**. The app checks the pinned certificate on every connection. If it changes, verify the replacement before removing and adding the server again.

ScreenRobin chooses the sign-in method automatically. It normally negotiates Network Level Authentication (NLA). For `AzureAD\user` accounts and saved TLS profiles it first offers certificate-verified TLS, then negotiates NLA if required. If Windows rejects the login, the app can open the remote sign-in screen without sending the password again. To start at that screen on a compatible PC, leave both fields blank.

The [FreeRDP](https://github.com/FreeRDP/FreeRDP) client connects directly inside the viewer. It supports TLS, password-based NLA, the app’s keyboard and touchpad, open-screen switching, and Unicode text clipboard when the host permits it. The initial desktop request is 1600 × 1000. Remote Desktop can start a separate desktop or lock the physical console according to the host configuration. Watch mode suppresses local input but still starts an RDP login.

ScreenRobin negotiates RDP Graphics (RDPGFX) with AVC420 or AVC444 when offered. Apple builds use VideoToolbox, Android uses MediaCodec, Windows uses FFmpeg with DXVA2 and Linux uses FFmpeg with VA-API. Hardware decoding depends on device support and the server's codec selection. Classic bitmap and RemoteFX updates still work. The server, network and client load determine the actual frame rate.

The supported RDP features are the same across platforms. RD Gateway, Microsoft Entra web sign-in, smart cards, audio, drive mapping, file transfer and image redirection are outside this client’s RDP feature set. Use a physical device for iOS RDP sessions.

## Connect to Proxmox VE

Use the VM console to see firmware, operating system setup and the login screen, even without a guest network connection. ScreenRobin uses the [Proxmox VE API](https://pve.proxmox.com/wiki/Proxmox_VE_API) and its [QEMU console proxy](https://github.com/proxmox/qemu-server/blob/master/src/PVE/API2/Qemu.pm). You don't need a VNC or RDP service in the guest.

1. Choose **Add server → Proxmox VE · VM consoles**. Enter a node hostname or IP (default port 8006), an address like `pve.example.com:8006`, or a full HTTPS origin. A reverse proxy must pass binary WebSocket upgrades.
2. Select **Continue**. Compare the SHA-256 fingerprint with the node certificate through a trusted channel before entering credentials. If the certificate changes, verify the new one before adding the server again.
3. Enter `user@realm` and a password, or `user@realm!token-name` and the API token secret. For accounts with two-factor authentication, use a scoped API token. Grant `VM.Audit` for discovery and `VM.Console` for access on the intended guests. Check the user and token permissions when using privilege separation.
4. Choose **Find VMs** and search by VM name, node or ID. Select one or more running VMs. **Save & connect** opens the first selection and adds separate cards for the others. **Remember credentials** saves the password or token in secure storage. Login tickets and console passwords are temporary.

Each card looks up the current node by VM ID on every connection. A migrated VM must still be reachable through the saved cluster endpoint. Remove obsolete cards before reusing a VM ID. Watch disables local input. A guest console is shared with other viewers and any keyboard input affects the guest directly.

Stopped guests are listed for reference. Start them in Proxmox VE. This integration is for QEMU VM consoles. LXC containers, templates, host shells, SPICE and VM power controls are excluded.

## Connect by VNC

1. Set up sharing on the device you want to see. Choose a **separate VNC password** of up to eight printable ASCII characters. Use a private VPN and limit incoming connections to trusted devices.
2. On the viewing device, choose **Add server** or **+**, then change **Connect to** to **VNC · Screen Sharing**, then select the remote device type.
3. Enter its IP or hostname and optional port, a nickname, and the sharing password. For a permanent host, check **Remember VNC password** to save it in this device’s secure storage. Select **Save & connect**. To reconnect, tap the saved device. You can also change **Remember VNC password** from the device menu while connected or unlocked. Turning it off deletes the saved copy and retains access until you quit. Use its menu to update the password, watch or remove it.

| Device to share | What to set up |
| --- | --- |
| Mac | Enable Screen Sharing in System Settings → General → Sharing. Allow VNC viewers with a separate password in the sharing settings. If macOS presents a login screen after connecting, sign in to your Mac there over a private VPN or trusted encrypted connection. [Apple's VNC guide](https://support.apple.com/guide/remote-desktop/apde0dd523e/mac) |
| Windows | Run [TightVNC Server](https://www.tightvnc.com/winst.php) with a primary password. Allow the chosen port only from your private network. The Windows RDP service alone does not provide VNC. |
| Linux | On an X11 desktop use [TigerVNC x0vncserver](https://tigervnc.org/doc/x0vncserver.html) with a password file and VNC authentication. A Wayland session needs a compatible host that supports that compositor. |
| Android | Install [droidVNC-NG](https://github.com/bk138/droidVNC-NG), set a password, start the server and approve screen sharing. Grant its optional Accessibility permission only if you want to allow input. |
| iPhone or iPad | **View only** on iOS or iPadOS 27 and later. Use **Local iOS broadcast** on the empty library or under **Session options**. Choose a private IPv4 address. Turn on **Share only ScreenRobin** to limit capture to this app, then create an invitation. On the viewer choose **iPhone or iPad** and enter the address and temporary password. Approve capture in Apple's picker on the sharing device. End with **Stop sharing** or system controls. |

**Network privacy.** Classic VNC authenticates access but does not encrypt screen images, input or clipboard traffic. Use a trusted network, preferably a private VPN. Never forward the port to the public internet. The default port is 5900, or 5901 for iPhone sharing. For a VNC service behind a TLS tunnel with a trusted certificate, enter `vncs://host:port`. Proprietary logins and passwordless VNC are unsupported.

### Encrypted VNC

Select **VNC transport** on the device card. Compare any requested SHA-256 certificate fingerprint with the administrator’s trusted copy before saving. A changed or expired certificate blocks the connection.

| Transport | Address example | Server requirements |
| --- | --- | --- |
| VeNCrypt | `vencrypt://desktop.example:5900` | RFB 3.8, [VeNCrypt 0.2](https://github.com/rfbproto/rfbproto/blob/master/rfbproto.rst) and an X.509 server certificate. Leave the username blank for X509Vnc with a VNC password. Supply a username and account password for X509Plain. |
| Secure WebSocket | `wss://desktop.example:6080/websockify` | Binary websockify endpoint with a VNC password. Use the actual WebSocket path, not the noVNC HTML page. The default port is 443 and the default path is `/websockify`. |
| Direct TLS | `vncs://desktop.example:5900` | TLS from the first byte with a system-trusted certificate, then classic VNC authentication. |

The encrypted transports never retry as classic unencrypted VNC. Plain WebSockets, redirects, embedded URL credentials, token queries and browser login pages are unsupported. For secure WebSockets the TLS certificate identifies the proxy. Use a protected connection between that proxy and the desktop.

After capture starts, choose **Continue in app** to show the viewer your library and any remote screens you open. A bar shows the viewer’s address and a **Stop sharing** button. Stop sharing before opening sensitive content.

Each iPhone invitation accepts one viewer, expires after two minutes without a connection, and closes after three wrong passwords. The next broadcast requires a fresh invitation. The iPhone client can still control other supported hosts. No system-wide iPhone input is sent.

The app connects to a saved direct device only when requested. Watch disables local input. VNC control shares the existing desktop with the person at that device, subject to the host’s permissions. For macOS Screen Sharing, Copy requests plain UTF-8 text from the Mac’s pasteboard, including its current contents if the selection does not change. Paste sends UTF-8 text. Transfers require control and support up to 1 MiB of text in a pasteboard archive up to 16 MiB. Other VNC servers can share Latin-1 text when they support clipboard exchange. Some apps need their own copy or paste shortcut. File transfer, media clipboard, agent ownership, idle server previews and alerts use Hermes plugins. The library and switcher take their previews from the open viewer. Browsing the library never opens a VNC or RDP connection. Optional remembered passwords use platform secure storage. Invitations are never saved.

## Connect with OpenClaw

1. Enable **Settings → Labs → Host Desktop** on the Gateway or share a paired node. On Linux, managed mode can start a private XFCE desktop on demand. See the [OpenClaw desktop guide](https://docs.openclaw.ai/gateway/config-browser-ui-desktop#desktop) for package requirements. Allowing an AI agent to interact with this desktop is a separate OpenClaw setting.
2. In ScreenRobin, choose **Add server → OpenClaw · Gateway**. Enter the secure Gateway address, such as `wss://gateway.example.com`, and verify the SHA-256 certificate fingerprint. A bare hostname defaults to TLS on port 18789. For a private Gateway, save its SSH host first, choose it under **SSH gateway**, and enter `127.0.0.1:18789` as seen from that host. Plain WebSockets work only on loopback.
3. Enter the Gateway token in its own field and choose **Find desktops**. Keep the dialog open. If prompted, review the request in OpenClaw Devices, approve ScreenRobin and retry. The [Gateway requires operator.admin for desktop access](https://github.com/openclaw/openclaw/blob/main/src/gateway/methods/core-descriptors.ts), including Watch. This permission grants broader Gateway access. Approve only devices you trust.
4. Choose a desktop if several are available. ScreenRobin opens the only available desktop automatically. Repeat **Add server** at the same address for another desktop. Leave the token blank when ScreenRobin offers to use an existing pairing. Each card has its own preview, settings and connection.

**Remember pairing** saves a device key and device token in secure storage. The original Gateway token stays out of the saved profile. To revoke access, remove the device in OpenClaw. To pair again, edit the card and enter a new Gateway token.

Tested with OpenClaw 2026.12.23, Gateway protocol 4 and a managed Linux desktop. The picker also recognizes available node and worker desktops advertised by the Gateway. Use a managed or preauthenticated desktop, or configure the desktop password file in OpenClaw. Separate interactive desktop login prompts, desktop audio and browser-only sandboxes are outside this integration. **Hand back** closes the control stream and opens a read-only observer on the same Gateway connection. **Take over** requests a fresh control stream. On a managed host, OpenClaw pauses agent computer input while an operator has control. Hand-back lets the agent send input again. It does not restart a task that already ended.

**Shared OpenClaw desktops** — If the agent or another operator takes control from you, ScreenRobin reopens in Watch. The [Gateway observer API](https://github.com/openclaw/openclaw/blob/main/packages/gateway-protocol/src/schema/desktop.ts) has no conditional takeover when returning from Watch. Automatic return can displace an operator who connected while you were away. Turn off **Auto hand-back** on shared screens and use **Hand back** and **Take over** manually to avoid this.

## Connect with Agent Zero

ScreenRobin connects to the existing [Agent Zero Desktop](https://github.com/agent0ai/agent-zero/blob/main/docs/guides/desktop.md) over SSH. The helper uses the desktop's X display and leaves Agent Zero's Xpra viewer in place. It does not publish a VNC port.

1. On the Docker host, use an existing authorized SSH account with Docker access. From this repository, run the following as that account. Replace `agent-zero` with the container name. The helper supports one configured instance per SSH account.

   ```sh
   install -Dm755 plugin/agent-zero/screenrobin-agent-zero "$HOME/.local/bin/screenrobin-agent-zero"
   mkdir -p "$HOME/.config/screenrobin"
   printf '%s\n' agent-zero > "$HOME/.config/screenrobin/agent-zero"
   ```

2. Install `x11vnc` inside the Agent Zero container. For a Debian or Kali based image, run `docker exec -u root agent-zero sh -c 'apt-get update && apt-get install -y --no-install-recommends x11vnc'` or add that package to a derived image so it survives container replacement. The helper uses Python 3 on the host and in the container. The standard desktop image includes GTK 3 Python bindings for immediate text clipboard updates. Without these, remote clipboard changes can take about 15 seconds to start.
3. For coordinated hand-back, install the user extension in the same container. Existing users should also update the SSH helper in step 1. Run these commands on the Docker host, substituting your container name.

   ```sh
   docker exec agent-zero mkdir -p /a0/usr/extensions/python/tool_execute_before
   docker cp plugin/agent-zero/_95_screenrobin.py agent-zero:/a0/usr/extensions/python/tool_execute_before/
   ```

   The extension uses Agent Zero's `tool_execute_before` hook. If the running instance has cached its extension list, restart Agent Zero when idle. Keep `/a0/usr` persistent across upgrades or reinstall the extension after replacing the container.

4. Open **Desktop** in Agent Zero. In ScreenRobin choose **Add server → Agent Zero · Desktop over SSH**, enter the Docker host and SSH port, verify the host key and sign in with your SSH account. Keep the desktop running while connected. The helper checks the active desktop manifest and Xvfb process on each connection. Closing the viewer stops its bridge.

Both integrations use the in-app viewer, keyboard, touchpad, session switcher and cached previews. They support standard VNC text clipboard transfers. With the updated helper, one ScreenRobin viewer at a time holds control. If another viewer took control during your absence, automatic return stays in Watch even if they have since released it. Watch keeps the video stream open. The lock ends on hand-back or disconnect and expires after 15 seconds without a heartbeat.

The Agent Zero extension queues new `code_execution_tool` calls containing common Linux Desktop commands such as `desktopctl.sh`, `xdotool` or `pyautogui` until hand-back. Other chats and unrelated commands continue. This coordination is advisory. Already running actions, opaque scripts, native Xpra viewers and other input paths can still interact with the display. Without the extension, the agent can continue sending desktop commands. Older SSH helpers support local Watch only.

## Connect with Hermes

Choose **Hermes Agent Screens**, enter the Hermes Webapp IP or hostname, allow Local Network access and sign in. The default HTTPS port is 9120. Verify the SHA-256 certificate fingerprint on the host before trusting a new address. If the certificate changes, disconnect the server’s windows, forget the server, and add it again after verifying the new fingerprint.

### See what Hermes is doing

Open **Activity** below the library search box. You can monitor signed-in Hermes gateways even if you have no Agent Screen or Kanban installed. **Live** lists current tasks. Filter with **Needs input** or look up a saved session under **Recent**. Search by profile, task, source or tool.

Wide windows show a selected task beside the list. On phones, tap a task and use the up and down arrows to switch tasks. Visible assistant messages appear directly in the conversation, including streamed replies when the gateway provides them. One **Commands** line groups the task’s recent tool calls. Click it to see their inputs and results together, newest first, with separate copy buttons. **New activity** returns to the latest steps if you scrolled back. Choose **Brief** for the saved request and latest agent update, or the eye icon to watch a running profile screen.

- When a managed assignment identifies its Kanban card, the inspector reads that card directly. Comments, worker replies, run summaries, review requests, blockers and results appear inline, newest first. ScreenRobin checks the card and the worker session where Hermes provides the association. It shows the available card history with earlier attempts labeled separately. Only the selected card is requested. It normally refreshes about every 24 seconds while live and again when the worker leaves the list.
- When there is no chat yet, **Tool activity** describes recent calls from their names, targets and states. If there are no board updates, the inspector also shows a short excerpt of available output and the Kanban assignment when available. Open **Commands** for exact inputs and results. The summaries use local formatting without an extra model call.
- ScreenRobin checks for work every eight seconds while the page is visible. It checks for new events once per second for the expanded live item. Session reports and saved tool calls can lag behind the gateway. A model can be busy without making a tool call.
- For managed workers waiting on a provider, ScreenRobin periodically checks a rotating set of sessions for tool events. A bolt marks a running tool. A check mark shows a completed call.
- The gateway can list several workers for one job. Some standalone runs, restart-safe scheduled jobs and work that starts and ends between checks can be missing. **No longer reported** means the item left the gateway list. It does not confirm success.
- Activity needs a Hermes version and account that can read gateway work. Some items have no linked session. The monitor uses read-only reports and event replay, without resuming or controlling the session. Activity displays the newest page immediately, then fetches older pages automatically until the transcript ends. It matches results across page boundaries and includes previous turns under **Earlier conversation**. The client keeps these details in memory only.
- Tools executed inside a separate provider can be invisible to Hermes. **Waiting for provider** describes what the gateway has heard so far. A provider might be working throughout that wait. Long results can be shortened. Use **Load saved result** when a longer saved copy is available. The viewer masks common credential patterns, but tool details can still include sensitive text.
- The optional [native activity adapter](plugin/native-activity/README.md) can forward supported structured events from a compatible external runner. These calls have a `native.` prefix. With optional server-side history enabled, the inspector also retrieves archived calls in pages. Live replay alone is finite. A command that expired before it was saved cannot be reconstructed. Only enable forwarding for sessions whose viewers may see provider updates, task notes, command arguments and output.

## Set up Agent Screen

Agent Screen gives each Hermes profile its own remote Linux desktop. You can watch an agent use a browser or other desktop apps, take control, and hand the screen back. Your own desktop stays separate.

1. In Hermes, open your agent, choose **Screen**, then **Install on host**. Review the packages and approve the installation if prompted. For a managed server or container, ask the administrator to provide a desktop-enabled host or image.
2. Alternatively, run the commands below in a terminal **on the Linux server running Hermes**. The first installs the desktop packages, including TigerVNC and Xfce. The second checks their status.

   ```sh
   hermes computer-use screen install
   hermes computer-use screen status
   ```

3. Refresh the server in ScreenRobin. Choose **All profiles** and select **Start & connect** for the profile you want.

**All servers** keeps idle servers visible alongside running screens. **No screens running** means Agent Screen is installed. **Agent Screen not installed** opens a **How to install** guide with copyable commands. If you see **Screens not supported**, check the server platform and Hermes version. The optional client plugins for previews and file transfer are separate from Agent Screen.

You can reopen the guide from **Session options → Agent Screen setup** or **What is Agent Screen?** on first launch.

## Connect to an agent screen

- Tap a running screen to take control. **All profiles** also lists screens you can start. **Watch** opens without taking control. A screen already controlled by somebody else opens in watch mode.
- With multiple hosts, **All servers** is the default. Choose **By server** for separate sections and server settings. The choice is saved on this device. The combined view includes the server on each card. Favorites, search and the Running, All profiles and Starred filters work in either layout.
- Search by name, address or protocol. Combine terms to narrow the results. **Reset filters** clears a search and returns to the default view. Right-click a card for actions, or hold a compact row on a touch screen.
- **Sort screens** remembers the order you choose. **Recently opened** uses local history for up to 60 screens. Choose **Clear recent history** to erase the order without removing your connections. The confirmation offers **Undo**.
- Press **F1** for library shortcuts. Use **Ctrl+K** or **Ctrl+F** to search, **Enter** to open the first available result and **Esc** to leave search. **Ctrl+J** opens code entry, **Ctrl+N** adds a server and **Ctrl+R** refreshes. Use **Command** instead of **Ctrl** on Mac. Each Mac server and profile pair opens in a separate window. Selecting it again focuses that window.
- **Screen switcher** is enabled by default on all platforms. Use the carousel button in the top toolbar to hide or restore it. The setting is saved on each device. Click or tap a thumbnail or name to switch. Scroll the strip horizontally to see more. The highlighted tab is the current screen.
- On Mac the strip brings the selected window forward and restores minimized windows. The grid button opens the library. Each window generates a tiny preview from its existing stream at most once every three seconds, only when new frames arrive. Windows share these previews in memory.
- On Windows, Linux, Android and iOS the grid button opens the library without closing your screens. When the strip is hidden, the grid moves to the top toolbar. Hidden screens keep their connections and stop requesting frames until selected.
- **Hand back** lets the agent resume while you watch. **×** disconnects. The default grace period for switching screens or leaving a Mac window is 20 seconds.
- The library immediately displays cached profile names, favorites and the most recent screen list. It refreshes in the background. Session cookies use platform secure storage. Saved passwords and device previews stay outside the library database.

## Sessions and shortcuts

Tap **Zoom or fit** to toggle zoom. Hold or right-click it to set a percentage or fit the whole screen. **Screen settings** also includes zoom controls and a touchpad guide on phones. Android Back dismisses the keyboard or restores hidden controls first, then returns to the library while keeping the session open. Use **×** to disconnect.

For Hermes, OpenClaw and Agent Zero, **Screen settings → Auto hand-back** is enabled by default. Change the 20-second delay to 5–120 seconds or turn it off per screen. Switching windows, tabs or apps starts the countdown. Return during the grace period to keep control. Return later and ScreenRobin immediately requests control again. Starting in Watch or manually handing back cancels automatic return. Choosing Connect or Return in the library explicitly asks for control, even if a Watch window is already open.

Hermes checks that the same agent still holds the lease. Without the plugin, ScreenRobin checks ownership again before asking the gateway to resume. See the [OpenClaw](#connect-with-openclaw) and [Agent Zero](#connect-with-agent-zero) sections for their ownership rules. On iPhone, switching apps requests background time. iOS can shorten the delay or suspend the app. Check the indicator when you return.

- The switcher marks control in green, away in amber, another human in orange and offline in red. Use **Hand back all screens** in Session options or Screen settings to stop controlling every window and cancel pending returns.
- On launch, **Reopen screens in Watch** restores connections for previously open, running Hermes screens after sign-in. Direct connections start when you select them. Mac remembers window positions. Disable restoration in the library’s **Session options** menu. A dropped connection retries with a bounded delay. An interrupted display stream can keep a pending plugin return when the same gateway, viewer, display and ownership epoch are confirmed. A new gateway session cancels the return.
- On Mac, use **⌃⌥H** to show search from another app and **⌘1** through **⌘9** to jump between windows. The menu bar icon shows open windows, cached miniatures when enabled, and starred profiles. On iPhone, hold the app icon to open one of the first four starred profiles. Favorite names and server labels can appear in the system menu.
- **Activity** means a recently refreshed preview changed. **Needs help** indicates a human-input request reported by Hermes. Enable **Agent attention alerts** in Session options to receive a notification on new requests. Notifications can show the profile and server name. The client polls about every 25 seconds while running. Requests that resolve between polls can be missed. Mobile clients poll while active. System alerts depend on notification permissions and desktop support. The plugin uses Hermes human-input hooks and in-process requests when available. It keeps empty, short-lived request markers, without question or answer text. Enable the plugin for each relevant gateway profile to receive its hooks.

## Streaming

**Full color · 60 fps** is the default for screens without a saved preference. To change it, open **Screen settings → Streaming**. The other options are **Full color · 45 fps**, **Automatic** (up to 60 fps) and **Low bandwidth** (up to 10 fps). Automatic uses update rate, throughput and gateway latency to adjust the request rate and desktop color depth. Low bandwidth requests 16-bit desktop color. iPhone broadcasts use JPEG at all settings.

**Show performance** displays newly painted frames per second followed by incoming updates per second, bandwidth, available gateway latency and the pixel format. Repainting the same frame while zooming does not increase the count. Actual rates depend on screen activity, host capture, encoding, network and display. An idle screen can show zero fps. Hidden viewers pause requests after any in-flight updates finish.

### CPU load and response time

The viewer normally targets 60 fps. Two consecutive CPU readings of at least 80% lower the ceiling to 30 fps. A reading of 93% or above lowers it to 15 fps. During pointer movement, scrolling and typing those ceilings rise to 45 and 30 fps respectively. Input is sent immediately and the first action can wake a waiting frame request. After 1.5 seconds without input the boost ends. The rate recovers in 15 fps steps after three consecutive readings at or below 68%. Thermal protection and lower user or network limits still apply. The CPU limiter leaves image resolution and color depth unchanged.

Mac, iOS, Windows and Linux viewers use local CPU counters. Android uses app CPU time and system thermal status. An iPhone sending a broadcast also limits capture work. For a Hermes host, **agent-screens 1.2** adds aggregate Linux CPU counters via the authenticated `/api/plugins/agent-screens/cpu` route. Visible, changing sessions check at most once every three seconds. If the route is unavailable, the viewer continues to use local readings. Direct VNC and RDP connections do not supply remote CPU counters. Turn on **Show performance** to see a CPU cap when it applies.

iPhone sharing targets 60 fps during motion. The broadcaster waits for a new sample when idle. At 60 fps the viewer requests the next capture while the current JPEG arrives, with at most one extra request in flight.

## Screen previews

### VNC, RDP, WebRTC and SSH

A new device shows **Connect to see a preview** until its first session. **Connected** and a capture time identify a snapshot from the current session. After disconnection the card shows **Cached** with the last capture time and, for earlier days, the date. Cached images do not indicate whether a device is online.

WebRTC cards sample the connected video at up to 1200 pixels wide every 5–18 seconds. VNC and RDP cards use the existing desktop stream at up to 1280 × 900 pixels. They capture changes about every 3.5 seconds while the library is visible, less often when hidden or under CPU pressure. Turning off the switcher keeps the library previews enabled.

Only the latest thumbnail per device and account is cached locally. The encrypted cache holds up to 32 files or 32 MiB and uses a key in secure storage. Previews can be seen by anyone who opens the library, even when a password is required to reconnect. **Hide previews** clears saved thumbnails and stops capture. Removing a device or changing its address or account clears the old image. Temporary iPhone broadcasts use memory only.

### Hermes Agent Screens

The library shows a time-stamped snapshot for each visible running screen. Select the eye to watch, or click the preview or Connect to control it. Toggle the grid/list icon to hide all previews and stop requesting images. This preference is saved locally. Use Refresh or pull down to recheck the cards. Press and hold a preview to inspect the still image, pinch to zoom and drag to pan. Close the preview to return to the library.

- The screen-previews plugin preserves the native detail of a 1440 × 900 display. Larger screens are reduced with XRender to fit within 1440 × 960. The encoder adjusts JPEG quality and, for especially dense images, reduces dimensions to stay under 256 KiB. It never acquires a control lease, starts a screen or opens a VNC viewer.
- Visible cards check changing screens about every three seconds. Identical images extend the interval to six and then nine seconds. Switcher thumbnails check every six to twelve seconds. The Mac library continues refreshing while visible behind another app and stops when fully covered, minimized or hidden. A newly visible card rechecks a snapshot older than three seconds. The timestamp shows capture time, not live status.
- Each host serializes captures and shares a bounded RAM cache between viewers. Unchanged images return no image payload. The library and iPhone switcher share a single in-memory image and pending request per server and profile. Only visible previews request updates. Scrolling pauses refresh in that area. Hiding previews also turns off switcher thumbnails. Removed, stopped and signed-out screens are evicted. Profile names and favorites persist across launches. Thumbnails are never saved in the library database.
- On iOS and Android the pointer scales with desktop resolution, orientation and zoom. At fit it remains at least nine logical points tall.

## Control

| Action | iPhone |
| --- | --- |
| Move the pointer | Slide one finger anywhere on the screen area. Lift and continue to travel farther. |
| Left click or double click | Tap once or twice. |
| Right click | Tap with two fingers at once. |
| Scroll vertically or horizontally | Slide two fingers together. Touch again to stop momentum. |
| Select or drag | Place the pointer over the item or title bar. Tap once, then keep your finger down on the second tap and slide. Lift to drop. You can also hold and move, or turn on drag mode with the hand button. |
| Zoom | Pinch or spread. The view tracks the cursor and stops at the desktop edges. Tap the zoom button to fit again. |
| Type | Tap Keyboard to type directly. Composing text stays local until committed. Tap the grid above the keyboard for more keys. Use Send text for a longer passage. |
| Full screen | Tap the expand icon. Use the floating button to restore controls. |

### iPhone keyboard

Tap **Ctrl**, **Alt** or **Shift** to apply it to the next key. Combine modifiers in any order. Hold a modifier until its lock appears, then tap it to release. For example, lock Shift and hold an arrow to extend a selection. The arrows, Backspace, Delete, Page Up and Page Down repeat until you lift or slide away. Swipe the middle of the row for additional keys.

Tap the **grid** to expand the toolbar without closing the keyboard. Use the down arrow to collapse it. Short landscape layouts use a scrolling row to keep more of the desktop visible.

| Panel | Keys and actions |
| --- | --- |
| Edit | **Copy** and **Paste** transfer text or supported media between the screen and your phone. Ctrl+X and Ctrl+V use the remote clipboard. Select all, Undo, Redo, Find, Save and Address (Ctrl+L) send desktop shortcuts. |
| Move | Home, End, Page Up, Page Down, Insert, Delete, Super, Alt+Tab, Ctrl+Tab, Shift+Tab, Backspace and Enter. |
| F1–12 | All twelve function keys. Combine with modifiers as needed. |
| Shell | Ctrl+C interrupts a terminal command. Ctrl+R searches shell history. Ctrl+Shift+C and Ctrl+Shift+V use the terminal's remote clipboard shortcuts. Behavior depends on your shell and terminal. |
| #+= | Punctuation for paths, pipes, redirection and shell variables. |

### Pointer and desktop shortcuts

While you have control, the pointer follows the remote app. Links, text fields, resize handles, and custom cursors use the shape and click point supplied by the display server. Mac uses a native cursor at fit. The zoomed Mac viewer and iPhone draw the cursor over the desktop. It grows and shrinks with zoom while the click point stays aligned. Watch mode keeps the pointer in the screen stream. No additional Hermes plugin is required.

### Keyboard shortcuts

When connecting from Mac or an iPhone or iPad with a hardware keyboard to a Mac, Command stays Command and Control stays Control. For a Hermes desktop or another non-Mac target, Command maps to Control and Control maps to Super. From a non-Apple keyboard to a Mac, Control maps to Command and Super maps to Control. Other pairings retain the original modifiers. Only unmodified primary Copy and Paste shortcuts trigger clipboard transfer. Extra modifiers stay with the remote key combination.

On a Mac destination the mobile toolbar shows **Cmd** and **Ctrl** separately. Editing actions such as Select all, Undo, Redo and Find use Command. The **Shell** shortcuts always use literal Control.

Mac supports physical mouse input, trackpad scrolling, pinch to zoom and Command shortcuts. While controlling a zoomed screen, the Mac pointer hides over the remote canvas. It returns when you leave the canvas, switch windows, fit the screen or hand back control. **⌘A** selects all. **⌘C** copies a remote selection to this device. **⌘V** pastes from this device into the focused remote app. Use the Mac keyboard for Tab, Return and Escape. **Send text** is on the top toolbar when controlling a screen. The iPhone toolbar also provides Copy and Paste for manual transfers. Pointer and scroll speeds are adjustable on iPhone.

## Using an iPhone passkey on an agent screen

For a nearby host, use the remote browser’s standard [cross-device sign-in](https://support.apple.com/guide/iphone/iphf538ea8d0/ios). This requires no device management or Hermes extension. The [Bluetooth proximity check](https://fidoalliance.org/passkeys/) is between the phone and the computer running the remote browser. A VM needs access to a Bluetooth Low Energy adapter. Being near the Mac displaying the screen is only sufficient if the browser host is also nearby.

1. Take control of the screen and open the intended website in Chromium. Check the address and initiate the sign-in yourself.
2. Select **Use a phone or tablet** or **Use a passkey from another device**. Display the browser’s QR code on the Mac. If you started on iPhone, open the same screen in **Watch** on the Mac.
3. Scan the live code with iPhone Camera. Verify the website and account on the phone before approving. The signed-in page will be available to anyone who can use that remote desktop, including the agent after hand-back.

To check compatibility, open [passkey-check.html](tool/passkey-check.html) as a local file in Chromium **on the agent screen**. The page checks the browser’s WebAuthn hybrid transport flag. It makes no sign-in requests and sends no data. A positive result does not verify distance, site support or the presence of a matching passkey.

ScreenRobin does not forward Apple Passwords or Touch ID to remote websites. For a distant host, use the site's own second-device approval option where available. Keep your personal password vault off an agent-controlled desktop.

### Optional Chromium launcher for XFCE

On the Linux host, start the agent screens you plan to use. Run `sh tool/passkey-browser/install.sh` from this checkout as the Hermes desktop user. Each profile has its own XFCE menu. Run the installer again after starting a new profile for the first time. The launcher requires Python 3, Chromium or Google Chrome, and the standard `~/.hermes` directory layout. In the remote desktop, choose **Applications → Internet → Hermes Passkey Browser**. You can also launch it from a terminal inside the agent screen with `python3 ~/.local/share/hermes-passkey-browser/launch.py`.

The launcher checks for a listening RFB socket before selecting a screen. On Ubuntu with Snap Chromium, it uses the standard systemd user bus for Snap startup and pins the browser to the agent's X11 display. System services such as notifications can be shared with other sessions of that Linux user.

The launcher opens a persistent Chromium data directory for the current Hermes profile. Use the address bar in that window to visit the website. Existing browser sessions stay separate. With a nearby phone, the site's normal passkey prompt works in any compatible browser. For hosts without Bluetooth, the start page links to an optional [Bitwarden extension](https://bitwarden.com/help/storing-passkeys/). To use it, install it in this browser, use an agent-only account, then register an additional passkey on each supported site. The launcher does not install extensions or connect accounts.

The agent can access browser data under its Linux account. Lock the provider when finished. Before deleting or reusing a Hermes profile, sign out, remove any site access you no longer want and clear its browser data. The browser data persists separately under `~/.local/share/hermes-passkey-browser` or `~/snap/chromium/common/hermes-passkey-browser` for Snap Chromium. The same profile path reuses the same browser data.

## Automatic clipboard sync

**Screen settings → Sync clipboard automatically** is on by default for each supported screen. A previously saved off setting is respected. Copy as usual on either side, including from an app’s context menu, then paste in the destination app. Sync updates the clipboard without typing or pressing Paste. The toolbar can still transfer an existing item on demand.

**Copy across screens.** Open both connections and enable automatic sync on both. Copy a link on one screen, switch to the other window or tab, then use the destination desktop’s own **Paste** command. The switch updates the destination clipboard without typing. You can paste the same item on other connected screens by selecting them. This works even if the thumbnail strip is hidden.

Only the focused screen with control receives the item. Screens opened after the copy start with a fresh baseline. Watch mode, disconnected screens and screens with sync disabled do not receive it. The source must stay connected. A later change to your device clipboard supersedes the copy. If you switch to another local app to copy, return to the same viewer while it still has control.

**Use this only with trusted hosts.** Newly copied data can include passwords or private messages. Disable sync in that screen’s settings if you prefer manual transfers. The OS may ask for clipboard access. Selected files and folders still require an explicit transfer.

| Connection | Automatic sync |
| --- | --- |
| Agent Screens | UTF-8 text up to 256 KiB with the workspace plugin. Use the toolbar for media. |
| RDP | Unicode text when the server permits clipboard sharing. |
| VNC | Latin-1 text on compatible servers. Mac Screen Sharing uses UTF-8 when it offers Apple pasteboard sharing. |
| WebRTC desktop | Update both ends. Text and compatible inline media up to 24 MiB per media item. Windows and Linux support PNG images. Android viewers support text and compatible media shared as a single content URI while the app has focus. |
| WebRTC phone host | One-time text or media exchange with local approval. Keep ScreenRobin in the foreground. |

## Manual clipboard formats

One media item per transfer up to **24 MiB** or up to **256 KiB** of UTF-8 text. Supported representations include PNG, JPEG, GIF, WebP, MP4, MOV, M4A, MP3 and WAV. The source must put a supported format on the clipboard. Apple Photos may convert images. The destination must support the format. For video and audio, paste into a file manager. Remote file selection supports a single regular media file in a visible location under the Hermes user’s home directory. A link to a video is text.

On the Linux host the plugin provides MIME data and a temporary file for file managers. Paste promptly. This representation expires on ownership change or after about ten minutes. On Mac a temporary file backs Finder paste for ten minutes while the app runs. Live sound streaming is unavailable.

## Files and folders

Open **Screen settings** while controlling a screen. Choose **Send files and folders** on Apple devices, or **Send files** or **Send folder** on Windows, Linux and Android. You can also drop files on a Mac viewer and confirm the destination. Each batch creates a distinct folder in `~/Downloads/ScreenRobin/<profile>/Inbox` on the host. Existing profiles and older plugins may use `~/Downloads/Hermes Screens/<profile>` instead. For the other direction, choose **Open remote Outbox**, put the items in that folder on the remote desktop, then **Receive Outbox**. Choose where to save them in the system picker. The originals stay in the Outbox. The profile folders are a convenience under the same host user account, not an OS isolation boundary.

Batches support 512 MiB and 1,024 entries including folders. Hidden items and symbolic links are skipped inside folders. Transfers use 512 KiB chunks and stop if control changes. Keep the screen active until the transfer finishes. Cancel discards partial uploads and Retry restarts the batch. The host expires abandoned transfers after inactivity.

## Server installation

Use a Hermes Webapp with password authentication, HTTPS and working Agent Screens. The **agent-screens** plugin is separate from the Hermes checkout. It uses existing Webapp authentication and checks the current viewer, profile and X display for clipboard operations. No extra listening port is needed. It uses Xvnc, xsel, xprop, xdotool and the system Python 3 GTK 3 bindings.

For a new host, copy the folder `plugin/agent-screens` into `~/.hermes/plugins/` under the Hermes account. Run `hermes plugins enable --no-allow-tool-override agent-screens` for the Webapp’s default profile. The app prefers this plugin and can use the existing screen-clipboard plugin for text only. Without either plugin it discovers screens using the gateway. The original dashboard plugin can remain installed for browser users. Removing it may remove browser controls.

Version 1.1 of **agent-screens** is required for automatic return, text sync, alerts and file transfer. On upgrade, replace just this plugin directory and reload the plugin in the running Webapp. The authenticated plugin status route `/api/plugins/agent-screens/status` should report `"workspace": 1` and `"attention": true`. Reloading the standalone dashboard may leave a separate Webapp listener on the previous version. The host also needs xdg-open to show the Outbox.

For previews, copy `plugin/screen-previews` to `~/.hermes/plugins/screen-previews` on each host. Run `sh ~/.hermes/plugins/screen-previews/build.sh`, then `hermes plugins enable --no-allow-tool-override screen-previews`. The build needs a C compiler, pkg-config, X11, XRender and gdk-pixbuf development files. The helper is compiled for the host architecture. The original Hermes source is unchanged.

## Build and verification

Use Flutter 3.47.6 or a compatible newer version. Build Windows on Windows with Visual Studio Desktop development with C++. For Linux, install the Flutter desktop build dependencies, GTK 3, libsecret, X11, XTEST, PipeWire and libyuv development packages. On Ubuntu install `libgtk-3-dev libsecret-1-dev libxtst-dev libpipewire-0.3-dev libyuv-dev`. The desktop workflow builds Windows x64, Linux x64 and Linux ARM64 archives and checks that each client launches. Android requires the Android SDK and Java. The Android Gradle project uses local debug signing for test APKs. Configure your own signing key before distribution.

The Windows and Linux builds use CMake 3.20 or newer to download and verify FreeRDP and build the native bridge automatically. On Ubuntu add `libssl-dev libicu-dev zlib1g-dev libavcodec-dev libavutil-dev libva-dev`. Packaged Ubuntu 24.04 builds need the matching `libavcodec60 libavutil58` runtime libraries for RDP. On Windows set `VCPKG_ROOT` to the vcpkg directory and run `vcpkg install openssl:x64-windows-static-md "ffmpeg[core,avcodec]:x64-windows"` before building. Use the x64 Visual Studio toolchain.

Build Android on macOS or Linux with Bash, CMake 3.20+, Perl, Make, curl, shasum and the Flutter-selected Android NDK installed. Gradle builds OpenSSL and FreeRDP for the requested ABIs (ARM64, ARMv7 and x86_64 by default) under `build/rdp/android`. Allow extra time for the first build.

On Apple platforms use Xcode, CocoaPods and a development team able to sign for the destination device. Building the optional iPhone broadcast host requires the iOS 27 SDK and Swift 6.4 or newer. Choose your signing team and a unique bundle identifier for your iOS target in Xcode. You can set `DEVELOPMENT_TEAM` in the ignored `ios/Flutter/LocalSigning.xcconfig`. The clients load servers only from on-device preferences.

The WebRTC integration uses the MIT-licensed [flutter_webrtc](https://pub.dev/packages/flutter_webrtc) and [basic_utils](https://pub.dev/packages/basic_utils) packages. The [WebRTC SDK notice](native/webrtc/NOTICES.txt) ships with the app.

The SSH client uses [dartssh2](https://pub.dev/packages/dartssh2) and the terminal uses [xterm](https://pub.dev/packages/xterm). Both are MIT licensed.

Apple builds require CMake, Perl and the Xcode command line tools. Run the matching native build below before opening the workspace in Xcode and again after `flutter clean`. The script downloads checksum-pinned FreeRDP and OpenSSL source archives, then builds static libraries under `build/rdp`. The Mac command builds both Apple silicon and Intel. The iOS simulator omits RDP. [Third-party notices](native/rdp/NOTICES.txt) are included in the app assets.

```sh
flutter pub get
dart analyze lib test tool
flutter test --no-pub
# Choose the command for your target
flutter build windows --release
flutter build linux --release
flutter build apk --release
native/rdp/build.sh macosx && flutter build macos --release
native/rdp/build.sh iphoneos && flutter build ios --release
```

- The macOS RunnerTests target exercises two independently hosted Flutter windows and their close paths. Run it in Xcode. The private pasteboard test is `tool/mac_clipboard_qa.sh` after a Mac release build.
- `dart run tool/test_xvnc.dart user@host` runs an isolated desktop fixture with no TCP VNC listener. It requires GTK 3, TigerVNC, xauth, xev, ffmpeg and the clipboard utilities.
- `dart run tool/cursor_qa.dart user@host` checks the arrow, link, text, resize, translucent custom and hidden cursors in both quality and low-bandwidth modes on an isolated TigerVNC display. It uses Python 3, PyGObject, GTK 3 and xauth.
- Optional live checks use a private, ignored `.local.json` file with `HERMES_HOSTS` set to comma-separated `label|host:port|sha256hex` entries. Only the test tools read this file. Keep credentials out of build arguments. Use `HERMES_SSH_USER` if the lab server uses a different SSH username.
- The control tests use two disposable profiles named `screens-qa-1227` and `screens-qa-1227b`. Only run these tests on dedicated test profiles. Run `dart run tool/session_qa.dart` with and without the `second` argument, then `tool/live_qa.sh`. Run `dart run tool/session_qa.dart control` to time Connect from Watch and automatic hand-back and return. With the test screen still running, use `tool/live_qa.sh test/live_control.dart` for library, switcher and Mac window focus checks. Run `dart run tool/session_qa.dart workspace` for streaming and release checks. Run `dart run tool/session_qa.dart reconnect` to check recovery in Watch, and `tool/live_qa.sh test/live_keyboard.dart` to verify the iPhone viewer layout, input focus, keyboard resizing and a Unicode round trip against the remote GTK entry. Set `HERMES_QA_ENTRY=x,y` to a point inside the test entry in desktop pixels to also verify an arrow → text → arrow transition through the Hermes gateway. Use `tool/live_qa.sh test/live_files.dart` for the one-time upload, cancellation, retry and download checksum test on a fresh test folder. Use `stop` and `stop second` with the session tool before deleting those profiles. Credentials are prompted privately. The live widget test uses a test pasteboard and mock local storage with a real Hermes connection.

- `dart run tool/preview_qa.dart` and `tool/live_qa.sh test/live_previews.dart` verify a read-only preview on an existing test display. The first checks anonymous rejection and a repeated conditional request. The second checks high-resolution rendering and reuse of the image when the snapshot has not changed. `tool/preview_host_qa.py` exercises the plugin from its directory with the Hermes Python runtime.

- For a physical iPhone test, build the separate release entry point `tool/device_qa.dart` on a device with two signed-in servers and previews enabled. It watches their running default screens, checks rendered detail and refresh, hides and restores the switcher, then switches 20 times and disconnects. If the dedicated screens-qa-1227 profile is running, the device test also opens it to check the native keyboard and screen settings. The app writes timings and counts to `tmp/hermes-frames.txt` in its container. Reinstall the regular `lib/main.dart` release afterwards.
