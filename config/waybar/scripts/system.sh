#!/usr/bin/env bash
set -euo pipefail

THEME="$HOME/.config/rofi/system.rasi"
PID_FILE="${XDG_RUNTIME_DIR:-/run/user/$UID}/maelle-menu.pid"

if [[ "${1:-}" == --toggle && -r "$PID_FILE" ]] && menu_pid=$(<"$PID_FILE") && [[ "$menu_pid" =~ ^[1-9][0-9]*$ ]]; then
  # A leftover PID file can point at a different process after PID reuse.
  if mapfile -d '' -t menu_args 2>/dev/null <"/proc/$menu_pid/cmdline" &&
      [[ "${menu_args[0]:-}" == rofi || "${menu_args[0]:-}" == */rofi ]] &&
      [[ "${menu_args[1]:-}" == -dmenu && "${menu_args[2]:-}" == -pid && "${menu_args[3]:-}" == "$PID_FILE" ]] &&
      kill -TERM "$menu_pid" 2>/dev/null; then
    exit 0
  fi
fi

host="$(hostnamectl --static 2>/dev/null || hostname)"
kernel="$(uname -r)"
uptime_pretty="$(uptime -p 2>/dev/null | sed 's/^up //')"

cpu="$(lscpu 2>/dev/null | awk -F: '/Model name/ {gsub(/^[ \t]+/, "", $2); print $2; exit}')"
cpu="${cpu:-Unknown}"
disk="$(df -h / | awk 'NR==2 {print $3 " / " $2 " (" $5 ")"}')"
mem_total="$(awk '/MemTotal/ {print int($2/1024)}' /proc/meminfo)"
mem_avail="$(awk '/MemAvailable/ {print int($2/1024)}' /proc/meminfo)"
mem_used="$(( mem_total - mem_avail ))"

ip_dev="$(ip -4 route show default 2>/dev/null | awk '{print $5; exit}')"
if [[ -n "${ip_dev:-}" ]]; then
  ip_addr="$(ip -4 addr show dev "$ip_dev" scope global 2>/dev/null \
    | awk '/inet /{print $2}' | cut -d/ -f1 | head -n1)"
fi
ip_addr="${ip_addr:-N/A}"

shell_name="$(basename "$SHELL")"
pkg_count="$(pacman -Qq 2>/dev/null | wc -l || echo "N/A")"

FG_MAIN="#FFFFFF"
FG_MUTED="#9AA0AA"
HOST_RED="#FF2A1A"
KERNEL_YELLOW="#F5C542"
UPTIME_FG="#4da6ff"
CPU_FG="#9aafd0"
NET_FG="#00e5ff"
SHELL_FG="#7c86ff"
PKG_FG="#4DA88B"
DISK_FG="#ff9e64"

theme_options=()
selection="${XDG_STATE_HOME:-$HOME/.local/state}/desktop-theme/current"
if [[ -r "$selection" && "$(< "$selection")" == christmas ]]; then
  theme_options=(-theme-str '* { panel: rgba(16, 31, 26, 0.97); text: #f3e9d7; accent: #e0b376; }
    element selected { background-color: #623136; }')
  FG_MAIN="#F3E9D7"
  FG_MUTED="#B3C5B7"
  HOST_RED="#E6AEAA"
  KERNEL_YELLOW="#F1D58F"
  UPTIME_FG="#A9DDB8"
  CPU_FG="#B5D9C1"
  NET_FG="#ABD9B6"
  SHELL_FG="#F1BE80"
  PKG_FG="#86B894"
  DISK_FG="#D88982"
fi

info=$(
cat <<EOF
<span foreground="$HOST_RED">󰌢</span>  <span foreground="$FG_MAIN"><b>Host:</b></span>     <span foreground="$FG_MUTED">$host</span>
<span foreground="$UPTIME_FG">󰥔</span>  <span foreground="$FG_MAIN"><b>Uptime:</b></span>   <span foreground="$FG_MUTED">$uptime_pretty</span>
<span foreground="$KERNEL_YELLOW">󰌽</span>  <span foreground="$FG_MAIN"><b>Kernel:</b></span>   <span foreground="$FG_MUTED">$kernel</span>
<span foreground="$CPU_FG">󰻠</span>  <span foreground="$FG_MAIN"><b>CPU:</b></span>      <span foreground="$FG_MUTED">$cpu</span>
<span foreground="$CPU_FG">󰘚</span>  <span foreground="$FG_MAIN"><b>RAM:</b></span>      <span foreground="$FG_MUTED">${mem_used}MiB / ${mem_total}MiB</span>
<span foreground="$DISK_FG">󰋊</span>  <span foreground="$FG_MAIN"><b>Disk:</b></span>     <span foreground="$FG_MUTED">$disk</span>
<span foreground="$NET_FG">󰈀</span>  <span foreground="$FG_MAIN"><b>IP:</b></span>       <span foreground="$FG_MUTED">$ip_addr</span>
<span foreground="$SHELL_FG">󰆍</span>  <span foreground="$FG_MAIN"><b>Shell:</b></span>    <span foreground="$FG_MUTED">$shell_name</span>
<span foreground="$PKG_FG">󰏖</span>  <span foreground="$FG_MAIN"><b>Packages:</b></span> <span foreground="$FG_MUTED">$pkg_count</span>
EOF
)

choice="$(
  printf '%s\n' \
  "<span size='13000'></span>" \
  "<span size='13000'></span>" \
  "<span size='13000'>󰒲</span>" \
  "<span size='13000'>⏻</span>" \
  | rofi -dmenu -pid "$PID_FILE" \
      -theme "$THEME" \
      "${theme_options[@]}" \
      -mesg "$info" \
      -markup-rows \
      -hover-select \
      -p ""
)"

case "$choice" in
  *""*) loginctl lock-session ;;
  *"󰒲"*) systemctl suspend ;;
  *""*) systemctl reboot ;;
  *"⏻"*) systemctl poweroff ;;
  *) exit 0 ;;
esac
