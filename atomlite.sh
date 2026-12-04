#!/usr/bin/env bash
# =============================================================================
#  AtomLite - a Debian 13 ("trixie") live + installable ISO for old Atom netbooks
#
#  Target hardware: Intel Atom N455 (1 core / 2 threads, 64-bit), Intel GMA 3150
#  graphics (Pineview), 1-2 GB DDR3, 250 GB HDD, legacy BIOS boot.
#
#  bash build-atomlite.sh docker        build the ISO inside a debian:trixie container
#                                       (any Linux with Docker; easiest and safest)
#  sudo bash build-atomlite.sh build    build the ISO on a Debian 12/13 machine
#                                       (~15 GB free disk, 30-90 minutes)
#  sudo bash build-atomlite.sh setup    no ISO: turn an existing minimal Debian 13
#                                       install on the netbook into AtomLite
#  bash build-atomlite.sh gen           only write the live-build config tree so you
#                                       can read or edit it before building
#
#  Options (environment variables), e.g.  WITH_OFFICE=1 bash build-atomlite.sh docker
#    WITH_WINE=1     setup mode only: also install Wine + 32-bit libs (default 0)
#    WITH_OFFICE=1   add AbiWord + Gnumeric                        (default 0)
#    LIVE_TIMEZONE=Asia/Kolkata   LIVE_LOCALE=en_US.UTF-8   LIVE_KEYMAP=us
#    MIRROR=http://deb.debian.org/debian/
#
#  Result: ./AtomLite-trixie-amd64-YYYYMMDD.iso (+ .sha256).
#  Write it to a USB stick with dd / balenaEtcher / Rufus ("DD image" mode).
#
#  STATUS: passes its offline dry-run checks (apt, live-build, curl and docker were stubbed),
#  but it has NOT been build-tested end to end: the authoring sandbox had no live-build,
#  debootstrap or Debian mirror. If a real build fails, the last lines of build.log say why.
#  The option names passed to 'lb config' were checked against the trixie lb_config man page
#  (e.g. --architecture is singular there).
#  script revision: atomlite-rev-2   (the GitHub workflow looks for this marker)
# =============================================================================
set -Eeuo pipefail
umask 022   # a restrictive umask on the build host can leave "/" at 0750 in the image

# ----------------------------- settings --------------------------------------
DISTRO_NAME="${DISTRO_NAME:-AtomLite}"
SUITE="${SUITE:-trixie}"
MIRROR="${MIRROR:-http://deb.debian.org/debian/}"
LIVE_TIMEZONE="${LIVE_TIMEZONE:-Asia/Kolkata}"
LIVE_LOCALE="${LIVE_LOCALE:-en_US.UTF-8}"
LIVE_KEYMAP="${LIVE_KEYMAP:-us}"
WITH_WINE="${WITH_WINE:-0}"
WITH_OFFICE="${WITH_OFFICE:-0}"
WORKDIR="$(readlink -m "${WORKDIR:-$PWD/atomlite-build}")"
OUTDIR="$(readlink -m "${OUTDIR:-$PWD}")"
DESTDIR="${DESTDIR:-}"                       # setup mode: apply to this root instead of /
OS_RELEASE="${OS_RELEASE:-/etc/os-release}"  # overridable for dry-run tests
EXTRAS_MISSING=""                            # filled in by write_extras

SCRIPT_PATH="$(readlink -f "${BASH_SOURCE[0]}")"

BUILD_DEPS="live-build debootstrap squashfs-tools xorriso mtools dosfstools isolinux
  syslinux-common syslinux-utils grub-pc-bin grub-efi-amd64-bin grub-common
  ca-certificates zstd cpio rsync gnupg debian-archive-keyring curl xz-utils"

# ----------------------------- helpers ---------------------------------------
log()  { printf '\033[1;32m==>\033[0m %s\n' "$*"; }
warn() { printf '\033[1;33mWARN:\033[0m %s\n' "$*" >&2; }
die()  { printf '\033[1;31mERROR:\033[0m %s\n' "$*" >&2; exit 1; }

