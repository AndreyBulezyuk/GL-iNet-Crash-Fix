#!/bin/sh
#
# glinet-usb-swap.sh  v2.0
# Stops AdGuard Home from being killed (out of memory) on GL.iNet routers,
# using a cheap USB stick. Keeps your blocklists, query log and VPN.
#
# ---------------------------------------------------------------------------
# DO YOU HAVE THIS PROBLEM?
#
#   Symptoms: opening the admin page or adding even a tiny blocklist kills
#   DNS / internet for a few minutes. The router itself does not reboot.
#   The system check below tells you. It changes nothing.
#
# QUICK START (USB stick of 4 GB or more)
#
#   On your computer:
#     scp -O glinet-usb-swap.sh root@192.168.8.1:/tmp/
#     ssh root@192.168.8.1
#
#   On the router:
#     sh /tmp/glinet-usb-swap.sh             # system check, changes nothing
#     sh /tmp/glinet-usb-swap.sh format      # ERASES the USB stick
#     sh /tmp/glinet-usb-swap.sh install     # sets everything up
#     reboot
#
#   After the reboot, copy the script over again (/tmp is cleared) and run
#   the system check once more.
#
#   Other commands:
#     ... ram          show what uses the most memory and what you can turn off
#     ... uninstall    undo everything
#     ... --plain      add this if colors or icons look broken
#
# WHAT IT CHANGES
#
#   1. Adds 2 GB of swap on the USB stick          -> absorbs memory peaks
#   2. Moves AdGuard Home's data to the stick      -> frees flash, not RAM
#   3. Starts AdGuard Home with GOGC=40            -> smaller peaks, more CPU
#
#   If a step fails, the script undoes what it changed for AdGuard Home,
#   explains the likely cause and tells you what to try next.
#
# WHY IT HAPPENS
#
#   The Slate AX has 512 MB RAM (about 404 MB usable) and ships without swap.
#   AdGuard Home was killed at about 210 MB, and reloading its lists can
#   roughly double its memory use for a moment. Nothing absorbs that peak.
#   The "128 MB" in the admin page is flash storage, not RAM.
#
# WARNINGS
#
#   - Never unplug the stick while the router is on.
#   - Swap is not encrypted. It can contain DNS history or VPN key fragments.
#   - Swap wears out flash drives. Use a stick you can afford to lose.
#   - If the stick is missing at boot, AdGuard Home uses the internal flash
#     and downloads its lists again.
#   - A firmware update can undo step 3. Run "install" again afterwards.
#
# WHY USB AND NOT THE microSD SLOT?
#
#   On firmware 4.8.5 a card that worked in a PC gave I/O errors in the slot.
#   Others report cards not being detected on 4.8.3 and 4.8.4:
#     https://forum.gl-inet.com/t/micro-sd-card-not-working-on-4-8-3-slate-ax-gl-axt1800/69531
#     https://forum.gl-inet.com/t/sd-card-not-detected-on-4-8-4-slate-ax-gl-axt1800-same-issue-as-4-8-2-4-8-3-thread/69837
#   Also, on some other models "mmcblk0" is the router's internal storage.
#   Formatting that would destroy the router, so this script only accepts USB.
#
# TESTED ON
#
#   GL-AXT1800 (Slate AX), firmware 4.8.5: swap on the stick was set up there
#   by hand and is active. This script automates those steps. It has so far
#   only been tested in a simulated router with the same BusyBox version
#   (1.36.1). Other GL.iNet models: untested.
#
# More reports of the same crash:
#     https://forum.gl-inet.com/t/adguard-crashes-all-the-time-out-of-memory/52828
#
# Not affiliated with GL.iNet or AdGuard. No warranty. Use at your own risk.
# ---------------------------------------------------------------------------

VERSION=2.0
SELF=$0
SERVICE=/etc/init.d/usb-swap
RCLINK=/etc/rc.d/S15usb-swap
MNT=/mnt/usb-swap
AGH_INIT=/etc/init.d/adguardhome
AGH_CONF=/etc/AdGuardHome/config.yaml
AGH_DATA=/etc/AdGuardHome/data
AGH_FLASH=/etc/AdGuardHome/data.flash
AGH_INIT_BAK=/root/adguardhome.init.bak
KEEP=/etc/sysupgrade.conf
LOG=/tmp/glinet-usb-swap.log
LOCK=/tmp/glinet-usb-swap.lock
WORK=/tmp/glinet-usb-swap.work
SWAP_MIB=2048
MIN_MB=3800

# What has been changed so far. Used to undo it if something fails.
STAGE=""
AGH_STOPPED=0
DATA_MOVED=0
GOGC_SET=0
SERVICE_NEW=0
SWAP_KEPT=0

# ===========================================================================
# Screen output
# ===========================================================================

setup_screen() {
  if [ "$PLAIN" = 1 ]; then
    OK="[OK]"; BAD="[X] "; WARN="[!] "; TODO="[>] "; INFO="[i] "
    FULL="#"; EMPTY="."; LINE="-"
  else
    OK="✔"; BAD="✘"; WARN="⚠"; TODO="➜"; INFO="•"
    FULL="█"; EMPTY="░"; LINE="─"
  fi
  if [ "$PLAIN" = 1 ] || [ -n "$NO_COLOR" ] || [ ! -t 1 ]; then
    R=""; G=""; Y=""; B=""; D=""; W=""; N=""
  else
    e=$(printf '\033')
    R="${e}[31m"; G="${e}[32m"; Y="${e}[33m"; B="${e}[36m"; D="${e}[2m"; W="${e}[1m"; N="${e}[0m"
  fi
}

rule() {
  i=0; s=""
  while [ $i -lt 76 ]; do s="$s$LINE"; i=$((i+1)); done
  printf ' %s%s%s\n' "$D" "$s" "$N"
}

title() { printf '\n %s%s%s\n' "$W$B" "$1" "$N"; rule; }

# row ok|bad|warn|todo|info LABEL VALUE [NOTE]
row() {
  case "$1" in
    ok)   c=$G; ic=$OK ;;
    bad)  c=$R; ic=$BAD ;;
    warn) c=$Y; ic=$WARN ;;
    todo) c=$B; ic=$TODO ;;
    *)    c=$D; ic=$INFO ;;
  esac
  printf ' %s%s%s %-16s %s%-24s%s %s%s%s\n' "$c" "$ic" "$N" "$2" "$W" "$3" "$N" "$D" "$4" "$N"
}

# bar PERCENT WIDTH COLOR
bar() {
  p=$1; [ "$p" -gt 100 ] && p=100
  f=$(( (p * $2 + 50) / 100 )); i=0; s=""
  while [ $i -lt "$2" ]; do
    if [ $i -lt $f ]; then s="$s$FULL"; else s="$s$EMPTY"; fi
    i=$((i+1))
  done
  printf '%s%s%s' "$3" "$s" "$N"
}

level_color() { if [ "$1" -ge 85 ]; then echo "$R"; elif [ "$1" -ge 70 ]; then echo "$Y"; else echo "$G"; fi; }

step() { printf ' %s%s%s %s\n' "$B" "$TODO" "$N" "$*"; }
good() { printf ' %s%s%s %s\n' "$G" "$OK" "$N" "$*"; }
warn() { printf ' %s%s%s %s\n' "$Y" "$WARN" "$N" "$*"; }
text() { printf '   %s\n' "$*"; }
cmdline() { printf '   %s%s%s\n' "$W" "$*" "$N"; }

percent() { if [ "$2" -gt 0 ]; then echo $(( $1 * 100 / $2 )); else echo 0; fi; }
mb() { echo $(( ($1 + 512) / 1024 )); }

