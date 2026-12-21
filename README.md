# vm-spice-autoresize

Your Linux VM's screen follows the size of the virt-manager window, also in XFCE, MATE,
LXQt and other X11 desktops where this does not work out of the box.

https://github.com/user-attachments/assets/014fcb23-1152-4a54-925e-fb0df21bb664

GNOME guests resize together with the window, while XFCE and MATE keep their old
resolution. This small background script closes the gap: resize the window, and a second
later the guest switches to exactly that size. It is one bash script: no root, nothing
to compile.

## Setup

### 1. Host: virt-manager

1. In the VM's hardware details, **Display**: type **Spice server** (the default).
2. **Video**: model **Virtio** (the default) or **QXL**.
3. In the VM's console window: **View → Scale Display → Auto resize VM with window**.
   It is off by default. To turn it on for all VMs:
   **Edit → Preferences → Console → Resize guest with window: On**.

### 2. Guest: install spice-vdagent

Without the SPICE guest agent, virt-manager does not send the window size to the guest.

```bash
sudo apt install spice-vdagent       # Debian, Ubuntu, Linux Mint
sudo dnf install spice-vdagent       # Fedora
sudo pacman -S spice-vdagent         # Arch Linux
sudo zypper install spice-vdagent    # openSUSE
```

### 3. Guest: start spice-vdagent

```bash
sudo systemctl enable --now spice-vdagentd
```

This starts the agent now and at every boot. Then log out and back in: the agent's
per-session part starts at login.

### 4. Guest: install vm-spice-autoresize

Clone this repository (or download the ZIP from the **Code** button) and run in its folder:

```bash
bash install.sh
```

The installer sets the helper up for your user (`~/.local/bin`, `~/.config/autostart`),
starts it, and from then on it starts at every login. If spice-vdagent is missing, the
installer stops and tells you how to install it.

### 5. Try it

Resize the VM window. The guest follows within a second or two.

## Compatibility

| | Supported | Not needed or not supported |
|---|---|---|
| **Guest desktop** | XFCE ✅ · MATE · LXQt · LXDE · i3, Openbox¹ | GNOME, KDE Plasma, Budgie, Pantheon resize by themselves; usually Cinnamon too |
| **Session** | X11 | Wayland |
| **Video model** | Virtio ✅ · QXL | VGA, Bochs, Cirrus |
| **Viewer** | virt-manager ✅ · virt-viewer · GNOME Boxes | VNC, RDP |
| **Hypervisor** | QEMU/KVM with SPICE | VirtualBox, VMware, Hyper-V: use their own guest tools |

✅ tested: Arch Linux host, Linux Mint 22.3 XFCE guest. The rest relies on the same
mechanism but has not been tested yet. Reports are welcome. Any distribution with
bash 4.4+, xrandr, udevadm and flock will do: Mint, Ubuntu flavours, Debian, Fedora,
Arch, openSUSE and others.

¹ In i3, autostart entries are run by dex: the default i3 config starts it, and it
comes with i3 on Debian, Ubuntu, Mint and Fedora. Without dex (for example on Arch),
add `exec --no-startup-id spice-vdagent` and
`exec --no-startup-id ~/.local/bin/vm-spice-autoresize` to `~/.config/i3/config`.
In other window managers, add `vm-spice-autoresize &` to their startup file.

## Usage

```bash
vm-spice-autoresize --status            # diagnostics
vm-spice-autoresize --once              # switch to the window size now
journalctl -t vm-spice-autoresize -f    # log, one line per change
```

To pause the helper, for example to keep a resolution you chose yourself, create
`~/.config/vm-spice-autoresize.disable`. Delete the file to resume.

Right after the first install, `~/.local/bin` may not be in your PATH until you log in again.
Until then, use the full path `~/.local/bin/vm-spice-autoresize`.

## Troubleshooting

- **Start with `vm-spice-autoresize --status`.** Its `verdict` line says what is missing.
- **Check that the size reaches the guest.** Resize the window while running
  `udevadm monitor --udev --subsystem-match=drm`. No `change` lines means the size does
  not reach the guest: recheck setup steps 1 to 3.
- **A saved display configuration can pin the resolution.** In XFCE, do not save a display
  profile in the VM. In MATE, delete `~/.config/monitors.xml`.

## Limitations

- The login screen keeps its size: the guest agent connects only after you log in.
- A resolution you pick by hand lasts until the next window resize or login. Pause the
  helper to keep it.
- If auto-resize is off on the host, the helper still switches to the size stored in
  the VM (1280x800 after power-on) at every login. Pause or uninstall it in that case.

## How it works

virt-manager sends the window size, QEMU stores it as the virtual monitor's preferred mode,
and the guest kernel sends a DRM "change" event. GNOME and KDE switch to that mode by
themselves; XFCE, MATE and LXQt don't. vm-spice-autoresize listens for the event and runs
`xrandr --output Virtual-1 --auto`.

## Uninstall

```bash
bash install.sh --uninstall
```

For all users, install with `sudo bash install.sh --system` and remove with
`sudo bash install.sh --system --uninstall`.

## Development

`bash tests/run-tests.sh` runs the test suite against fake system tools. It is safe to run
and changes nothing on the system. GitHub Actions runs it on every push.

## License

[MIT](LICENSE)