usage() {
cat <<'EOF_USAGE'
AtomLite builder (Debian 13 for Intel Atom N455 netbooks)

  bash build-atomlite.sh docker        build the ISO in a debian:trixie container (needs Docker)
  sudo bash build-atomlite.sh build    build the ISO on a Debian 12/13 host (~15 GB disk, ~1 h)
  sudo bash build-atomlite.sh setup    convert an existing minimal Debian 13 install (no ISO)
  bash build-atomlite.sh gen           only write the live-build tree (to inspect or edit it)

Options (environment variables):
  WITH_WINE=1  WITH_OFFICE=1  LIVE_TIMEZONE=Asia/Kolkata  LIVE_LOCALE=en_US.UTF-8
  LIVE_KEYMAP=us  MIRROR=http://deb.debian.org/debian/  WORKDIR=...  OUTDIR=...
EOF_USAGE
}

need_root() {   # usage: need_root <command> [args...]   (re-runs this script via sudo)
  if [ "$(id -u)" -ne 0 ]; then
    command -v sudo >/dev/null 2>&1 || die "Please run as root (sudo was not found)."
    exec sudo -E bash "$SCRIPT_PATH" "$@"
  fi
}

# put <mode> <path-inside-the-image>   (file content on stdin)
put() {
  local mode="$1" dest="$WORKDIR/config/includes.chroot/$2"
  mkdir -p "$(dirname "$dest")"
  cat > "$dest"
  chmod "$mode" "$dest"
}

# list_packages <files...>  ->  one package name per line, comments stripped
list_packages() {
  grep -hv '^[[:space:]]*\(#\|$\)' "$@" | sed 's/[[:space:]]*#.*$//' | tr -s ' \t\n' '\n' | sed '/^$/d'
}