# ===========================================================================
# Failure handling
# ===========================================================================

# Run a command and keep its output for the error report.
run() {
  echo "\$ $*" >> "$LOG"
  "$@" >> "$LOG" 2>&1
}

# Output of the last command only, so older messages do not mislead.
last_output() { awk '/^\$ /{b="";next} {b=b $0 "\n"} END{printf "%s", b}' "$LOG" 2>/dev/null; }

# Turn the last error message into a plain explanation.
cause_from_log() {
  last=$(last_output)
  case "$last" in
    *"I/O error"*|*"Input/output error"*)
      echo "The stick returned read or write errors. It is probably faulty, fake or badly seated." ;;
    *"No space left"*)
      echo "The storage is full." ;;
    *"busy"*|*"in use"*|*"inform the kernel"*)
      echo "Something on the router is still using the stick, for example network storage." ;;
    *"ead-only"*|*"rite-protect"*)
      echo "The stick is write-protected. Worn-out sticks often switch to read-only." ;;
  esac
}

# fail TITLE DEFAULT_CAUSE TRY...
fail() {
  f_title=$1; f_cause=$2; shift 2
  f_found=$(cause_from_log)
  f_last=$(last_output | tail -n 2)
  undo_changes
  printf '\n %s%s FAILED: %s%s\n' "$W$R" "$BAD" "$f_title" "$N"
  rule
  [ -n "$f_last" ] && printf '%s\n' "$f_last" | while read -r l; do printf ' %sMessage:%s      %s\n' "$W" "$N" "$l"; done
  printf ' %sLikely cause:%s %s\n' "$W" "$N" "${f_found:-$f_cause}"
  printf ' %sYour router:%s  %s\n' "$W" "$N" "${STATE:-Nothing was changed.}"
  printf ' %sTry next:%s\n' "$W" "$N"
  n=1
  for t in "$@"; do printf '   %s. %s\n' "$n" "$t"; n=$((n+1)); done
  [ -s "$LOG" ] && printf '\n %sFull log: %s (check it for private data before sharing)%s\n' "$D" "$LOG" "$N"
  exit 1
}

# Put AdGuard Home back exactly as it was. Swap that already works is kept.
undo_changes() {
  [ "$STAGE" = "" ] && return 0
  if [ "$STAGE" = format ]; then
    STATE="Not changed. The stick is only partly prepared and needs formatting again."
    return 0
  fi
  STATE="Changes undone."
  if [ $DATA_MOVED = 1 ] || [ $GOGC_SET = 1 ] || [ $AGH_STOPPED = 1 ]; then
    step "Undoing the AdGuard Home changes"
    agh_stop
    STATE="AdGuard Home was put back as it was."
    undo_data || STATE="AdGuard Home still uses the stick. Reboot, then run install again."
    if [ $GOGC_SET = 1 ]; then cp "$AGH_INIT_BAK" "$AGH_INIT"; GOGC_SET=0; fi
    "$AGH_INIT" start >> "$LOG" 2>&1
    AGH_STOPPED=0
  fi
  if [ $SERVICE_NEW = 1 ]; then
    remove_service
    if grep -q "^${DISK}1 " /proc/swaps; then
      STATE="$STATE USB swap stays on until you reboot, so do not unplug the stick yet."
    fi
  elif [ $SWAP_KEPT = 1 ]; then
    STATE="$STATE USB swap is installed and stays on."
  fi
  STAGE=""
}

undo_data() {
  [ $DATA_MOVED = 1 ] || return 0
  # The boot service uses AGH_data on the stick, so rename the copy first.
  # Otherwise the next boot would use this old copy again.
  mv "$MNT/AGH_data" "$MNT/AGH_data.unused.$(date +%s)" 2>> "$LOG"
  if is_mounted "$AGH_DATA" && ! try 5 umount "$AGH_DATA"; then
    warn "The data folder is busy. Reboot, then run install again to restore it."
    return 1
  fi
  if [ -d "$AGH_FLASH" ]; then
    rmdir "$AGH_DATA" 2>/dev/null || rm -rf "$AGH_DATA"
    mv "$AGH_FLASH" "$AGH_DATA"
  fi
  DATA_MOVED=0
}

on_interrupt() {
  trap '' INT TERM HUP
  echo
  echo "\$ interrupted" >> "$LOG"
  fail "Interrupted" "You pressed Ctrl+C or the SSH connection dropped." \
    "Run the system check: sh $SELF" "Then repeat the last command. Use a stable connection, ideally a cable."
}

finish() { rm -rf "$LOCK" "$WORK"; }

# try TIMES COMMAND...   (one second between attempts)
try() {
  t_max=$1; shift; t=0
  while [ $t -lt "$t_max" ]; do
    run "$@" && return 0
    t=$((t+1)); sleep 1
  done
  return 1
}

# ===========================================================================
# Facts about the router (read-only)
# ===========================================================================

have() { command -v "$1" >/dev/null 2>&1; }
is_mounted() { grep -q " $1 " /proc/mounts; }
meminfo() { awk -v k="$1:" '$1==k{print $2; f=1} END{if(!f)print 0}' /proc/meminfo; }

is_usb() { [ -e "/sys/block/$1" ] && readlink -f "/sys/block/$1" | grep -q usb; }

usb_disks() {
  for s in /sys/block/sd[a-z]; do
    [ -e "$s" ] && is_usb "${s##*/}" && echo "/dev/${s##*/}"
  done
}

disk_mb() { echo $(( $(cat "/sys/block/${1#/dev/}/size" 2>/dev/null || echo 0) / 2048 )); }
disk_name() { cat "/sys/block/${1#/dev/}/device/vendor" "/sys/block/${1#/dev/}/device/model" 2>/dev/null | tr -s ' \n' ' '; }

has_swap_sig() { dd if="$1" bs=1 skip=4086 count=10 2>/dev/null | grep -q SWAPSPACE2; }
has_ext4_sig() { [ "$(dd if="$1" bs=1 skip=1080 count=2 2>/dev/null | hexdump -e '2/1 "%02x"')" = 53ef ]; }

# active | ready | unformatted
disk_state() {
  if grep -q "^${1}[0-9]* " /proc/swaps; then echo active
  elif [ -b "${1}1" ] && [ -b "${1}2" ] && has_swap_sig "${1}1" && has_ext4_sig "${1}2"; then echo ready
  else echo unformatted
  fi
}

agh_port() { awk '/^dns:/{d=1;next} /^[a-z_]/{d=0} d&&$1=="port:"{print $2;exit}' "$AGH_CONF" 2>/dev/null; }

# Asks AdGuard Home directly. Port 53 on the router itself is dnsmasq.
dns_works() { nslookup -retry=1 -timeout=3 -port="${AGH_PORT:-3053}" example.com 127.0.0.1 >/dev/null 2>&1; }

