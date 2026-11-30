# Android Setup – RTSP Cameras over Tailscale

This guide assumes the server-side `socat` services are already running and the Android device is connected to the same Tailscale network.

## 1. Install Android apps

Install:
- **Tailscale** – sign in to the same tailnet as the server.
- **Termux** – install from a trusted source such as F-Droid or the official Termux GitHub releases.
- **Termux:Widget** – install it from the same source as Termux.
- **mpv-android** – use this to play the camera streams.

Do not mix Termux and its add-ons from different distribution sources.

## 2. Create camera shortcuts

Open Termux and run:

```sh
mkdir -p ~/.shortcuts

cat > ~/.shortcuts/main_camera <<'EOF2'
#!/data/data/com.termux/files/usr/bin/sh
termux-open-url "rtsp://100.96.0.105:8554/live/ch00_0"
EOF2

cat > ~/.shortcuts/mini_camera <<'EOF2'
#!/data/data/com.termux/files/usr/bin/sh
termux-open-url "rtsp://100.96.0.105:8555/live/ch00_0"
EOF2

chmod +x ~/.shortcuts/main_camera ~/.shortcuts/mini_camera
```

## 3. Add the home-screen widget

1. Add **Termux:Widget** to the Android home screen.
2. Refresh the widget, if needed.
3. Tap `main_camera` or `mini_camera` to open that stream in mpv.

## 4. Troubleshooting

- Confirm Tailscale is connected on Android.
- Confirm the server is online and both `socat` services are active.
- Test each stream by opening its RTSP URL directly in mpv.

| Camera | RTSP URL |
|---|---|
| Main | `rtsp://100.96.0.105:8554/live/ch00_0` |
| Mini | `rtsp://100.96.0.105:8555/live/ch00_0` |