# ----------------------------- the config tree --------------------------------
write_tree() {
  log "Writing live-build configuration to $WORKDIR"
  rm -rf "$WORKDIR/config/includes.chroot" "$WORKDIR/config/includes.installer" \
         "$WORKDIR/config/hooks" "$WORKDIR/config/package-lists"
  mkdir -p "$WORKDIR/auto" "$WORKDIR/config/package-lists" \
           "$WORKDIR/config/hooks/normal" "$WORKDIR/config/includes.installer"

  # ---- auto/config: every lb option lives here -------------------------------
  cat > "$WORKDIR/auto/config" <<'EOF_AUTOCONFIG'
#!/bin/sh
set -e
# squashfs uses zstd: it decompresses much faster than xz on a 1.66 GHz Atom.
lb config noauto \
    --mode debian \
    --distribution @SUITE@ \
    --architecture amd64 \
    --archive-areas "main contrib non-free non-free-firmware" \
    --mirror-bootstrap "@MIRROR@" \
    --mirror-chroot "@MIRROR@" \
    --mirror-binary "@MIRROR@" \
    --binary-image iso-hybrid \
    --debian-installer live \
    --debian-installer-gui true \
    --debian-installer-distribution @SUITE@ \
    --firmware-chroot false \
    --firmware-binary false \
    --memtest none \
    --win32-loader false \
    --apt-source-archives false \
    --chroot-squashfs-compression-type zstd \
    --iso-application "@NAME@" \
    --iso-publisher "@NAME@ - a Debian remix for Atom netbooks" \
    --iso-volume "@NAME@ 13" \
    --bootappend-live "boot=live components quiet locales=@LOCALE@ keyboard-layouts=@KEYMAP@ timezone=@TZ@ hostname=atomlite" \
    "${@}"
EOF_AUTOCONFIG
  sed -i -e "s|@SUITE@|$SUITE|g" -e "s|@MIRROR@|$MIRROR|g" -e "s|@NAME@|$DISTRO_NAME|g" \
         -e "s|@LOCALE@|$LIVE_LOCALE|g" -e "s|@KEYMAP@|$LIVE_KEYMAP|g" -e "s|@TZ@|$LIVE_TIMEZONE|g" \
         "$WORKDIR/auto/config"
  chmod +x "$WORKDIR/auto/config"

  # ---- package lists ----------------------------------------------------------
  # CORE (chroot_install = kept on the disk-installed system too). Every name is checked against the
  # suite's package index before the build starts, so a typo fails in seconds, not after an hour.
  cat > "$WORKDIR/config/package-lists/atomlite.list.chroot_install" <<'EOF_PKGS'
# ---- base / network ----
sudo
systemd-timesyncd
network-manager
network-manager-gnome
wpasupplicant
iw
rfkill
wireless-regdb
ca-certificates
locales
keyboard-configuration
console-setup
tzdata
curl
wget
usbutils
pciutils
less
nano
unzip
zip
bzip2
xz-utils
rsync
bash-completion
parted
gparted
ntfs-3g
exfatprogs
dosfstools
udisks2
gvfs
upower
acpi

# ---- CPU microcode + firmware for the Wi-Fi / Ethernet / Bluetooth chips netbooks of this era use ----
intel-microcode
firmware-linux-free
firmware-linux-nonfree
firmware-misc-nonfree
firmware-atheros
firmware-brcm80211
firmware-realtek
firmware-iwlwifi

# ---- graphics: GMA 3150 (Pineview, Intel Gen3) = kernel i915 + Mesa i915 + Intel X driver; fbdev/vesa as fallbacks ----
xserver-xorg-core
xserver-xorg-input-libinput
xserver-xorg-video-intel
xserver-xorg-video-fbdev
xserver-xorg-video-vesa
x11-xserver-utils
libgl1-mesa-dri
libglx-mesa0
mesa-utils

# ---- desktop: LXQt (light), Openbox window manager, LightDM login screen ----
lxqt
openbox
lightdm
lightdm-gtk-greeter
qterminal
xdg-utils
xdg-user-dirs
fonts-dejavu-core
fonts-liberation2

# ---- sound / video ----
pipewire-audio
alsa-utils
mpv

# ---- apps ----
firefox-esr
geany

# ---- Python & coding ----
python3
python3-pip
python3-venv
python3-dev
python3-tk
git
build-essential
EOF_PKGS

  # Live session only (chroot_live; never installed by `setup`): desktop launcher for the disk installer.
  cat > "$WORKDIR/config/package-lists/atomlite-live.list.chroot_live" <<'EOF_LIVE'
debian-installer-launcher
EOF_LIVE

  # OPTIONAL extras. ISO build: the names that exist in the suite become a package list (write_extras).
  # setup mode: installed best-effort by the hook. Unavailable names are reported, never fatal.
  put 0644 usr/share/atomlite/optional-packages.txt <<'EOF_OPT'
# Desktop niceties
featherpad
lximage-qt
lxqt-archiver
pavucontrol-qt
screengrab
obconf-qt
oxygen-icon-theme
adwaita-icon-theme
libqt6svg6
# Python / coding extras
thonny
idle
python3-pygame
ipython3
pipx
vim
# Tools
systemd-zram-generator
htop
tree
ncdu
p7zip-full
tlp
earlyoom
smartmontools
hdparm
# Games that really run on a GMA 3150 (DOS, Doom, 2D, light OpenGL)
dosbox
scummvm
chocolate-doom
freedoom
supertux
EOF_OPT
  if [ "$WITH_OFFICE" = 1 ]; then printf 'abiword\ngnumeric\n' >> "$WORKDIR/config/includes.chroot/usr/share/atomlite/optional-packages.txt"; fi

  # ---- tuning for 1-2 GB RAM, one slow core and a spinning disk ----------------
  put 0644 etc/systemd/zram-generator.conf <<'EOF_ZRAM'
# Compressed swap in RAM (lz4 is the cheapest on an Atom)
[zram0]
zram-size = ram / 2
compression-algorithm = lz4
swap-priority = 100
EOF_ZRAM

  put 0644 etc/sysctl.d/99-atomlite.conf <<'EOF_SYSCTL'
# zram swap is cheap, disk swap is not
vm.swappiness = 100
vm.page-cluster = 0
vm.vfs_cache_pressure = 50
# smaller write bursts on a slow HDD
vm.dirty_background_ratio = 5
vm.dirty_ratio = 15
EOF_SYSCTL

  put 0644 etc/udev/rules.d/60-atomlite-ioscheduler.rules <<'EOF_UDEV'
# Spinning disks: BFQ keeps the desktop responsive while something is writing
ACTION=="add|change", KERNEL=="sd[a-z]", ATTR{queue/rotational}=="1", ATTR{queue/scheduler}="bfq"
EOF_UDEV

  put 0644 etc/systemd/journald.conf.d/atomlite.conf <<'EOF_JOURNAL'
[Journal]
SystemMaxUse=64M
RuntimeMaxUse=32M
EOF_JOURNAL

  put 0644 etc/lightdm/lightdm.conf.d/50-atomlite.conf <<'EOF_LIGHTDM'
[Seat:*]
user-session=lxqt
autologin-session=lxqt
EOF_LIGHTDM

  put 0644 etc/mpv/mpv.conf <<'EOF_MPV'
# Atom N455 + GMA 3150: no hardware video decoding and weak OpenGL -> plain XVideo output.
# 480p/720p H.264 is fine; 1080p will stutter.
vo=xv,x11
hwdec=no
framedrop=vo
EOF_MPV

  # ---- graphics: make Debian 13 use the *hardware* i915 driver on Intel Gen3 GPUs ----
  # Debian mailing-list reports show Mesa 25 on GMA 945/3150-class chips can silently fall back to the
  # llvmpipe SOFTWARE renderer; forcing the Intel X driver with its i915 DRI driver restores OpenGL 2.1
  # in hardware. Applied only when a Gen3 Intel GPU is present, and easy to switch off (see README).
  put 0755 usr/local/sbin/atomlite-gfx-detect <<'EOF_GFXDETECT'
#!/bin/sh
CONF=/etc/X11/xorg.conf.d/20-atomlite-intel-gen3.conf
# PCI ids: 915G 915GM E7221 945G 945GM 945GME G33 Q35 Q33 Pineview-G Pineview-M (GMA 3150)
GEN3_IDS="2582 258a 2592 2772 27a2 27ae 29b2 29c2 29d2 a001 a011"

remove_conf() { rm -f "$CONF"; exit 0; }

[ -e /etc/atomlite-no-gfx-tweak ] && remove_conf
grep -qw 'atomlite.nogfx' /proc/cmdline 2>/dev/null && remove_conf

found=0
for dev in /sys/bus/pci/devices/*; do
    [ "$(cat "$dev/vendor" 2>/dev/null)" = "0x8086" ] || continue
    case "$(cat "$dev/class" 2>/dev/null)" in 0x03*) ;; *) continue ;; esac
    id="$(cat "$dev/device" 2>/dev/null)"; id="${id#0x}"
    case " $GEN3_IDS " in *" $id "*) found=1 ;; esac
done
[ "$found" = 1 ] || remove_conf

mkdir -p "$(dirname "$CONF")"
cat > "$CONF" <<'EOF_CONF'
# Written at every boot by atomlite-gfx-detect because an Intel Gen3 GPU (GMA 3150 etc.) was found.
# Disable:  sudo touch /etc/atomlite-no-gfx-tweak      (or boot with atomlite.nogfx)
Section "Device"
    Identifier "AtomLite Intel Gen3"
    Driver     "intel"
    Option     "AccelMethod" "UXA"
    Option     "DRI" "i915"
EndSection
EOF_CONF
exit 0
EOF_GFXDETECT

  put 0644 etc/systemd/system/atomlite-gfx-detect.service <<'EOF_GFXUNIT'
[Unit]
Description=AtomLite: configure X.Org for Intel Gen3 graphics
DefaultDependencies=no
After=local-fs.target
Before=display-manager.service

[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=/usr/local/sbin/atomlite-gfx-detect

[Install]
WantedBy=sysinit.target
EOF_GFXUNIT

  # ---- optional gaming extras (Wine / Steam) ------------------------------------
  put 0755 usr/local/bin/atomlite-gaming-setup <<'EOF_GAMING'
#!/bin/sh
# Optional extras for tinkerers: Wine and Valve's Steam installer (needs internet).
# NOTE: the Atom N455's GMA 3150 GPU is far below what Left 4 Dead, Assassin's Creed or
# (probably) GTA San Andreas under Wine need - see /usr/share/doc/atomlite/README.txt
set -e
[ "$(id -u)" -eq 0 ] || exec sudo "$0" "$@"
wine=0; steam=0
[ $# -eq 0 ] && { wine=1; steam=1; }
for a in "$@"; do
    case "$a" in
        --wine)  wine=1 ;;
        --steam) steam=1 ;;
        *) echo "usage: $0 [--wine] [--steam]" >&2; exit 2 ;;
    esac
done
dpkg --add-architecture i386
apt-get update
[ "$wine" = 1 ]  && apt-get install -y wine wine32:i386 winetricks cabextract
[ "$steam" = 1 ] && apt-get install -y steam-installer
echo "Done. Wine: run 'winecfg' once. Steam: start it from the menu (it downloads itself on first run)."
exit 0
EOF_GAMING

  put 0644 usr/share/applications/atomlite-gaming-setup.desktop <<'EOF_DESKTOP'
[Desktop Entry]
Type=Application
Name=Install Wine / Steam (optional)
Comment=Installs Wine and the Steam installer (needs internet; see README first)
Exec=atomlite-gaming-setup
Icon=applications-games
Terminal=true
Categories=Game;System;
EOF_DESKTOP

  # ---- identity, README, Python example ----------------------------------------
  put 0644 etc/atomlite-release <<EOF_REL
NAME="$DISTRO_NAME"
VERSION="13 ($SUITE)"
BASED_ON="Debian GNU/Linux 13"
TARGET="Intel Atom N455 netbook: GMA 3150, 1-2 GB RAM, HDD"
EOF_REL

  put 0644 usr/share/doc/atomlite/README.txt <<'EOF_README'
AtomLite - Debian 13 tuned for Intel Atom N455 netbooks
=======================================================

Live session login: user "user", password "live" (live session only).
Install to disk:    use the installer entry in the boot menu, or the "Install Debian" launcher in the menu.

YOUR HARDWARE
  CPU  Atom N455: 1 core / 2 threads, 1.66 GHz          RAM  2 GB maximum (zram swap is on)
  GPU  Intel GMA 3150 (Pineview): OpenGL 2.1 at best, no Vulkan

CHECK 3D ACCELERATION
  glxinfo -B | grep -i renderer
  Good: the renderer mentions "i915".   Bad: "llvmpipe" (software rendering, very slow).
  On Gen3 Intel GPUs this system writes /etc/X11/xorg.conf.d/20-atomlite-intel-gen3.conf at boot.
  If X will not start: press Ctrl+Alt+F2, log in, then run
      sudo touch /etc/atomlite-no-gfx-tweak && sudo rm -f /etc/X11/xorg.conf.d/20-atomlite-intel-gen3.conf && sudo reboot
  (or add  atomlite.nogfx  to the kernel command line in the boot menu).
  Still no luck: sudo apt remove xserver-xorg-video-intel  (X then uses its built-in modesetting driver).

GAMES - HONEST EXPECTATIONS
  Left 4 Dead        Not realistic. Wants a ~3 GHz Pentium 4-class CPU and a Shader Model 2.0 GPU with hardware T&L.
  Assassin's Creed   Not realistic. Wants a dual-core 2.6 GHz CPU and a Shader Model 3.0 GPU.
  GTA San Andreas    Unlikely. It needs Wine (Direct3D translated to OpenGL 2.1 at best); a GMA 3150 owner who ran a
                     game that way reported glitches and bad performance. To try anyway: atomlite-gaming-setup
                     (installs Wine + the Steam installer).
  Runs well          DOSBox / ScummVM classics, Doom engines (chocolate-doom + freedoom), SuperTux,
                     Quake 3-class OpenGL games, 2D indie games, 8/16-bit emulators.

PYTHON
  python3, pip, venv, Geany (editor/IDE), IDLE, Thonny, git are installed.
  pip refuses to touch system Python, so use a virtual environment:
      python3 -m venv ~/venv && . ~/venv/bin/activate && pip install <package>
  Example script: ~/Documents/hello.py

TIPS
  Keep Firefox to a few tabs. zram swap and earlyoom are set up to avoid freezes (check: zramctl).
  An SSD is the single best upgrade for this machine (the N455 caps RAM at 2 GB).
EOF_README
  mkdir -p "$WORKDIR/config/includes.chroot/etc/skel/Desktop" "$WORKDIR/config/includes.chroot/etc/skel/Documents"
  cp "$WORKDIR/config/includes.chroot/usr/share/doc/atomlite/README.txt" \
     "$WORKDIR/config/includes.chroot/etc/skel/Desktop/README-AtomLite.txt"
  put 0644 etc/skel/Documents/hello.py <<'EOF_HELLO'
#!/usr/bin/env python3
"""Your first script on AtomLite. Run it with:  python3 hello.py"""
import platform

print("Hello from AtomLite!")
print("Python", platform.python_version(), "on", platform.machine())
EOF_HELLO

  # ---- the customisation hook (ISO build chroot AND `setup` mode) ----------------
  cat > "$WORKDIR/config/hooks/normal/0100-atomlite.hook.chroot" <<'EOF_HOOK'
#!/bin/bash
# AtomLite customisation. Runs inside the image chroot during the ISO build and, in
# `setup` mode, on the real machine. Optional extras never fail the build.
set -e
MODE="${ATOMLITE_MODE:-iso}"
R="${ATOMLITE_ROOT:-}"          # path prefix, only set by dry-run tests
export DEBIAN_FRONTEND=noninteractive
say() { echo "ATOMLITE: $*"; }

# 1) "/" at mode 0750 breaks dbus/lightdm for normal users (reported with live-build 20250505+deb13u1)
if [ "$MODE" = iso ]; then chmod 0755 /; fi
chmod 0755 "$R/usr/local/sbin/atomlite-gfx-detect" "$R/usr/local/bin/atomlite-gaming-setup" 2>/dev/null || true

# 2) optional extras, setup mode only. In the ISO they come from a package list instead, because
#    packages installed from a hook can be removed again by the disk installer.
OPTFILE="$R/usr/share/atomlite/optional-packages.txt"
if [ "$MODE" = setup ] && [ -s "$OPTFILE" ]; then
    apt-get update || true
    OPT="$(grep -v '^[[:space:]]*\(#\|$\)' "$OPTFILE" | tr '\n' ' ')"
    if ! apt-get install -y $OPT; then
        say "bulk install of optional packages failed; retrying one by one"
        for p in $OPT; do
            apt-get install -y "$p" || echo "ATOMLITE-OPTIONAL-MISSING: $p"
        done
    fi
fi

# 3) Wine, only when the image/setup was made with WITH_WINE=1
if [ -e "$R/usr/share/atomlite/with-wine" ]; then
    "$R/usr/local/bin/atomlite-gaming-setup" --wine || echo "ATOMLITE-OPTIONAL-MISSING: wine"
fi

# 4) services and defaults
systemctl enable atomlite-gfx-detect.service 2>/dev/null || say "could not enable atomlite-gfx-detect.service"
systemctl disable ModemManager.service 2>/dev/null || true
if [ -e "$R/usr/sbin/lightdm" ]; then
    if [ "$MODE" = iso ] || [ ! -s "$R/etc/X11/default-display-manager" ]; then
        mkdir -p "$R/etc/X11" "$R/etc/systemd/system"
        echo /usr/sbin/lightdm > "$R/etc/X11/default-display-manager"
        ln -sf /usr/lib/systemd/system/lightdm.service "$R/etc/systemd/system/display-manager.service"
    fi
fi
systemctl set-default graphical.target 2>/dev/null || true
say "customisation finished"
exit 0
EOF_HOOK
  chmod +x "$WORKDIR/config/hooks/normal/0100-atomlite.hook.chroot"

  # ---- Debian Installer (live mode) ------------------------------------------------
  cat > "$WORKDIR/config/includes.installer/preseed.cfg" <<'EOF_PRESEED'
# Safety net for a live-build 20250505+deb13u1 bug report: the installed "/" can end up mode 0750,
# which stops dbus/lightdm for normal users. Harmless if "/" is already 0755.
d-i preseed/late_command string in-target chmod 0755 /
EOF_PRESEED
}

# ----------------------------- commands ----------------------------------------
# fetch_index: download the package names of the target suite (all areas) into $WORKDIR/.pkg-names
fetch_index() {
  local out="$WORKDIR/.pkg-names" area
  command -v curl >/dev/null 2>&1 || { echo "curl is not installed" >&2; return 1; }
  command -v xz   >/dev/null 2>&1 || { echo "xz is not installed (package xz-utils)" >&2; return 1; }
  mkdir -p "$WORKDIR"
  : > "$out"
  for area in main contrib non-free non-free-firmware; do
    curl -fsSL --retry 3 --max-time 300 "${MIRROR%/}/dists/$SUITE/$area/binary-amd64/Packages.xz" \
      | xz -dc | sed -n 's/^Package: //p' >> "$out" || { rm -f "$out"; return 1; }
  done
  [ -s "$out" ] || { rm -f "$out"; return 1; }
}

# check_core: every required package must exist in the suite (fail now, not 40 minutes into the build)
check_core() {
  local missing
  missing="$(list_packages "$WORKDIR/config/package-lists/atomlite.list.chroot_install" \
                           "$WORKDIR/config/package-lists/atomlite-live.list.chroot_live" \
             | grep -vxFf "$WORKDIR/.pkg-names" || true)"
  [ -z "$missing" ] || die "These required packages do not exist in $SUITE: $(echo $missing)"
}

# write_extras: the optional names become a package list; names missing from the suite are dropped
write_extras() {
  local opt="$WORKDIR/config/includes.chroot/usr/share/atomlite/optional-packages.txt"
  local dst="$WORKDIR/config/package-lists/atomlite-extras.list.chroot_install"
  EXTRAS_MISSING=""
  if [ -s "$WORKDIR/.pkg-names" ]; then
    list_packages "$opt" | grep -xFf "$WORKDIR/.pkg-names" > "$dst" || true
    EXTRAS_MISSING="$(list_packages "$opt" | grep -vxFf "$WORKDIR/.pkg-names" || true)"
  else
    list_packages "$opt" > "$dst"
  fi
}

cmd_gen() {
  write_tree
  if fetch_index 2>/dev/null; then
    check_core
  else
    warn "Could not download the package index, so package names were NOT verified (a wrong name would make 'lb build' fail)."
  fi
  write_extras
  log "Tree written to $WORKDIR (run 'cd $WORKDIR && lb config && sudo lb build' to build it by hand)"
  [ -z "$EXTRAS_MISSING" ] || warn "Left out (not in $SUITE): $(echo $EXTRAS_MISSING)"
}

cmd_build() {
  need_root build "$@"
  local shown_work shown_log iso out shown rc=0
  if [ -n "${ATOMLITE_HOST_OUTDIR:-}" ]; then   # running inside the docker container: show host paths
    shown_work="(inside the container)"
    shown_log="$ATOMLITE_HOST_OUTDIR/atomlite-build.log"
  else
    shown_work="$WORKDIR"
    shown_log="$WORKDIR/build.log"
  fi
  # shellcheck disable=SC1090
  . "$OS_RELEASE"
  [ "${ID:-}" = debian ] || die "This host is '${ID:-unknown}'. Debian's live-build only works properly on Debian: use 'bash build-atomlite.sh docker' instead."

  log "Installing build tools"
  export DEBIAN_FRONTEND=noninteractive
  apt-get update
  # shellcheck disable=SC2086
  apt-get install -y $BUILD_DEPS
  # older debootstrap releases may not know the newest suite
  if [ -d /usr/share/debootstrap/scripts ] && [ ! -e "/usr/share/debootstrap/scripts/$SUITE" ]; then
    ln -s sid "/usr/share/debootstrap/scripts/$SUITE"
  fi

  mkdir -p "$WORKDIR"
  if [ -d "$WORKDIR/.build" ] || [ -d "$WORKDIR/chroot" ]; then
    log "Cleaning previous build"
    (cd "$WORKDIR" && lb clean --purge) || true
  fi
  write_tree
  [ "$WITH_WINE" != 1 ] || warn "WITH_WINE only applies to 'setup' mode. Wine is not baked into the ISO; after installing AtomLite run: atomlite-gaming-setup"
  log "Checking package names against the $SUITE index on $MIRROR"
  fetch_index || die "Could not download the package index from $MIRROR (network or mirror problem, or curl/xz missing)."
  check_core
  write_extras
  [ -z "$EXTRAS_MISSING" ] || warn "Not available in $SUITE, left out of the ISO: $(echo $EXTRAS_MISSING)"
  cd "$WORKDIR"
  lb config

  log "Building the ISO (30-90 minutes; log: $shown_log)"
  lb build 2>&1 | tee "$WORKDIR/build.log" || rc=$?
  if [ -n "${ATOMLITE_HOST_OUTDIR:-}" ]; then   # the container is thrown away, so keep the log
    mkdir -p "$OUTDIR"
    cp -f "$WORKDIR/build.log" "$OUTDIR/atomlite-build.log" 2>/dev/null || true
    [ -z "${HOST_UID:-}" ] || chown "$HOST_UID:${HOST_GID:-}" "$OUTDIR/atomlite-build.log" 2>/dev/null || true
  fi
  [ "$rc" -eq 0 ] || die "Build failed - read the last lines above or $shown_log"

  iso="$(find "$WORKDIR" -maxdepth 1 -name '*.iso' | head -n1)"
  [ -n "$iso" ] || die "lb build finished but no ISO was produced"
  mkdir -p "$OUTDIR"
  out="$OUTDIR/${DISTRO_NAME}-${SUITE}-amd64-$(date +%Y%m%d).iso"
  cp -f "$iso" "$out"
  (cd "$OUTDIR" && sha256sum "$(basename "$out")" > "$(basename "$out").sha256")

  [ -z "$EXTRAS_MISSING" ] || warn "Left out of the ISO (not in $SUITE): $(echo $EXTRAS_MISSING)"
  if [ -n "${HOST_UID:-${SUDO_UID:-}}" ]; then
    chown "${HOST_UID:-$SUDO_UID}:${HOST_GID:-${SUDO_GID:-}}" "$out" "$out.sha256" 2>/dev/null || true
  fi
  if [ -n "${ATOMLITE_HOST_OUTDIR:-}" ]; then shown="$ATOMLITE_HOST_OUTDIR/$(basename "$out")"; else shown="$out"; fi
  log "Done: $shown ($(du -h "$out" | cut -f1))"
  echo "Write it to a USB stick (check the device name with lsblk first!):"
  echo "  sudo dd if='$shown' of=/dev/sdX bs=4M status=progress conv=fsync"
  [ -n "${ATOMLITE_HOST_OUTDIR:-}" ] || echo "Build files (~10 GB) are still in '$WORKDIR'; remove them with: sudo rm -rf '$WORKDIR'"
}

cmd_docker() {
  command -v docker >/dev/null 2>&1 || die "Docker was not found. Install it, or run 'sudo bash build-atomlite.sh build' on a Debian machine."
  mkdir -p "$OUTDIR"
  log "Building inside a privileged debian:$SUITE container (Docker needs ~15 GB free; the ISO lands in $OUTDIR)"
  docker run --rm --privileged \
    -e "HOST_UID=${SUDO_UID:-$(id -u)}" -e "HOST_GID=${SUDO_GID:-$(id -g)}" \
    -e "DISTRO_NAME=$DISTRO_NAME" -e "SUITE=$SUITE" -e "MIRROR=$MIRROR" \
    -e "LIVE_TIMEZONE=$LIVE_TIMEZONE" -e "LIVE_LOCALE=$LIVE_LOCALE" -e "LIVE_KEYMAP=$LIVE_KEYMAP" \
    -e "WITH_WINE=$WITH_WINE" -e "WITH_OFFICE=$WITH_OFFICE" \
    -e WORKDIR=/build/atomlite-build -e OUTDIR=/work -e "ATOMLITE_HOST_OUTDIR=$OUTDIR" \
    -v "$SCRIPT_PATH":/atomlite.sh:ro \
    -v "$OUTDIR":/work \
    "debian:$SUITE" bash /atomlite.sh build
}

enable_components() {   # make sure contrib / non-free / non-free-firmware are enabled
  local f
  f="$DESTDIR/etc/apt/sources.list.d/debian.sources"
  if [ -f "$f" ]; then
    [ -e "$f.atomlite.bak" ] || cp -a "$f" "$f.atomlite.bak"   # keep the original on re-runs
    sed -i -E 's/^(Components:).*/\1 main contrib non-free non-free-firmware/' "$f"
  fi
  f="$DESTDIR/etc/apt/sources.list"
  if [ -f "$f" ]; then
    [ -e "$f.atomlite.bak" ] || cp -a "$f" "$f.atomlite.bak"
    sed -i -E '/^deb[[:space:]]/{/cdrom:/b;/non-free-firmware/b;s/[[:space:]]main([[:space:]]|$)/ main contrib non-free non-free-firmware\1/}' "$f"
  fi
}