gather() {
  MODEL=$(cat /tmp/sysinfo/model 2>/dev/null)
  [ -n "$MODEL" ] || MODEL=$(tr -d '\000' < /proc/device-tree/model 2>/dev/null)
  BOARD=$(cat /tmp/sysinfo/board_name 2>/dev/null)
  case "$MODEL $BOARD" in *AXT1800*|*axt1800*) TESTED=1 ;; *) TESTED=0 ;; esac
  FW=$(head -n 1 /etc/glversion 2>/dev/null)
  UP=$(cut -d. -f1 /proc/uptime 2>/dev/null); UP=${UP:-0}

  MEM_T=$(meminfo MemTotal); MEM_A=$(meminfo MemAvailable); SHM=$(meminfo Shmem)
  SW_T=$(meminfo SwapTotal); SW_F=$(meminfo SwapFree)
  MEM_P=$(percent $((MEM_T - MEM_A)) "$MEM_T")
  SW_P=$(percent $((SW_T - SW_F)) "$SW_T")
  # Installed RAM is the next usual size above the usable part.
  RAM_HW=64
  while [ $((RAM_HW * 1024)) -lt "$MEM_T" ]; do RAM_HW=$((RAM_HW * 2)); done

  SW_ZRAM=0; SW_USB=""; SW_OTHER=""
  for s in $(awk 'NR>1{print $1}' /proc/swaps); do
    case "$s" in
      *zram*)    SW_ZRAM=1 ;;
      /dev/sd*)  SW_USB=$s ;;
      *)         SW_OTHER=$s ;;
    esac
  done

  # shellcheck disable=SC2046
  set -- $(df -k /overlay 2>/dev/null | tail -n 1)
  OV_T=${2:-0}; OV_A=${4:-0}

  logread 2>/dev/null | grep "Out of memory: Killed process" > "$WORK/oom"
  OOM_N=$(wc -l < "$WORK/oom" | tr -d ' ')
  OOM_WHO=$(sed -n 's/.*Killed process [0-9]* (\([^)]*\)).*/\1/p' "$WORK/oom" | sort | uniq -c | sort -rn | awk 'NR==1{print $2}')
  OOM_AT=$(tail -n 1 "$WORK/oom" | sed -n 's/.*kernel: \[ *\([0-9]*\)\..*/\1/p')
  OOM_AGO=""
  [ -n "$OOM_AT" ] && OOM_AGO=$(( (UP - OOM_AT) / 60 ))

  AGH=0; AGH_ON=0; AGH_PID=""; AGH_KB=0; AGH_GOGC=0; AGH_LOC="none"; AGH_DATA_KB=0
  if [ -f "$AGH_INIT" ]; then
    AGH=1
    [ "$(uci -q get adguardhome.config.enabled)" = 1 ] && AGH_ON=1
    AGH_PID=$(pidof AdGuardHome | cut -d' ' -f1)
    [ -n "$AGH_PID" ] && AGH_KB=$(awk '/^RssAnon:|^VmSwap:/{s+=$2} END{print s+0}' "/proc/$AGH_PID/status" 2>/dev/null)
    grep -q GOGC "$AGH_INIT" && AGH_GOGC=1
    AGH_PORT=$(agh_port)
    if [ -L "$AGH_DATA" ]; then AGH_LOC="link"
    elif is_mounted "$AGH_DATA"; then AGH_LOC=stick
    elif [ -d "$AGH_DATA" ]; then AGH_LOC=flash
    fi
    AGH_DATA_KB=$(du -sk "$AGH_DATA/" 2>/dev/null | cut -f1); AGH_DATA_KB=${AGH_DATA_KB:-0}
  fi

  DISKS=$(usb_disks); DISK_N=$(echo "$DISKS" | grep -c sd)

  SD=none
  if [ "$(cat /sys/block/mmcblk0/device/type 2>/dev/null)" = SD ]; then
    SD=readable
    dd if=/dev/mmcblk0 of=/dev/null bs=4096 count=1 2>/dev/null || SD=broken
  fi

  OURS=0; [ -x "$SERVICE" ] && OURS=1
  # Was swap on USB set up by something else?
  OTHER_SVC=""
  if [ $OURS = 0 ] && [ -n "$SW_USB" ]; then
    OTHER_SVC=$(grep -ls "swapon" /etc/init.d/* /etc/rc.local 2>/dev/null | grep -v -e '/zram$' -e '/usb-swap$' | head -n 1)
    OTHER_SVC=${OTHER_SVC:-unknown}
  fi
}

# ===========================================================================
# System check (read-only)
# ===========================================================================

show_header() {
  printf '\n %sGL.iNet USB swap %s%s   %s%s%s\n' "$W" "$VERSION" "$N" "$D" "fixes AdGuard Home out-of-memory crashes" "$N"
}

show_check() {
  title "SYSTEM CHECK"

  if [ $TESTED = 1 ]; then row ok "Model" "${MODEL:-unknown}" "tested by hand"
  else row warn "Model" "${MODEL:-unknown}" "untested with this script"; fi
  row ok "Firmware" "${FW:-unknown}" "kernel $(uname -r)"
  row info "Running for" "$((UP/3600)) h $((UP%3600/60)) min" "the log only covers this time"

  if [ $MEM_P -ge 85 ]; then k=bad; elif [ $MEM_P -ge 70 ]; then k=warn; else k=ok; fi
  row $k "RAM free" "$(mb "$MEM_A") of $(mb "$MEM_T") MB" "usable ($RAM_HW MB installed)"
  printf '   %-16s ' "RAM used"; bar $MEM_P 24 "$(level_color $MEM_P)"; printf ' %s%%\n' "$MEM_P"

  if [ "$SW_T" -eq 0 ]; then
    row bad "Swap" "none" "nothing absorbs memory peaks"
  else
    what=""
    [ $SW_ZRAM = 1 ] && what="zram"
    [ -n "$SW_USB" ] && what="${what:+$what + }USB"
    [ -n "$SW_OTHER" ] && what="${what:+$what + }$SW_OTHER"
    row ok "Swap" "$(mb $((SW_T - SW_F))) of $(mb "$SW_T") MB used" "$what"
    printf '   %-16s ' "Swap used"; bar $SW_P 24 "$(level_color $SW_P)"; printf ' %s%%\n' "$SW_P"
  fi

  if [ "$OV_T" -gt 0 ]; then
    if [ "$OV_A" -lt 3072 ]; then k=bad; elif [ "$OV_A" -lt 6144 ]; then k=warn; else k=ok; fi
    row $k "Flash free" "$(mb "$OV_A") of $(mb "$OV_T") MB" "internal storage, not RAM"
  fi

  if [ "$OOM_N" -gt 0 ]; then
    row bad "Memory kills" "$OOM_N since the last reboot" "mostly $OOM_WHO${OOM_AGO:+, last $OOM_AGO min ago}"
  else
    row ok "Memory kills" "none in the log" ""
  fi

  if [ $AGH = 0 ]; then
    row warn "AdGuard Home" "not found" "only swap can be set up"
  elif [ -n "$AGH_PID" ]; then
    row ok "AdGuard Home" "running, $(mb "$AGH_KB") MB" "lists and logs: $(mb "$AGH_DATA_KB") MB on $(loc_name)"
  elif [ $AGH_ON = 1 ]; then
    row bad "AdGuard Home" "enabled but NOT running" "probably killed"
  else
    row info "AdGuard Home" "turned off" ""
  fi

  if [ "$DISK_N" -eq 0 ]; then
    row bad "USB stick" "none found" "needed for the fix"
  else
    for d in $DISKS; do
      case "$(disk_state "$d")" in
        active)      row ok   "USB stick" "$d, $(disk_mb "$d") MB" "in use as swap" ;;
        ready)       row ok   "USB stick" "$d, $(disk_mb "$d") MB" "formatted and ready" ;;
        unformatted) row todo "USB stick" "$d, $(disk_mb "$d") MB" "needs formatting" ;;
      esac
    done
  fi

  case "$SD" in
    readable) row info "microSD card" "detected" "not used by this script" ;;
    broken)   row bad  "microSD card" "detected but unreadable" "known slot problem, use USB" ;;
  esac
}

loc_name() { case "$AGH_LOC" in stick) echo "USB" ;; link) echo "$(readlink "$AGH_DATA")" ;; flash) echo "flash" ;; *) echo "?" ;; esac; }

show_diagnosis() {
  title "WHERE THE PROBLEM LIES"
  found=0
  if [ "$OOM_N" -gt 0 ] && [ "$SW_T" -eq 0 ]; then
    found=1
    row bad "RAM" "This is your problem"
    text "The router ran out of memory and killed $OOM_WHO."
    text "There is no swap, so every peak can end in a kill. If AdGuard Home dies,"
    text "DNS dies with it and the internet seems down."
  elif [ "$OOM_N" -gt 0 ]; then
    found=1
    row warn "RAM" "Kills, but swap is on"
    text "If the kills happened before swap was set up, reboot and check again."
    text "If they are newer, memory is still too tight. See the memory table."
  elif [ "$SW_T" -eq 0 ] && [ $MEM_P -ge 65 ]; then
    found=1
    row warn "RAM" "At risk"
    text "No kill in the log yet, but $MEM_P% of the RAM is in use and there is no swap."
  fi
  if [ $AGH_ON = 1 ] && [ -z "$AGH_PID" ]; then
    found=1
    row bad "AdGuard Home" "Enabled but not running"
    text "DNS may be down. Start it with: $AGH_INIT start"
  fi
  if [ "$OV_T" -gt 0 ] && [ "$OV_A" -lt 3072 ]; then
    found=1
    row bad "Flash" "Almost full"
    text "Settings and updates can fail. Moving AdGuard Home's data to USB frees space."
  fi
  if [ "$SHM" -gt $((MEM_T / 4)) ]; then
    found=1
    row warn "Files in /tmp" "$(mb "$SHM") MB of RAM"
    text "/tmp lives in RAM. Large files or logs there use up memory. See the memory table."
  fi
  [ $found = 0 ] && row ok "No problem found" "" "" \
    && text "The log covers $((UP/3600)) h. Just had a crash? Then run the check again."
}

# Fills LEFT (steps this script can still do) and NEXT (the command for it).
show_improvements() {
  title "WHAT CAN BE IMPROVED"
  LEFT=0; NEXT=""; BLOCKED=0

  ready=""; raw=""
  for d in $DISKS; do
    case "$(disk_state "$d")" in ready) ready=$d ;; unformatted) raw=$d ;; esac
  done

  if [ -n "$SW_USB" ]; then
    if [ $OURS = 1 ]; then
      if [ -e "$RCLINK" ]; then row ok "USB swap" "done" "starts at every boot"
      else row warn "USB swap" "on, but not at boot" "run install again"; LEFT=$((LEFT+1)); NEXT=install; fi
    else row ok "USB swap" "done by another setup" "$OTHER_SVC"; fi
  elif [ -n "$ready" ]; then
    row todo "USB swap" "ready to install" "biggest effect"; LEFT=$((LEFT+1)); NEXT=install
  elif [ -n "$raw" ]; then
    row todo "USB swap" "format the stick first" "biggest effect"; LEFT=$((LEFT+1)); NEXT=format
  else
    row bad "USB swap" "plug in a USB stick" "4 GB or more, biggest effect"; BLOCKED=1
  fi

  if [ $AGH = 1 ]; then
    case "$AGH_LOC" in
      stick) row ok "AdGuard data" "done" "on USB" ;;
      link)  row info "AdGuard data" "not possible here" "managed by this model" ;;
      flash)
        if [ -n "$OTHER_SVC" ]; then row info "AdGuard data" "on flash" "add it to your own setup"
        elif [ -n "$SW_USB$ready$raw" ]; then
          row todo "AdGuard data" "can move to USB" "frees flash, not RAM"; LEFT=$((LEFT+1)); NEXT=${NEXT:-install}
        else row bad "AdGuard data" "needs the USB stick" "frees flash, not RAM"; fi ;;
      *) row info "AdGuard data" "no data yet" "" ;;
    esac
    if [ $AGH_GOGC = 1 ]; then row ok "AdGuard memory" "done" "GOGC is set"
    elif [ $BLOCKED = 1 ]; then row info "AdGuard memory" "comes with install" "smaller peaks, a bit more CPU"
    else
      row todo "AdGuard memory" "can be tuned" "smaller peaks, a bit more CPU"
      LEFT=$((LEFT+1)); NEXT=${NEXT:-install}
    fi
  fi

  if [ $SW_ZRAM = 1 ]; then row ok "zram" "done" "compressed swap in RAM, used first"
  else row info "zram (optional)" "opkg install zram-swap" "faster, but mixed reports"; fi
}

show_next() {
  title "NEXT STEP"
  if [ $BLOCKED = 1 ]; then
    text "Plug in a USB stick (4 GB or more, it will be erased) and check again."
  elif [ "$NEXT" = format ]; then
    text "Prepare the stick. This ERASES it, and you will be asked first:"
    cmdline "sh $SELF format"
  elif [ "$NEXT" = install ]; then
    text "Set up everything marked $TODO above:"
    cmdline "sh $SELF install"
  elif [ "$OOM_N" -gt 0 ]; then
    text "Everything is set up. Reboot to clear the log, use the router normally,"
    text "then check again. Still kills? Turn off something from the memory table."
  else
    text "Nothing to do. To test it, open the admin page and add a blocklist while"
    text "this runs. DNS should keep working:"
    cmdline 'while true; do free | grep -E "Mem|Swap"; sleep 2; done'
  fi
  echo
}

# ===========================================================================
# Who uses the memory?
# ===========================================================================

# Prints "action|text" for a program name.
advice() {
  case "$1" in
    AdGuardHome)        echo "opt|Fewer or smaller blocklists, see below" ;;
    tailscaled)         echo "opt|Not used? Applications > Tailscale" ;;
    zerotier-one)       echo "opt|Not used? Applications > ZeroTier" ;;
    gl-cloud|gl_cloud*|rtty|mptun) echo "opt|Not used? Turn off GoodCloud" ;;
    smbd|nmbd|ksmbd*|minidlna*|wsdd*) echo "opt|Not used? Turn off Network Storage" ;;
    tor)                echo "opt|Not used? Turn off Tor" ;;
    gltertf|gl_tertf*)  echo "opt|Traffic statistics, can be turned off" ;;
    beerocks*|prplmesh*) echo "opt|Not used? Turn off mesh" ;;
    dockerd|containerd*) echo "opt|Not used? Remove Docker" ;;
    transmission*|aria2c|qbittorrent*) echo "opt|Downloader, stop it when idle" ;;
    "(files in /tmp)")  echo "opt|RAM disk, see below" ;;
    nginx|uhttpd|oui*)  echo "need|Admin page" ;;
    dnsmasq|odhcpd)     echo "need|DNS and addresses for your devices" ;;
    hostapd|wpa_supplicant) echo "need|WiFi" ;;
    openvpn*|wg*)       echo "need|VPN" ;;
    procd|ubusd|netifd|rpcd|logd|dropbear|ntpd|init|urngd) echo "need|System" ;;
    *)                  echo "ask|Look it up before you stop it" ;;
  esac
}

# Lines of "total_kb ram_kb swap_kb count name", largest first.
memory_users() {
  cat /proc/[0-9]*/status 2>/dev/null | awk '
    /^Name:/{n=$2; a=0} /^Pid:/{p=$2} /^RssAnon:/{a=$2}
    /^VmSwap:/{print a, $2, p, n}' > "$WORK/procs"
  while read -r ram swp pid name; do
    case "$name" in
      # Interpreters: show the script they run instead.
      eco|lua*|python*|sh|ash|node)
        s=$(tr '\000' '\n' < "/proc/$pid/cmdline" 2>/dev/null | grep -v '^-' | sed -n 2p)
        s=${s%% *}; s=${s##*/}; name=${s:-$name} ;;
    esac
    echo "$ram $swp $name"
  done < "$WORK/procs" | awk '
    {r[$3]+=$1; s[$3]+=$2; c[$3]++}
    END{for(k in r) if (r[k]+s[k] > 1023) print r[k]+s[k], r[k], s[k], c[k], k}' | sort -rn
}

