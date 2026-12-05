# Camera support with vSouchi

[vSouchi](https://github.com/lumaparallax/vsouchi) exposes Android cameras as a virtual V4L2 device (`/dev/video0`) without root. Termux Desktop supports this integration only on **aarch64**, with **Android 8 or later**.

## Enable during installation

1. Install the release [vSouchi Android APK](https://github.com/lumaparallax/vsouchi/releases/latest/download/vsouchi-arm64-v8a.apk).
2. Camera support defaults to **yes**, including Generic installations. Choose **Custom** to opt out, or set `enable_vsouchi=n` in a local installation config.
3. Grant the camera permission when vSouchi first starts. If no prompt appears, grant it in Android **App Info / Settings**.

The installer checks the APK using Android's package manager, like Termux:API, and extracts the release runtime bundle into `~/.vsouchi`.

If the APK is missing, you can choose **continue anyway**, just like with Termux:API. The runtime is still installed and `enable_vsouchi=y` is retained: the desktop launches without camera support, and installing the APK later enables camera support on the next desktop launch. Unsupported architectures and failed runtime downloads skip camera support without blocking installation.

`tx11start`, `vncstart`, and `gui --display` start the daemon and preload `libvsouchi.so` for the desktop session. Applications launched from that desktop inherit camera support; unrelated Termux shells are not modified.

## Test from Termux

For a standalone terminal, start the daemon manually:

```bash
$HOME/.vsouchi/vsouchi.sh > /dev/null 2>&1 &
```

Install `v4l-utils` from the Termux root-package repository (this does not require rooting the device):

```bash
pkg install root-repo
pkg install v4l-utils
LD_PRELOAD="$HOME/.vsouchi/libvsouchi.so${LD_PRELOAD:+:$LD_PRELOAD}" v4l2-ctl --all
```

With FFplay installed, preview the camera:

```bash
LD_PRELOAD="$HOME/.vsouchi/libvsouchi.so${LD_PRELOAD:+:$LD_PRELOAD}" ffplay -f v4l2 -i /dev/video0 -video_size 640x480
```

## PRoot and chroot applications

When enabled, `pdrun` and the generated distro login command (for example, `debian`) start the same daemon, copy `libvsouchi-glibc.so` into Termux's temporary directory, and use `VDEV_PATH=/tmp/vdev` with the **glibc** shim inside the container. Both PRoot and chroot launchers add these variables through their backend's `login --env` options, so interactive logins keep the user's configured shell. The existing `--shared-tmp` option makes those files accessible. The Termux/Bionic shim is not passed to the host-side distro launcher.

With `v4l-utils` installed in the distro:

```bash
pdrun v4l2-ctl -D
```

Or use the generated login shortcut, then run the command inside the distro:

```bash
debian
v4l2-ctl -D
```

For a manual `proot-distro` login, follow the upstream steps:

```bash
cp "$HOME/.vsouchi/libvsouchi-glibc.so" "$TMPDIR/"
proot-distro login debian --shared-tmp
VDEV_PATH=/tmp/vdev LD_PRELOAD=/tmp/libvsouchi-glibc.so v4l2-ctl -D
```

Chroot uses the same glibc shim and shared temporary directory; chroot itself still requires root. Actual camera capture needs device testing with either backend. Upstream warns that PRoot's `udev` and `/dev/*` detection support is limited: some applications may fail, and OBS Studio in PRoot can segfault.

## Camera controls and troubleshooting

Run these commands in an enabled desktop terminal, or prefix them with the Termux `LD_PRELOAD` shown above:

```bash
v4l2-ctl --list-inputs
v4l2-ctl -i 1                         # Select a camera input
v4l2-ctl --set-ctrl=rotate=90          # Or 270
v4l2-ctl --set-ctrl=horizontal_flip=1
v4l2-ctl --set-ctrl=vertical_flip=1
```

- Disable Android battery optimizations for vSouchi if frames stall or freeze in the background.
- Startup output is saved in `~/.vsouchi/vsouchi.log`.
- vSouchi automatically terminates when Termux exits. To stop it manually, use the upstream command `pkill -f vsouchi`. Restarting it resets camera controls.
- To disable automatic camera support, set `enable_vsouchi=n` in `$PREFIX/etc/termux-desktop/configuration.conf`, stop the daemon, and restart the desktop. The Android APK and runtime files are retained.

See the [upstream README](https://github.com/lumaparallax/vsouchi#readme) for further details.