cmd_setup() {
  need_root setup "$@"
  # shellcheck disable=SC1090
  . "$OS_RELEASE"
  [ "${ID:-}" = debian ] || die "setup mode is for Debian 13 (trixie); this is '${ID:-unknown}'."
  [ "${VERSION_CODENAME:-}" = "$SUITE" ] || warn "This is '${VERSION_CODENAME:-?}', not '$SUITE'; package names may differ."

  export DEBIAN_FRONTEND=noninteractive
  enable_components
  write_tree
  if [ "$WITH_WINE" = 1 ]; then : > "$WORKDIR/config/includes.chroot/usr/share/atomlite/with-wine"; fi
  log "Updating package lists"
  apt-get update
  log "Installing core packages (this downloads about 1 GB)"
  # shellcheck disable=SC2046
  apt-get install -y $(list_packages "$WORKDIR/config/package-lists/atomlite.list.chroot_install")
  log "Copying AtomLite configuration"
  mkdir -p "${DESTDIR:-/}"
  cp -a "$WORKDIR/config/includes.chroot/." "${DESTDIR:-/}"
  [ -n "$DESTDIR" ] || systemctl daemon-reload || true
  log "Installing optional extras and enabling services"
  ATOMLITE_MODE=setup ATOMLITE_ROOT="$DESTDIR" bash "$WORKDIR/config/hooks/normal/0100-atomlite.hook.chroot"
  log "Finished. Reboot, then check 3D acceleration with:  glxinfo -B | grep -i renderer"
}

case "${1:-help}" in
  build)  shift; cmd_build "$@" ;;
  docker) shift; cmd_docker "$@" ;;
  setup)  shift; cmd_setup "$@" ;;
  gen)    shift; cmd_gen ;;
  *)      usage ;;
esac