show_ram() {
  title "BIGGEST MEMORY USERS"
  memory_users | head -n 8 > "$WORK/top"
  [ "$SHM" -gt 2048 ] && echo "$SHM $SHM 0 1 (files in /tmp)" >> "$WORK/top"
  sort -rn "$WORK/top" > "$WORK/top2"
  printf ' %s  %-18s %7s %7s  %-12s %s%s\n' "$D" "PROGRAM" "RAM" "SWAP" "SIZE" "WHAT YOU CAN DO" "$N"
  opt=0; largest=$(awk 'NR==1{print $1}' "$WORK/top2")
  while read -r tot ram swp cnt name; do
    a=$(advice "$name"); kind=${a%%|*}; a=${a#*|}
    case "$kind" in
      opt)  ic="$Y$TODO$N"; opt=$((opt+1)) ;;
      need) ic="$G$OK$N"; a="Needed: $a" ;;
      *)    ic="$D$INFO$N" ;;
    esac
    [ "$cnt" -gt 1 ] && name="$name x$cnt"
    p=$(percent "$tot" "$MEM_T")
    printf ' %s %-18.18s %4s MB %4s MB  ' "$ic" "$name" "$(mb "$ram")" "$(mb "$swp")"
    bar "$(percent "$tot" "$largest")" 12 "$(level_color $((p * 2)))"
    printf ' %s\n' "$a"
  done < "$WORK/top2"

  if grep -q AdGuardHome "$WORK/top2" && [ -f "$AGH_CONF" ]; then show_lists; fi
  if [ "$SHM" -gt 10240 ]; then show_tmp; fi

  echo
  if [ $opt -gt 0 ]; then
    text "You decide: turn off something marked $TODO in the admin page, then check again."
    text "This script never stops or deletes a program for you."
  else
    text "Nothing here is clearly optional. The router is at its limit."
  fi
}

