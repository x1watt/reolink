# reolinkside — LAN Reolink doorbell viewer

A Flutter app that watches a Reolink video doorbell over the local network and,
the moment someone presses the button, raises a notification and puts the live
camera on screen with two-way audio. No cloud, no Reolink account, no port
forwarding: every packet stays on the LAN.

Built against a **Reolink Video Doorbell WiFi (D340W)**, firmware
`v3.0.0.4662_2508071282`.

## How it works

| Need | Mechanism |
|------|-----------|
| Find the doorbell after DHCP moves it | Last known IP, then a /24 sweep of TCP 9000/80 confirmed by an unauthenticated `GetDevInfo` returning `rspCode -6`, then a serial/MAC match |
| Detect the ring | Poll `api.cgi cmd=GetEvents`, rising edge of `visitor.alarm_state` |
| Detect a person | Same reply, `ai.people.alarm_state` |
| Video and door audio | RTSP `rtsp://<ip>:554/Preview_01_sub` (or `_main`), played by media_kit/libmpv over TCP |
| Talk back | Our own RTSP client opens the ONVIF audio backchannel and streams G.711 µ-law RTP to `track3` |
| Detection zone | 80x60 grid written to the camera with `SetMdAlarm` and `SetAiAlarm`, so filtered-out movement never reaches the app |
| Dwell filter | `AiAlarm.stay_time`, the camera's own "must linger N seconds" filter |
| XPRS bridge | on a button press, UDP-broadcasts an XPRS message to `255.255.255.255:4242` so every XPRS station on the LAN hears it |
| Snapshot | `api.cgi cmd=Snap`, used for the notification thumbnail and the saved capture |
| Keeping the picture alive | the live view watches mpv's own playback clock once a second and re-opens the stream, with backoff and no attempt limit, whenever frames stop arriving |
| Clip | ffmpeg `-c copy` off the RTSP stream |

ONVIF events are deliberately unused: the D340W reports `FixedTopicSet` with
motion topics only and no visitor topic, so it cannot deliver a button press.
See `doc/device-capabilities.md` for the full probe.

## The live view heals itself

A doorbell on WiFi drops RTSP sessions, reboots and changes address, so the
live view assumes the stream will break and never ends up in a state that only
an app restart can leave:

- mpv's playback clock is checked every second. A picture that stops advancing
  for a few seconds is a dead stream, however healthy it looks, and the view
  re-opens it: 1s, 2s, 4s, 8s, then every 15s, for as long as the view is open.
- ffmpeg's RTSP socket timeout (`demuxer-lavf-o: timeout=5000000`) is set, so a
  silently dropped TCP session ends the stream instead of hanging the demuxer
  forever on the last frame.
- While the window sits in the tray the stream is stopped and the camera's
  session is handed back; it comes up again when the window is raised. The
  doorbell only allows a few concurrent sessions.
- A ring that arrives while the live view is already open forces a re-open, so
  what you see when the window jumps up is the door now, not a stale frame.
- After three failed attempts on the main stream it falls back to the 640x480
  substream; the HD button forces it back.
- Whenever the picture is not known to be current the view says so: a
  reconnecting overlay with the reason and a fresh still labelled with its age,
  or a `FROZEN 4s` badge. A frozen frame is never presented as live.
- Clips are recorded one at a time and `max session` (-5) is waited out rather
  than hammered, so a burst of motion cannot starve the live view.

## Camera setup

In the Reolink app, under Settings → Network → Advanced → Port Settings,
enable **HTTP**, **RTSP** and **ONVIF**. Recent firmware ships with all three
off, which leaves only the proprietary port 9000 reachable.

## Credentials

They are never stored in this repository. On desktop the app reads

    ~/.secrets/reolink/credentials.json

(override the path with the `REOLINK_SECRETS` environment variable):

    {
      "host": "192.168.178.142",
      "username": "admin",
      "password": "...",
      "port": 80,
      "rtsp_port": 554,
      "onvif_port": 8000
    }

The file is written mode 600 in a directory mode 700. `secrets/`, `*.env` and
similar are also in `.gitignore` as a second line of defence. On Android, where
there is no such directory, the values go to the platform's shared preferences
instead, entered through the Settings screen.

## Installing and autostart

    tool/install-linux.sh              # build, install to ~/.local, start at login
    tool/install-linux.sh --no-auto    # install without autostart
    tool/install-linux.sh --uninstall

The autostart entry launches with `--start-minimized`, so it polls from login
without putting a window in front of you, and raises itself on a trigger.

It lives in the **system tray**: closing the window hides it there (the
doorbell keeps being watched), and the icon shows a red badge with the number
of alerts you missed while away — cleared when you bring the window up.

Clicking the tray icon opens a menu: **Open live view** (the doorbell screen),
**Open window**, **Mute for 6 hours** / **Unmute**, **Test ring**, **Quit**.
Muting silences notifications, chime and popups for six hours (events are still
recorded and badged), then unmutes automatically.

Note on GNOME: its shell shows the tray menu on *both* left- and right-click and
never delivers a plain single-click to apps, so "Open live view" is the menu's
top item rather than a one-click action. On KDE and most other desktops a
left-click activates directly.

## Running from source

    flutter run -d linux

Requirements on Linux: `libmpv` (video), `arecord` from alsa-utils (microphone
for talk-back), `libayatana-appindicator3-dev` (system-tray icon via system_tray, build-time),
and optionally `ffmpeg` for clip recording.

## Command line tools

    python3 tool/scan_lan.py             # port-scan the LAN
    python3 tool/probe_camera.py         # log in and dump the camera's config
    python3 tool/watch_events.py 120     # print every event transition for 120 s
    dart run tool/talk_test.dart tone 3  # send a 3 s tone to the door speaker
    dart run tool/talk_test.dart mic 10  # send 10 s of microphone to the door
    python3 tool/probe_camera.py --logout   # release the cached camera session
    python3 tool/xprs_send.py "Someone at the door" --send   # broadcast an XPRS message

The camera allows only a few concurrent logins and answers `max session` (-5)
once they run out, which locks out the Reolink phone app too. Both the app and
the tools hand their tokens back; see `doc/device-capabilities.md` section 8.

## Tests

    flutter test