show_lists() {
  awk '/^filters:/{f=1;next} /^[a-z_]/{f=0}
    f&&/enabled:/{e=$NF}
    f&&/ name:/{n=$0; sub(/.* name: */,"",n)}
    f&&/ id:/{print $NF, e, n}' "$AGH_CONF" > "$WORK/lists"
  while read -r id on name; do
    [ "$on" = true ] && [ -f "$AGH_DATA/filters/$id.txt" ] \
      && echo "$(wc -c < "$AGH_DATA/filters/$id.txt") $name"
  done < "$WORK/lists" | sort -rn > "$WORK/lists2"
  n=$(wc -l < "$WORK/lists2" | tr -d ' ')
  [ "$n" -gt 0 ] || return 0
  printf '\n   %sAdGuard Home: %s active blocklists, the largest are%s\n' "$W" "$n" "$N"
  head -n 5 "$WORK/lists2" | while read -r size name; do
    printf '     %5s.%s MB  %s\n' "$((size / 1048576))" "$((size % 1048576 * 10 / 1048576))" "$name"
  done
  printf '     %sChange them in AdGuard Home > Filters > DNS blocklists%s\n' "$D" "$N"
}

show_tmp() {
  printf '\n   %sLargest items in /tmp (stored in RAM)%s\n' "$W" "$N"
  du -xsk /tmp/* 2>/dev/null | sort -rn | head -n 3 | while read -r kb path; do
    [ "$kb" -ge 1024 ] || continue
    printf '     %5s MB  %s\n' "$(mb "$kb")" "$path"
  done
}

# ===========================================================================
# Shared checks before changing anything
# ===========================================================================

# Sets DISK from the argument, or finds the only USB disk.
choose_disk() {
  if [ -n "$1" ]; then
    DISK=$1
  elif [ "$DISK_N" -eq 1 ]; then
    DISK=$DISKS
  elif [ "$DISK_N" -eq 0 ]; then
    fail "No USB stick found" "No stick is plugged in, or the router cannot read it." \
      "Plug the stick in firmly and wait 10 seconds." \
      "Run the system check again: sh $SELF" \
      "Try another stick. Hubs and large hard drives may need more power than the port gives."
  else
    fail "More than one USB disk found" "The script does not guess which disk to use: $(echo "$DISKS" | tr '\n' ' ')" \
      "Unplug all other USB disks (best)." \
      "Or name the disk yourself, for example: sh $SELF $CMD /dev/sda"
  fi
  case "$DISK" in
    /dev/sd[a-z]) ;;
    *) fail "$DISK is not a whole USB disk" "A name like /dev/sda is needed, without a number. Internal storage is refused." \
         "Run: sh $SELF $CMD" ;;
  esac
  [ -b "$DISK" ] && is_usb "${DISK#/dev/}" || fail "$DISK is not a USB disk" \
    "The name is wrong or the stick was unplugged." "See the USB stick line in the system check: sh $SELF"
}

confirm_model() {
  [ $TESTED = 1 ] && return 0
  warn "This was only done by hand on a GL-AXT1800. Yours is: ${MODEL:-unknown}"
  printf '   Continue anyway? [y/N] '
  read -r a
  case "$a" in y|Y|yes) ;; *) echo; good "Stopped. Nothing was changed."; exit 0 ;; esac
}

# ===========================================================================
# format
# ===========================================================================

unmount_disk() {
  for m in $(awk -v d="$DISK" 'index($1,d)==1{print $2}' /proc/mounts); do
    try 5 umount "$m" || return 1
  done
}

part_kb() { awk -v n="$1" '$4==n{print $3}' /proc/partitions; }

# Writes random data to five places of the swap partition and reads it back.
# A faulty or fake stick would otherwise cause random crashes later.
test_stick() {
  run dd if=/dev/urandom of="$WORK/pattern" bs=1M count=2 || return 1
  want=$(md5sum < "$WORK/pattern")
  t0=$(cut -d. -f1 /proc/uptime)
  for at in 0 500 1000 1500 2040; do
    run dd if="$WORK/pattern" of="${DISK}1" bs=1M seek=$at || return 1
  done
  run sync
  t1=$(cut -d. -f1 /proc/uptime)
  echo 3 > /proc/sys/vm/drop_caches 2>/dev/null     # read from the stick, not from RAM
  for at in 0 500 1000 1500 2040; do
    dd if="${DISK}1" of="$WORK/readback" bs=1M skip=$at count=2 2>> "$LOG" || return 1
    if [ "$(md5sum < "$WORK/readback")" != "$want" ]; then
      echo "Data read back at ${at} MB differs from what was written" >> "$LOG"
      return 1
    fi
  done
  rm -f "$WORK/pattern" "$WORK/readback"
  [ $((t1 - t0)) -gt 5 ] && warn "The stick is slow (10 MB took $((t1 - t0)) s). It works, but pages may lag. A USB SSD is better."
  return 0
}

cmd_format() {
  choose_disk "$1"
  NAME=${DISK#/dev/}
  title "FORMAT $DISK"

  size=$(disk_mb "$DISK")
  [ "$size" -ge $MIN_MB ] || fail "The stick is too small ($size MB)" "2 GB are needed for swap, plus space for AdGuard Home." \
    "Use a stick of 4 GB or more."
  if grep -q "^$DISK" /proc/swaps; then
    fail "$DISK is in use as swap" "The stick is already set up." \
      "You do not need to format it again. Run the system check: sh $SELF" \
      "To start over: sh $SELF uninstall, reboot, then format."
  fi
  if is_mounted "$MNT" || { [ "$AGH_LOC" = stick ] && grep -q "^$DISK.* $AGH_DATA " /proc/mounts; }; then
    fail "AdGuard Home's data is on this stick" "Formatting would delete data in use." \
      "First run: sh $SELF uninstall" "Reboot, then format."
  fi
  [ "$(cat "/sys/block/$NAME/ro" 2>/dev/null)" = 1 ] && fail "The stick is write-protected" \
    "It has a lock switch, or it is worn out and went read-only." "Check for a switch on the stick." "Use another stick."
  run dd if="$DISK" of=/dev/null bs=1M count=4 || fail "The stick cannot be read" \
    "The stick is faulty or badly seated." "Unplug it, plug it in again and retry." \
    "Test it in a PC. If it fails there too, use another stick." \
    "If it works in a PC, the router's port or power supply may be the problem. Use the original charger."
  good "The stick can be read"
  confirm_model

  printf '\n   %sDisk:%s    %s\n' "$W" "$N" "$DISK"
  printf '   %sName:%s    %s\n' "$W" "$N" "$(disk_name "$DISK")"
  printf '   %sSize:%s    %s MB\n\n' "$W" "$N" "$size"
  printf ' %s%s EVERYTHING on this disk will be erased.%s\n' "$W$R" "$WARN" "$N"
  printf '   Type ERASE to continue: '
  read -r answer
  echo
  [ "$answer" = ERASE ] || { good "Stopped. Nothing was changed."; exit 0; }

  if ! have parted || ! have mkfs.ext4; then
    step "Installing parted and e2fsprogs"
    [ "$OV_A" -ge 2048 ] || [ "$OV_T" -eq 0 ] || fail "Not enough flash for the tools" "Only $(mb "$OV_A") MB of internal storage are free." \
      "Remove a plug-in you do not use, then retry." \
      "Or format the stick on a Linux PC, see FORMAT ON A PC at the end of this script."
    why="The package list of this firmware does not contain them."
    run opkg update || why="The router could not reach the package server. It may be offline or its DNS may be down."
    run opkg install parted e2fsprogs
    if ! have parted || ! have mkfs.ext4; then
      fail "Could not install the format tools" "$why" \
        "Check that the router is online: nslookup fw.gl-inet.com" \
        "If a VPN is on, turn it off for a moment and retry." \
        "Or format the stick on a Linux PC, see FORMAT ON A PC at the end of this script."
    fi
  fi
  have mkswap || fail "mkswap is missing" "This firmware does not include it." \
    "Format the stick on a Linux PC, see FORMAT ON A PC at the end of this script."

  STAGE=format
  step "Releasing the stick"
  unmount_disk || fail "The stick is in use" "Network storage or another program uses it." \
    "Turn off Network Storage in the admin page and close open files." "Reboot the router and retry."

  step "Creating partitions"
  run parted -s "$DISK" mklabel msdos \
    mkpart primary linux-swap 1MiB $((SWAP_MIB + 1))MiB \
    mkpart primary ext4 $((SWAP_MIB + 1))MiB 100% || fail "Partitioning failed" "The stick did not accept the changes." \
      "Unplug the stick, plug it in again and retry." "Reboot the router and retry." "Use another stick."

  n=0
  while [ ! -b "${DISK}2" ] && [ $n -lt 15 ]; do sleep 1; n=$((n+1)); done
  # The kernel must see the new layout, otherwise the wrong area is formatted.
  if [ ! -b "${DISK}2" ] || [ "$(part_kb "${NAME}1")" != $((SWAP_MIB * 1024)) ]; then
    fail "The router still sees the old partitions" "The kernel did not reload the partition table." \
      "Reboot the router, then run format again."
  fi
  sleep 3            # the firmware may auto-mount an old file system
  unmount_disk || fail "The stick was mounted again and is busy" "The firmware mounts sticks by itself." "Reboot the router and retry."

  step "Testing the stick (write and read back)"
  test_stick || fail "The stick is not reliable" "Data read back was wrong or could not be written. Swap on it would cause random crashes." \
    "Use another stick, ideally a known brand." "Test this one in a PC. Fake sticks often report more space than they have."
  good "The stick stores data correctly"

  step "Creating swap and file system"
  # Remove old file system signatures, so the firmware is not confused.
  run dd if=/dev/zero of="${DISK}1" bs=1M count=1
  run dd if=/dev/zero of="${DISK}2" bs=1M count=1
  run mkswap "${DISK}1"
  has_swap_sig "${DISK}1" || fail "Creating swap failed" "The stick did not store the swap header." \
    "Unplug the stick, plug it in again and run format again." "Use another stick."
  # Newer ext4 features are switched off for the router's old kernel.
  run mkfs.ext4 -F -q -O ^orphan_file,^metadata_csum_seed "${DISK}2" || run mkfs.ext4 -F -q "${DISK}2"
  run sync
  has_ext4_sig "${DISK}2" || fail "Creating the file system failed" "The stick did not store the file system." \
    "Unplug the stick, plug it in again and run format again." "Use another stick."

  STAGE=""
  good "The stick is ready"
  title "NEXT STEP"
  cmdline "sh $SELF install"
  echo
}

# ===========================================================================
# install
# ===========================================================================

write_service() {
  cat > "$SERVICE" <<'EOF'
#!/bin/sh /etc/rc.common
# Created by glinet-usb-swap.sh. Starts before AdGuard Home.
# Every step is optional: without the stick the router boots normally.
START=15
MNT=@MNT@
AGH_DATA=@AGH_DATA@

# Finds the stick by its swap header, because sda can become sdb.
find_disk() {
  for d in /dev/sd[a-z]; do
    [ -b "${d}1" ] && [ -b "${d}2" ] || continue
    dd if="${d}1" bs=1 skip=4086 count=10 2>/dev/null | grep -q SWAPSPACE2 && { echo "$d"; return 0; }
  done
  return 1
}

start() {
  n=0
  until DISK=$(find_disk); do
    n=$((n+1))
    if [ $n -gt 15 ]; then
      logger -t usb-swap "USB stick not found, continuing without it"
      return 0
    fi
    sleep 1
  done
  grep -q "^${DISK}1 " /proc/swaps || swapon -p 10 "${DISK}1" || logger -t usb-swap "swapon failed"
  mkdir -p "$MNT"
  grep -q " $MNT " /proc/mounts || mount -t ext4 -o noatime "${DISK}2" "$MNT" || logger -t usb-swap "mount failed"
  # Use the stick for AdGuard Home only if it is mounted and writable.
  if grep -q " $MNT " /proc/mounts && [ -d "$MNT/AGH_data" ] && ! grep -q " $AGH_DATA " /proc/mounts; then
    if touch "$MNT/AGH_data/.writable" 2>/dev/null; then
      rm -f "$MNT/AGH_data/.writable"
      mkdir -p "$AGH_DATA"
      mount -o bind "$MNT/AGH_data" "$AGH_DATA"
    else
      logger -t usb-swap "stick is read-only, AdGuard Home uses internal flash"
    fi
  fi
}
EOF
  sed -i -e "s#@MNT@#$MNT#" -e "s#@AGH_DATA@#$AGH_DATA#" "$SERVICE"
  chmod +x "$SERVICE"
}

remove_service() {
  [ -x "$SERVICE" ] && run "$SERVICE" disable
  rm -f "$SERVICE" "$RCLINK"
  [ -f "$KEEP" ] && sed -i -e "\\#^$SERVICE\$#d" -e "\\#^$RCLINK\$#d" "$KEEP"
  SERVICE_NEW=0
}

agh_stop() {
  run "$AGH_INIT" stop
  AGH_STOPPED=1
  n=0
  while pidof AdGuardHome >/dev/null && [ $n -lt 15 ]; do sleep 1; n=$((n+1)); done
  ! pidof AdGuardHome >/dev/null
}

# Started, still the same process after 5 seconds, and answering DNS
# (DNS only counts if it also worked before).
agh_healthy() {
  n=0
  while [ -z "$(pidof AdGuardHome)" ] && [ $n -lt 30 ]; do sleep 1; n=$((n+1)); done
  p1=$(pidof AdGuardHome); [ -n "$p1" ] || { echo "AdGuard Home did not start" >> "$LOG"; return 1; }
  sleep 5
  [ "$(pidof AdGuardHome)" = "$p1" ] || { echo "AdGuard Home keeps restarting" >> "$LOG"; return 1; }
  [ "$DNS_BEFORE" = 1 ] || return 0
  n=0
  until dns_works; do
    n=$((n+1)); [ $n -lt 10 ] || { echo "AdGuard Home runs but does not answer DNS" >> "$LOG"; return 1; }
    sleep 1
  done
}

same_files() {
  ( cd "$1" && find . -type f ) > "$WORK/files"
  while read -r f; do cmp -s "$1/$f" "$2/$f" || return 1; done < "$WORK/files"
}

# After an aborted run: use the internal copy if the stick is not in place.
recover_leftovers() {
  [ -d "$AGH_FLASH" ] || return 0
  if is_mounted "$AGH_DATA"; then
    rm -rf "$AGH_FLASH"
  else
    step "Restoring AdGuard Home's data from an interrupted run"
    agh_stop
    rm -rf "$AGH_DATA"; mv "$AGH_FLASH" "$AGH_DATA"
    run "$AGH_INIT" start; AGH_STOPPED=0
  fi
}

# Copies the data, keeps the original until AdGuard Home is proven to work.
move_agh_data() {
  free_kb=$(df -k "$MNT" | tail -n 1 | awk '{print $4}')
  if [ "${free_kb:-0}" -lt $((AGH_DATA_KB + 10240)) ]; then
    warn "Not enough space on the stick for AdGuard Home's data. Skipped, swap still works."
    return 0
  fi
  [ -d "$MNT/AGH_data" ] && mv "$MNT/AGH_data" "$MNT/AGH_data.old.$(date +%s)"
  mkdir -p "$MNT/AGH_data"; chmod 700 "$MNT/AGH_data"
  if ! run cp -a "$AGH_DATA/." "$MNT/AGH_data/" || ! run sync || ! same_files "$AGH_DATA" "$MNT/AGH_data"; then
    rm -rf "$MNT/AGH_data"
    fail "Copying AdGuard Home's data failed" "The stick is full or returned errors." \
      "Run format again. It tests the stick." "Use another stick."
  fi
  if ! run mv "$AGH_DATA" "$AGH_FLASH"; then
    rm -rf "$MNT/AGH_data" "$AGH_FLASH"
    fail "Could not set the old data aside" "The internal flash is full or read-only." "Reboot the router and retry."
  fi
  DATA_MOVED=1
  mkdir -p "$AGH_DATA"; chmod 700 "$AGH_DATA"
  run mount -o bind "$MNT/AGH_data" "$AGH_DATA"
  is_mounted "$AGH_DATA" || fail "Could not connect the data folder to the stick" "The firmware refused the mount." \
    "Reboot the router and retry." "If it fails again, please report it with the log."
  good "AdGuard Home's data copied and compared"
}

tune_agh() {
  if grep -q "procd_set_param env" "$AGH_INIT"; then
    warn "This firmware already sets variables for AdGuard Home. Memory tuning skipped."
    text "To do it yourself, add GOGC=40 to the env line in $AGH_INIT"
    return 0
  fi
  cp "$AGH_INIT" "$AGH_INIT_BAK" || { warn "Could not back up $AGH_INIT. Memory tuning skipped."; return 0; }
  sed -i '/procd_set_param command .*AdGuardHome/i\    procd_set_param env GOGC=40' "$AGH_INIT"
  if [ "$(grep -c GOGC "$AGH_INIT")" = 1 ] && sh -n "$AGH_INIT" 2>/dev/null; then
    GOGC_SET=1
    good "Memory setting added (backup: $AGH_INIT_BAK)"
  else
    cp "$AGH_INIT_BAK" "$AGH_INIT"
    warn "The AdGuard Home start file looks different on this firmware. Memory tuning skipped."
  fi
}

cmd_install() {
  # Somebody already set up USB swap differently: do not add a second setup.
  if [ -n "$OTHER_SVC" ]; then
    title "INSTALL"
    good "USB swap is already set up another way ($OTHER_SVC). It is left alone."
    if [ $AGH = 0 ] || [ $AGH_GOGC = 1 ]; then good "Nothing left to do."; echo; exit 0; fi
    step "Only the missing AdGuard Home memory setting will be added"
    DO_SWAP=0
  else
    choose_disk "$1"
    title "INSTALL ON $DISK"
    DO_SWAP=1
    if [ "$(disk_state "$DISK")" = unformatted ]; then
      fail "The stick is not prepared" "It lacks the swap and data partitions this script creates." \
        "Prepare it first (erases the stick): sh $SELF format" \
        "Just formatted it? Unplug it, plug it in again and retry."
    fi
  fi
  have swapon || fail "swapon is missing" "This firmware does not include the swap tools." \
    "Run: opkg update && opkg install block-mount" "Then run install again."
  confirm_model

  STAGE=install
  SW_BEFORE=$SW_T
  [ $AGH = 1 ] && recover_leftovers

  if [ $DO_SWAP = 1 ]; then
    step "Turning on swap"
    [ $OURS = 1 ] || SERVICE_NEW=1
    write_service
    sh -n "$SERVICE" 2>> "$LOG" || fail "Could not write the boot service" "The internal flash is probably full." \
      "Free some flash, for example by removing a plug-in, then retry."
    run "$SERVICE" enable
    run "$SERVICE" start
    grep -q "^${DISK}1 " /proc/swaps || fail "Swap did not start" "The kernel refused the swap partition." \
      "Run format again, then install." "Reboot the router and retry." "Use another stick."
    is_mounted "$MNT" || fail "The data partition did not mount" "The file system is damaged or not supported by this kernel." \
      "Run format again on the router, not on a PC." "Reboot the router and retry."
    [ -e "$RCLINK" ] || fail "The service was not enabled for boot" "The internal flash is probably full or read-only." \
      "Check the Flash line in the system check: sh $SELF"
    good "Swap is on and will start at every boot"
    SERVICE_NEW=0; SWAP_KEPT=1      # proven to work, so keep it even if a later step fails
    for f in "$SERVICE" "$RCLINK"; do
      grep -qx "$f" "$KEEP" 2>/dev/null || echo "$f" >> "$KEEP"
    done
  fi

  if [ $AGH = 1 ]; then
    want_data=0; want_gogc=0
    if [ $DO_SWAP = 1 ]; then
      start_nr=$(sed -n 's/^START=//p' "$AGH_INIT")
      if [ -L "$AGH_DATA" ]; then warn "This model manages AdGuard Home's data folder itself. It stays where it is."
      elif is_mounted "$AGH_DATA"; then good "AdGuard Home's data is already on the stick"
      elif [ ! -d "$AGH_DATA" ]; then warn "AdGuard Home has no data yet. Start it once, then run install again."
      elif [ "${start_nr:-0}" -le 15 ]; then warn "AdGuard Home starts before the stick is ready on this model. Data stays on flash."
      else want_data=1
      fi
    fi
    if [ $AGH_GOGC = 1 ]; then good "Memory setting is already there"; else want_gogc=1; fi

    if [ $want_data = 1 ] || [ $want_gogc = 1 ]; then
      DNS_BEFORE=0; [ -n "$AGH_PID" ] && dns_works && DNS_BEFORE=1
      step "Changing AdGuard Home. DNS stops for up to a minute."
      if [ -n "$AGH_PID" ]; then
        agh_stop || fail "AdGuard Home does not stop" "The process hangs." "Reboot the router and run install again."
      fi
      [ $want_data = 1 ] && move_agh_data
      [ $want_gogc = 1 ] && tune_agh
      if [ $AGH_ON = 1 ] || [ -n "$AGH_PID" ]; then
        run "$AGH_INIT" start
        AGH_STOPPED=0
        step "Checking that AdGuard Home works"
        agh_healthy || fail "AdGuard Home does not work with the new settings" "It did not start, or it does not answer DNS." \
          "Wait a minute and check that the internet works." \
          "Look at its log: logread | grep -i adguard | tail" \
          "Run install again. If it fails twice, please report it with the log."
        if [ $DNS_BEFORE = 1 ]; then good "AdGuard Home runs and answers DNS"
        else good "AdGuard Home runs"; warn "DNS could not be compared, because it did not answer before either."; fi
      else
        AGH_STOPPED=0
        good "AdGuard Home is turned off. The changes apply when you turn it on."
      fi
      rm -rf "$AGH_FLASH"
    elif [ $AGH_ON = 1 ] && [ -z "$(pidof AdGuardHome)" ]; then
      step "AdGuard Home was not running. Starting it."
      DNS_BEFORE=0
      run "$AGH_INIT" start
      agh_healthy || fail "AdGuard Home does not start" "It is enabled, but stops right away." \
        "Look at its log: logread | grep -i adguard | tail" "Reboot the router and run the system check."
      good "AdGuard Home runs"
    fi
  fi

  STAGE=""
  gather
  title "RESULT"
  if [ $DO_SWAP = 1 ]; then row ok "Swap" "$(mb "$SW_T") MB" "before: $(mb "$SW_BEFORE") MB"; fi
  if [ $AGH = 1 ]; then
    row ok "AdGuard data" "on $(loc_name)" ""
    if [ $AGH_GOGC = 1 ]; then row ok "AdGuard memory" "tuned" ""; else row warn "AdGuard memory" "not tuned" "see above"; fi
  fi
  title "NEXT STEP"
  if [ $DO_SWAP = 1 ]; then
    text "1. Reboot, to make sure it also starts by itself:"
    cmdline "reboot"
    text "2. Copy this script to the router again and run the system check."
    text "Never unplug the stick while the router is on."
  else
    text "No reboot needed. Use the router normally, then run the system check again:"
    cmdline "sh $SELF"
  fi
  echo
}

# ===========================================================================
# uninstall
# ===========================================================================

cmd_uninstall() {
  title "UNINSTALL"
  if [ $OURS = 0 ] && [ ! -e "$RCLINK" ]; then
    if [ -n "$OTHER_SVC" ]; then warn "USB swap was set up another way ($OTHER_SVC). This script does not touch it."
    else good "The boot service is not installed."; fi
  else
    remove_service
    good "Boot service removed"
  fi
  if grep -q "procd_set_param env GOGC=40" "$AGH_INIT" 2>/dev/null; then
    if [ -n "$OTHER_SVC" ]; then text "The AdGuard Home memory setting stays. To remove it, delete the GOGC line in $AGH_INIT"
    else sed -i '/procd_set_param env GOGC=40/d' "$AGH_INIT"; good "AdGuard Home memory setting removed"; fi
  fi
  [ -n "$OTHER_SVC" ] && { echo; return 0; }
  title "NEXT STEP"
  text "1. Reboot BEFORE you unplug the stick:"
  cmdline "reboot"
  text "2. AdGuard Home then downloads its blocklists again. Your settings are kept."
  text "   The old query log stays on the stick in the folder AGH_data."
  echo
}

# ===========================================================================
# Start
# ===========================================================================

usage() {
  cat <<EOF

 Usage: sh $SELF [command] [--plain]

   (none)               system check, changes nothing
   ram                  show the biggest memory users
   format [/dev/sda]    prepare the USB stick (ERASES it)
   install [/dev/sda]   set up swap and tune AdGuard Home
   uninstall            undo everything
   --plain              no colors, no special characters

EOF
}

PLAIN=0; CMD=""; ARG=""
for a in "$@"; do
  case "$a" in
    --plain) PLAIN=1 ;;
    -h|--help|help) usage; exit 0 ;;
    *) if [ -z "$CMD" ]; then CMD=$a; else ARG=$a; fi ;;
  esac
done
CMD=${CMD:-check}
setup_screen

case "$CMD" in
  check|status|ram|format|install|uninstall) ;;
  *) usage; exit 1 ;;
esac

if [ "$(id -u)" != 0 ]; then echo " $BAD Run this as root on the router, for example: ssh root@192.168.8.1"; exit 1; fi
if [ ! -f /etc/glversion ]; then
  echo " $BAD This is not a GL.iNet router (/etc/glversion is missing). Nothing was changed."
  echo "   Run the script on the router itself, not on your computer."
  exit 1
fi
if ! mkdir "$LOCK" 2>/dev/null; then
  # A lock left behind by a killed run is ignored.
  if grep -q "${SELF##*/}" "/proc/$(cat "$LOCK/pid" 2>/dev/null || echo none)/cmdline" 2>/dev/null; then
    echo " $BAD The script is already running in another window. Wait until it is done."
    exit 1
  fi
fi
echo $$ > "$LOCK/pid"
trap finish EXIT
trap on_interrupt INT TERM HUP
trap 'finish; exit 1' PIPE
mkdir -p "$WORK"
: > "$LOG"

show_header
gather
case "$CMD" in
  check|status)
    show_check; show_diagnosis; show_improvements
    # Nothing left to improve: show what could be turned off instead.
    [ $LEFT = 0 ] && [ $BLOCKED = 0 ] && show_ram
    show_next ;;
  ram)       show_ram; echo ;;
  format)    show_check; cmd_format "$ARG" ;;
  install)   show_check; cmd_install "$ARG" ;;
  uninstall) cmd_uninstall ;;
esac
exit 0

# ---------------------------------------------------------------------------
# FORMAT ON A PC (Linux), if the router cannot do it
#
#   Find the stick first. TRAN must say "usb". A wrong name erases that disk!
#     lsblk -o NAME,SIZE,TRAN,MODEL,MOUNTPOINTS
#
#   Replace sdX with your stick:
#     sudo umount /dev/sdX?*
#     sudo wipefs -a /dev/sdX
#     sudo parted -s /dev/sdX mklabel msdos \
#       mkpart primary linux-swap 1MiB 2049MiB \
#       mkpart primary ext4 2049MiB 100%
#     sudo mkswap /dev/sdX1
#     sudo mkfs.ext4 -O ^orphan_file,^metadata_csum_seed /dev/sdX2
#
#   Then plug it into the router and run: sh glinet-usb-swap.sh install
# ---------------------------------------------------------------------------
