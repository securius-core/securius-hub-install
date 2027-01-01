#!/usr/bin/env bash

set -euo pipefail

OUR_NET="securius-lan"
LAN_NET="$OUR_NET"
SUITE_NET="securius-suite"
HUB_NAME="securius-hub"
PIHOLE_NAME="securius-pihole"
# The exact images of this release, written here by the release script.
HUB_IMAGE="ghcr.io/securius-core/securius-hub@sha256:f6c0695fd63accc4c71bf6f0a67d2e198e63f60223d0ce594694d1e4a0d2dfd5"
HUB_PORT="48080"
# mDNS name Hub is reached by. Under macvlan the container must own it: Docker disables
# host-port publishing, so the container IP is the only reachable path.
HUB_HOSTNAME="securius-hub"
HOST_ALT_NAME="securius-device"
# Set true once Hub actually holds its macvlan/qnet LAN IP (see start_hub).
MACVLAN_OK="false"
DATA_VOL="hub_data"
HOST_SOCKET="/var/run/docker.sock"
CHANNEL_VOL="securius-update-channel"
# Marks the volumes as ours: the uninstall in Hub deletes them by it.
DATA_LABEL="securius.data=hub"
UPDATER_NAME="securius-hub-updater"
UPDATER_IMAGE="ghcr.io/securius-core/securius-hub-updater@sha256:5b9e88db3c11881373df27591e52db6c6c4c6754afe56d7cda2b98dc3371008d"
# Docker keeps a container's log for ever unless told otherwise.
LOG_LIMIT="--log-driver json-file --log-opt max-size=10m --log-opt max-file=3"
# QNAP's inherited container DNS resolves intermittently (EAI_AGAIN). Containers that reach
# the internet by name use explicit resolvers. Pi-hole keeps its own DNS config.
DNS_PRIMARY="9.9.9.9" # Quad9
DNS_FALLBACK="149.112.112.112"
OCTET_HIGH=99
OCTET_LOW=50

if [ -t 1 ]; then
  C_B="\033[1m"; C_G="\033[32m"; C_Y="\033[33m"; C_R="\033[31m"; C_0="\033[0m"
else
  C_B=""; C_G=""; C_Y=""; C_R=""; C_0=""
fi
info() { printf "%b\n" "${C_B}==>${C_0} $*"; }
ok()   { printf "%b\n" "${C_G}  ok${C_0} $*"; }
warn() { printf "%b\n" "${C_Y}  ! ${C_0} $*" >&2; }
die()  { printf "%b\n" "${C_R}ERROR:${C_0} $*" >&2; exit 1; }

DOCKER="docker"

# Empty when already root, "sudo" otherwise. Used only by the mDNS-ownership step.
SUDO=""
[ "$(id -u)" -ne 0 ] && command -v sudo >/dev/null 2>&1 && SUDO="sudo"

# Hub's "Forgot password?" page shows the ssh command for this device, with the user who installs it.
SSH_USER="${SECURIUS_SSH_USER:-${SUDO_USER:-$(id -un 2>/dev/null)}}"

HOST_TYPE="linux"
detect_host_type() {
  info "Detecting host type"
  if [ -f /etc/config/uLinux.conf ] || command -v getcfg >/dev/null 2>&1 \
     || $DOCKER network ls --format '{{.Driver}}' 2>/dev/null | grep -qiw qnet; then
    HOST_TYPE="qnap"
    ok "Detected QNAP / Container Station"
  elif [ -f /etc/synoinfo.conf ] || [ -f /etc.defaults/synoinfo.conf ] \
       || command -v synogetkeyvalue >/dev/null 2>&1; then
    # Synology: best-effort, unverified on real hardware. Do not add model-specific interface
    # guesses (bond0/eth0/ovs_eth0 vary by model) until validated.
    HOST_TYPE="synology"
    ok "Detected Synology / Container Manager"
  else
    HOST_TYPE="linux"
    ok "Detected standard Linux"
  fi
}

is_nas() { [ "$HOST_TYPE" = "qnap" ] || [ "$HOST_TYPE" = "synology" ]; }

# Repair an interrupted dpkg/apt state before any apt work (get.docker.com uses apt).
# A power-cycle mid apt-get leaves dpkg half-configured and every retry then fails
# identically. Both commands are no-ops on a healthy system. Locks are never removed:
# a live apt legitimately holding one must not be forced.
apt_recover() {
  command -v dpkg >/dev/null 2>&1 && command -v apt-get >/dev/null 2>&1 || return 0  # not apt-based (NAS)
  local SUDO=""
  if [ "$(id -u)" -ne 0 ]; then
    command -v sudo >/dev/null 2>&1 || { warn "dpkg repair skipped (not root, no sudo)"; return 0; }
    SUDO="sudo"
  fi
  if command -v fuser >/dev/null 2>&1 && $SUDO fuser /var/lib/dpkg/lock-frontend >/dev/null 2>&1; then
    warn "apt/dpkg busy (lock held by a running process) - skipping repair; a retry will self-heal"
    return 0
  fi
  info "Repairing any interrupted dpkg/apt state (harmless no-op on a clean system)"
  $SUDO dpkg --configure -a   || warn "dpkg --configure -a could not fully repair (continuing; a real error will surface below)"
  $SUDO apt-get -f install -y || warn "apt-get -f install could not fix broken deps (continuing)"
  # Escalation: a package left flagged reinstall-required (dpkg ReInst=R) is NOT fixable by
  # the two commands above - it has to be re-fetched and re-unpacked. This is the state a
  # power cut during our own Docker install can leave behind.
  local reinst=""
  reinst="$(dpkg-query -Wf '${Package} ${Status}\n' 2>/dev/null | awk '$3=="reinstreq"{print $1}' | tr '\n' ' ' | sed 's/ $//')" || true
  if [ -n "$reinst" ]; then
    info "dpkg reports reinstall-required: ${reinst} - reinstalling"
    $SUDO apt-get install --reinstall -y $reinst || warn "--reinstall of [${reinst}] did not succeed (continuing)"
  fi
}

ensure_docker() {
  info "Checking Docker"
  # Must run before the `command -v docker` check: a docker-ce unpacked but not configured
  # has a binary present yet cannot start.
  apt_recover
  if command -v docker >/dev/null 2>&1; then
    ok "Docker already installed - $(docker --version 2>/dev/null || echo 'version unknown') (not reinstalling)"
  else
    install_docker
  fi
  resolve_docker_cmd
  detect_compose
}

install_docker() {
  if is_nas; then
    die "Docker is not installed on this NAS, and the generic Docker installer does not
     work on NAS firmware. Install it from your NAS App Center, then re-run this script:
       QNAP     ->  Container Station
       Synology ->  Container Manager"
  fi
  info "Docker not found - installing via the official get.docker.com script"
  command -v curl >/dev/null 2>&1 || die "curl is required to install Docker. Install curl and re-run."
  if [ "$(id -u)" -eq 0 ]; then
    curl -fsSL https://get.docker.com | sh || die "Docker installation failed."
  elif command -v sudo >/dev/null 2>&1; then
    curl -fsSL https://get.docker.com | sudo sh || die "Docker installation failed."
  else
    die "Docker is missing and this user can't elevate (no sudo). Re-run as root."
  fi
  ok "Docker installed"
  if [ "$(id -u)" -ne 0 ] && command -v sudo >/dev/null 2>&1; then
    sudo usermod -aG docker "$(id -un)" 2>/dev/null || true
  fi
}

resolve_docker_cmd() {
  if docker info >/dev/null 2>&1; then
    DOCKER="docker"
  elif [ "$(id -u)" -ne 0 ] && command -v sudo >/dev/null 2>&1 && sudo -n docker info >/dev/null 2>&1; then
    DOCKER="sudo docker"
    warn "Using 'sudo docker' (the 'docker' group isn't active in this session yet)."
  else
    if [ "$(id -u)" -ne 0 ]; then
      die "Can't reach the Docker daemon as user '$(id -un)'. Re-run as root, e.g.:
       curl -fsSL <url>/install.sh | sudo bash
     or add your user to the 'docker' group:  sudo usermod -aG docker $(id -un)  (then log out/in)."
    fi
    die "Docker daemon is not reachable (is it running?). Try: systemctl start docker"
  fi
  ok "Docker daemon reachable"
}

detect_compose() {
  if $DOCKER compose version >/dev/null 2>&1; then
    ok "Docker Compose v2 available"
  elif command -v docker-compose >/dev/null 2>&1; then
    ok "Docker Compose v1 (legacy) available"
  else
    warn "Docker Compose not found - not required by this installer; continuing."
  fi
}

SYS_NET="/sys/class/net"
is_wifi() { [ -e "$SYS_NET/$1/wireless" ] || [ -e "$SYS_NET/$1/phy80211" ]; }
is_cable() { ! is_wifi "$1" && { [ -e "$SYS_NET/$1/device" ] || [ -e "$SYS_NET/$1/bridge" ] || [ -e "$SYS_NET/$1/bonding" ]; }; }
route_dev() { awk '{for(i=1;i<=NF;i++) if($i=="dev"){print $(i+1); exit}}' <<<"$1"; }

# The default route. If that is Wi-Fi and a cable is connected too: the one over the cable, because
# a Wi-Fi card does not carry a second address for Hub.
default_route() {
  local routes first line
  routes="$(ip route 2>/dev/null | grep '^default ' || true)"
  first="$(head -n1 <<<"$routes")"
  if is_wifi "$(route_dev "$first")"; then
    while read -r line; do
      if is_cable "$(route_dev "$line")"; then echo "$line"; return; fi
    done <<<"$routes"
  fi
  echo "$first"
}

# Hub and Pi-hole take addresses of their own on the network of this device. On the network of a
# hosting provider that can get the server banned, so there nothing is asked and nothing is taken.
is_home_address() {
  case "$1" in
    10.*|192.168.*) return 0 ;;
    172.1[6-9].*|172.2[0-9].*|172.3[01].*) return 0 ;;
    169.254.*) return 0 ;; # the card has no address yet
  esac
  return 1
}
# The providers that name themselves in the machine's own data. Also for the servers that see only a
# private address. A virtual machine at home has other names there (QEMU, VMware, VirtualBox, Hyper-V).
SYS_DMI="/sys/class/dmi/id"
SYS_XEN="/sys/hypervisor/uuid"
at_provider() {
  local vendor="" product="" tag="" bios="" xen=""
  { read -r vendor < "$SYS_DMI/sys_vendor"; read -r product < "$SYS_DMI/product_name"
    read -r tag < "$SYS_DMI/chassis_asset_tag"; read -r bios < "$SYS_DMI/bios_version"; read -r xen < "$SYS_XEN"; } 2>/dev/null || true
  case "$vendor" in
    "Amazon EC2"*|DigitalOcean*|Hetzner*|NWCS*|Vultr*|Linode*|Akamai*|Scaleway*|UpCloud*|"Alibaba Cloud"*|"Tencent Cloud"*) return 0 ;;
  esac
  case "$product" in "Google Compute Engine"*|"Alibaba Cloud"*|Exoscale*|CloudSigma*|CloudCIX*) return 0 ;; esac
  # the first one is Azure
  case "$tag" in 7783-7084-3265-9085-8269-3286-77*|OracleCloud.com*|OpenTelekomCloud*|HUAWEICLOUD*) return 0 ;; esac
  case "$bios" in *amazon*) return 0 ;; esac
  case "$xen" in ec2*) return 0 ;; esac
  return 1
}
require_home() {
  local dev address main
  main="$(route_dev "$(default_route)")"
  for dev in "$main" $(ls "$SYS_NET" 2>/dev/null); do
    [ -n "$dev" ] || continue
    # not the ones of a VPN: they are not the network this device is connected to
    [ "$dev" = "$main" ] || [ -e "$SYS_NET/$dev/device" ] || is_cable "$dev" || continue
    for address in $(addresses_of "$dev"); do
      is_home_address "$address" || not_at_home
    done
  done
  if at_provider; then not_at_home; fi
}
not_at_home() {
  die "This device is connected directly to the internet or runs at a hosting provider. Securius Hub works only in a home network, behind a router. Nothing was installed or changed."
}

require_cable() {
  local dev
  dev="$(route_dev "$(default_route)")"
  if [ -n "$dev" ] && is_wifi "$dev"; then
    die "This device is connected only over Wi-Fi. Hub needs a network cable. Connect the device to your router with a cable, then run this command again."
  fi
}

GATEWAY=""; IFACE=""; HOST_IP=""; PREFIX=""; SUBNET_CIDR=""; BASE3=""
qnet_param() {
  local net
  net="$($DOCKER network ls --filter driver=qnet --format '{{.Name}}' 2>/dev/null | head -n1)"
  [ -n "$net" ] || return 0
  $DOCKER network inspect "$net" --format "{{range .IPAM.Config}}{{.$1}}{{\"\n\"}}{{end}}" 2>/dev/null \
    | grep -v '^$' | head -n1 || true
}
lan_die() {
  if [ "$HOST_TYPE" = "synology" ]; then
    die "Synology auto-configuration is best-effort and has not been verified on real
     Synology hardware. $1
     Skipping Synology-specific network settings - set Hub up manually or contact
     Securius support."
  fi
  die "$1"
}
detect_lan() {
  info "Detecting LAN parameters from the host"

  command -v ip >/dev/null 2>&1 || lan_die "'ip' command not found; cannot detect networking."

  local route gw iface
  route="$(default_route)"
  [ -n "$route" ] || lan_die "Could not find a default route in 'ip route' output."
  gw="$(awk '{for(i=1;i<=NF;i++) if($i=="via") print $(i+1)}' <<<"$route")"
  iface="$(awk '{for(i=1;i<=NF;i++) if($i=="dev") print $(i+1)}' <<<"$route")"
  [ -n "$gw" ] && [ -n "$iface" ] \
    || lan_die "Could not parse gateway/interface from default route: '$route'"
  GATEWAY="$gw"; IFACE="$iface"

  local cidr
  cidr="$(ip addr show "$IFACE" 2>/dev/null | awk '{for(i=1;i<=NF;i++) if($i=="inet"){print $(i+1); exit}}' || true)"
  [ -n "$cidr" ] || lan_die "Interface '$IFACE' has no IPv4 address."
  HOST_IP="${cidr%/*}"
  PREFIX="${cidr#*/}"
  BASE3="${HOST_IP%.*}"

  SUBNET_CIDR="$(network_cidr "$HOST_IP" "$PREFIX")"

  if [ "$HOST_TYPE" = "qnap" ] && ! outdated "$($DOCKER network ls --filter driver=qnet --format '{{.Name}}' 2>/dev/null | head -n1)"; then
    local qsub qgw
    qsub="$(qnet_param Subnet)"
    qgw="$(qnet_param Gateway)"
    if [ -n "$qsub" ] && [ "$qsub" != "$SUBNET_CIDR" ]; then
      warn "qnet network reports subnet $qsub; host route gave $SUBNET_CIDR. Using qnet value."
      SUBNET_CIDR="$qsub"
    fi
    if [ -n "$qgw" ] && [ "$qgw" != "$GATEWAY" ]; then
      warn "qnet network reports gateway $qgw; host route gave $GATEWAY. Using qnet value."
      GATEWAY="$qgw"
    fi
  fi

  ok "Interface : $IFACE"
  ok "Host IP   : $HOST_IP/$PREFIX"
  ok "Gateway   : $GATEWAY"
  ok "Subnet    : $SUBNET_CIDR"

  # Larger than /24 (mesh systems use /22): the window next to this device is always inside it.
  if [ "$PREFIX" -gt 24 ]; then
    warn "Subnet prefix is /$PREFIX, not /24. The .$OCTET_LOW-.$OCTET_HIGH claim window is"
    warn "evaluated within ${BASE3}.0/24; on an unusual prefix double-check the result."
  fi
}

ip_to_int() { local IFS=.; read -r a b c d <<<"$1"; echo "$(( (a<<24)+(b<<16)+(c<<8)+d ))"; }
int_to_ip() { local i=$1; echo "$(( (i>>24)&255 )).$(( (i>>16)&255 )).$(( (i>>8)&255 )).$(( i&255 ))"; }
network_cidr() {
  local ip_int mask net
  ip_int="$(ip_to_int "$1")"
  if [ "$2" -eq 0 ]; then mask=0; else mask=$(( (0xFFFFFFFF << (32 - $2)) & 0xFFFFFFFF )); fi
  net=$(( ip_int & mask ))
  echo "$(int_to_ip "$net")/$2"
}

PING_OPTS="-c1 -W1"
select_ping() {
  if ping -c1 -W1 127.0.0.1 >/dev/null 2>&1; then PING_OPTS="-c1 -W1"
  elif ping -c1 -w1 127.0.0.1 >/dev/null 2>&1; then PING_OPTS="-c1 -w1"
  else PING_OPTS="-c1"; warn "ping has no usable timeout flag; address probes may be slow."; fi
}
# Many devices do not answer a ping, but every one answers the question "who has this address" that
# comes before it: then the system knows its MAC (flag 0x0 = nobody answered). A device that is
# turned off stays invisible.
is_alive() {
  ping $PING_OPTS "$1" >/dev/null 2>&1 && return 0
  awk -v ip="$1" '$1 == ip && $3 != "0x0" && $4 != "00:00:00:00:00:00" { found = 1 } END { exit !found }' /proc/net/arp 2>/dev/null
}

# Addresses that are reserved in a home network of Docker or belong to a container, also to a stopped
# one. This device cannot reach the containers on such a network, so to a ping their addresses look free.
network_addresses() {
  local ids
  ids="$($DOCKER network ls -q --filter driver=macvlan --filter driver=qnet)"
  [ -z "$ids" ] || $DOCKER network inspect $ids --format \
    '{{range .IPAM.Config}}{{range .AuxAddress}}{{.}} {{end}}{{end}}{{range .Containers}}{{.IPv4Address}} {{end}}' 2>/dev/null \
    | tr ' ' '\n' | sed 's#/.*##' || true
  ids="$($DOCKER ps -aq)"
  [ -z "$ids" ] || $DOCKER inspect $ids --format \
    '{{range .NetworkSettings.Networks}}{{with .IPAMConfig}}{{.IPv4Address}} {{end}}{{end}}' 2>/dev/null | tr ' ' '\n' || true
}

# A free address, the wanted one ($1) first. GIVEN: the ones this run has given out.
GIVEN=""; FREE_IP=""
free_address() {
  local octet candidate used
  used="$(network_addresses; printf '%s\n' $GIVEN)"
  FREE_IP=""
  for candidate in $1 $(for (( octet=OCTET_HIGH; octet>=OCTET_LOW; octet-- )); do echo "${BASE3}.${octet}"; done); do
    [ "$candidate" = "$GATEWAY" ] && continue
    [ "$candidate" = "$HOST_IP" ] && continue
    grep -qxF "$candidate" <<<"$used" && continue
    if is_alive "$candidate"; then continue; fi
    FREE_IP="$candidate"
    GIVEN="$GIVEN $candidate"
    return 0
  done
  die "No free address found in ${BASE3}.$OCTET_LOW-.$OCTET_HIGH. Free one up and re-run."
}

HUB_IP=""
pick_hub_ip() { # $1: the address to try first
  info "Selecting a free LAN IP for Hub (.$OCTET_HIGH -> .$OCTET_LOW)"
  select_ping
  free_address "${1:-}"
  HUB_IP="$FREE_IP"
  ok "Chose $HUB_IP for Hub"
}

at_home() { [ "$(network_cidr "$1" "${SUBNET_CIDR#*/}")" = "$SUBNET_CIDR" ]; }
# An address of before, on the network of now: the same one, or the one with the same end.
same_end() { if at_home "$1"; then echo "$1"; else echo "${BASE3}.${1##*.}"; fi; }
addresses_of() { ip -4 addr show $1 2>/dev/null | awk '$1 == "inet" {print $2}'; }

# Was this network made for another router or another network card? Then Docker still has it, but
# nobody at home reaches an address on it, or its containers do not even start.
outdated() {
  local about driver parent ranges range gateway cidr
  about="$($DOCKER network inspect "$1" --format \
    '{{.Driver}}|{{index .Options "parent"}}|{{range .IPAM.Config}}{{.Subnet}},{{.Gateway}} {{end}}' 2>/dev/null)" || return 1
  IFS='|' read -r driver parent ranges <<<"$about"
  case "$driver" in
    macvlan)
      [ -n "$parent" ] || return 1
      [ -e "$SYS_NET/$parent" ] || return 0
      if [ "$parent" != "$IFACE" ] && [ "$(cat "$SYS_NET/$parent/operstate" 2>/dev/null)" = "down" ]; then return 0; fi ;;
    qnet) parent="" ;; # its card has other names; any address of this device may be the one
    *) return 1 ;;
  esac
  for range in $ranges; do
    gateway="${range#*,}"; range="${range%,*}"
    [[ "$range" == *.*/* ]] || continue
    if [ "$parent" = "$IFACE" ] && [ "$gateway" != "$GATEWAY" ]; then continue; fi
    # On QNAP only for our own network: one of the user's may lead to another router on purpose.
    if [ "$driver" = "qnet" ] && [ "$1" = "$OUR_NET" ] && [ "$range" = "$SUBNET_CIDR" ] && [[ "$gateway" == *.* ]] && [ "$gateway" != "$GATEWAY" ]; then continue; fi
    for cidr in $(addresses_of "$parent") $HOST_IP/$PREFIX; do
      if [ "$(network_cidr "${cidr%/*}" "${range#*/}")" = "$range" ]; then return 1; fi
    done
  done
  return 0
}

# The containers on our network that Docker cannot start or nobody can reach, to be put on the new
# one: "<id> <its fixed address, or ->". They and their data stay as they are.
MOVED=""
remove_outdated_network() {
  local id fixed
  while read -r id fixed; do
    [ -n "$id" ] || continue
    if [ "$id" != "$($DOCKER inspect -f '{{.Id}}' "$HUB_NAME")" ]; then MOVED="$MOVED$id ${fixed:--}"$'\n'; fi
    $DOCKER network disconnect -f "$LAN_NET" "$id" >/dev/null 2>&1 || true
  done < <($DOCKER inspect $($DOCKER ps -aq) --format \
    '{{$id := .Id}}{{with index .NetworkSettings.Networks "'"$LAN_NET"'"}}{{$id}} {{with .IPAMConfig}}{{.IPv4Address}}{{end}}{{end}}' 2>/dev/null)
  local err
  err="$($DOCKER network rm "$LAN_NET" 2>&1 >/dev/null)" || hub_failed "$err"
}

# The Pi-hole Hub installed, when a network it was on is gone: an earlier run was cut off between the old
# network and the new one, or a network was removed or made again while Pi-hole was stopped. Then Docker
# still names that network, but cannot start Pi-hole on it. Shield still knows its address.
START="" # the Pi-hole that has to be started, because it was stopped for the network
find_lost_pihole() {
  local id net was now ip gone="" fixed="" home=""
  [ "$($DOCKER inspect -f '{{index .Config.Labels "securius.managed"}}' "$PIHOLE_NAME" 2>/dev/null)" = "pihole" ] || return 0
  id="$($DOCKER inspect -f '{{.Id}}' "$PIHOLE_NAME")"
  while IFS='|' read -r net was ip; do
    [ -n "$net" ] || continue
    now="$($DOCKER network inspect -f '{{.Id}}' "$net" 2>/dev/null || true)"
    if [ -n "$now" ] && { [ -z "$was" ] || [ "$was" = "$now" ]; }; then
      if [ "$net" != "$SUITE_NET" ]; then home="$net"; fi
    else
      gone="$gone $net"
      if [ "$net" != "$SUITE_NET" ]; then fixed="$ip"; fi
    fi
  done < <($DOCKER inspect -f '{{range $net, $cfg := .NetworkSettings.Networks}}{{$net}}|{{$cfg.NetworkID}}|{{with $cfg.IPAMConfig}}{{.IPv4Address}}{{end}}{{"\n"}}{{end}}' "$PIHOLE_NAME")
  for net in $gone; do
    START="$id"
    $DOCKER network disconnect -f "$net" "$id" >/dev/null 2>&1 || true
    if [ "$net" = "$SUITE_NET" ]; then $DOCKER network connect "$SUITE_NET" "$id" >/dev/null 2>&1 || true; fi
  done
  if [ -n "$home" ] || grep -qF "$id" <<<"$MOVED"; then return 0; fi
  [[ "$fixed" == *.* ]] || fixed="$($DOCKER inspect -f '{{range .Config.Env}}{{println .}}{{end}}' securius-shield 2>/dev/null | sed -n 's/^PIHOLE_IP=\([0-9.]*\)$/\1/p' | grep . || echo "0.0.0.$OCTET_HIGH")" # not known: any address is a new one
  MOVED="$MOVED$id $fixed"$'\n'
}

NEW_PIHOLE_IP="" # the router may have the old one as its DNS server
put_back() {
  local id fixed state err pihole
  find_lost_pihole
  pihole="$($DOCKER ps -aq --no-trunc --filter "name=^/?$PIHOLE_NAME\$" --filter label=securius.managed=pihole)"
  while read -r id fixed; do
    [ -n "$id" ] || continue
    if [ "$fixed" != "-" ]; then
      free_address "$(same_end "$fixed")"
      if [ "$id" = "$pihole" ] && [ "$fixed" != "$FREE_IP" ]; then NEW_PIHOLE_IP="$FREE_IP"; fi
      fixed="--ip $FREE_IP"
    else fixed=""; fi
    err="$($DOCKER network connect $fixed "$LAN_NET" "$id" 2>&1 >/dev/null)" || hub_failed "$err"
    state="$($DOCKER inspect -f '{{.State.Running}}|{{.State.Error}}' "$id")" # not started because of the old network
    case "$state" in "true|"* | "false|") ;; *) $DOCKER start "$id" >/dev/null 2>&1 || true ;; esac
  done <<<"$MOVED"
  if [ -n "$START" ]; then $DOCKER start "$START" >/dev/null 2>&1 || true; fi
}

# The home network the existing Hub is on, and its address there: the one it has, or while it is
# stopped the one it was given (Docker then prints nothing or "invalid IP" for the first).
HUB_NET=""
read_hub_lan() {
  local net live fixed ip
  HUB_NET=""
  while IFS='|' read -r net live fixed; do
    [ -n "$net" ] && [ "$net" != "$SUITE_NET" ] || continue
    [ "$(net_driver "$net" || true)" != "bridge" ] || continue
    HUB_NET="$net"
    for ip in "$live" "$fixed"; do
      if [[ "$ip" =~ ^[0-9]+\.[0-9.]+$ ]]; then HUB_IP="$ip"; return 0; fi
    done
  done < <($DOCKER inspect "$HUB_NAME" --format \
    '{{range $net, $cfg := .NetworkSettings.Networks}}{{$net}}|{{$cfg.IPAddress}}|{{with $cfg.IPAMConfig}}{{.IPv4Address}}{{end}}{{"\n"}}{{end}}' 2>/dev/null)
}

# On a re-run, keep the existing Hub's address instead of selecting a new one.
resolve_hub_ip() {
  if container_exists; then
    read_hub_lan
    if [ -n "$HUB_NET" ] && net_exists "$HUB_NET"; then LAN_NET="$HUB_NET"; fi
    local was="$HUB_IP"
    if outdated "$LAN_NET"; then
      # A network of the user's is not ours to change.
      [ "$LAN_NET" = "$OUR_NET" ] || die "Hub uses your own Docker network '$LAN_NET', and that network no longer matches your home network. Create it again with the new addresses, then run this command again."
      info "Your router or network card has changed. Hub's home network is set up again. Your data stays."
      remove_outdated_network
      HUB_IP=""
    fi
    # The network is gone, or the user made it again for the new router while Hub was stopped.
    if [ -n "$HUB_IP" ] && ! at_home "$HUB_IP" && ! { net_exists "$LAN_NET" && container_running; }; then HUB_IP=""; fi
    if [ -n "$was" ] && [ -z "$HUB_IP" ]; then
      use_existing_network
      pick_hub_ip "$(same_end "$was")"
      return
    fi
    if [ -n "$HUB_IP" ]; then
      ok "Hub already installed - using its current LAN IP $HUB_IP (skipping IP selection)"
      use_existing_network # only when the one Hub was on is gone
      return
    fi
    warn "Hub exists but has no LAN IP yet - selecting one."
  fi
  use_existing_network
  pick_hub_ip
}

# Docker allows no second network with the addresses of the home network. When the user has a
# macvlan one already, for a Pi-hole of their own, Hub joins it. It stays theirs: the uninstall
# removes only a network with our name.
use_existing_network() {
  if [ "$HOST_TYPE" = "qnap" ] || net_exists "$LAN_NET"; then return 0; fi
  local net
  for net in $($DOCKER network ls --filter driver=macvlan --format '{{.Name}}'); do
    if shareable "$net"; then
      LAN_NET="$net"
      ok "Using your existing network '$net'."
      return 0
    fi
  done
}

# Same cable, same addresses, same router, and its containers can reach each other.
shareable() {
  local about
  about="$($DOCKER network inspect "$1" --format \
    '{{.Scope}}|{{.Internal}}|{{index .Options "parent"}}|{{index .Options "macvlan_mode"}}|{{range .IPAM.Config}} {{.Subnet}},{{.Gateway}} {{end}}' 2>/dev/null)" || return 1
  case "$about" in
    "local|false|$IFACE||"*" $SUBNET_CIDR,$GATEWAY "*) return 0 ;;
    "local|false|$IFACE|bridge|"*" $SUBNET_CIDR,$GATEWAY "*) return 0 ;;
  esac
  return 1
}

net_exists() { $DOCKER network inspect "$1" >/dev/null 2>&1; }

create_suite_network() {
  info "Ensuring internal bridge '$SUITE_NET'"
  if net_exists "$SUITE_NET"; then
    ok "'$SUITE_NET' already exists"
  else
    $DOCKER network create "$SUITE_NET" >/dev/null \
      || die "Failed to create bridge network '$SUITE_NET'."
    ok "Created bridge '$SUITE_NET'"
  fi
}

# Hub's data, and the volume Hub and the updater sidecar exchange update request/status files
# through. Created before the containers, so that they carry our label.
ensure_volumes() {
  local vol
  for vol in "$DATA_VOL" "$CHANNEL_VOL"; do
    info "Ensuring volume '$vol'"
    if $DOCKER volume inspect "$vol" >/dev/null 2>&1; then
      ok "'$vol' already exists"
    else
      $DOCKER volume create --label "$DATA_LABEL" "$vol" >/dev/null \
        || die "Failed to create volume '$vol'."
      ok "Created volume '$vol'"
    fi
  done
}

# Locate Container Station's qnetwork-tool; its path depends on the CACHEDEV volume it is
# installed to. Echoes the path, non-zero if not found.
qnap_qnetwork_tool() {
  local base p
  base="$(getcfg container-station Install_Path -f /etc/config/qpkg.conf 2>/dev/null)"
  if [ -n "$base" ] && [ -x "$base/bin/qnetwork-tool" ]; then
    printf '%s' "$base/bin/qnetwork-tool"; return 0
  fi
  for p in /share/*/.qpkg/container-station/bin/qnetwork-tool; do
    [ -x "$p" ] && { printf '%s' "$p"; return 0; }
  done
  command -v qnetwork-tool 2>/dev/null && return 0
  return 1
}

# Physical NIC carrying the LAN, from qnetwork-tool. Never hardcode eth0 - boxes differ
# (eth0/eth1/bond0). Prefer the iface matching the LAN subnet, else the default-gateway
# one. QTS ships no jq, hence tr/grep/sed. `-q` is required for JSON on stdout.
qnap_physical_nic() {
  local qt json line nic
  qt="$(qnap_qnetwork_tool)" || return 1
  json="$("$qt" -q ethernet list 2>/dev/null)"
  [ -n "$json" ] || return 1
  # tr '{}' -> newlines puts each iface object on its own line; then pick by subnet, then by flag.
  line="$(printf '%s' "$json" | tr '{}' '\n' | grep -F "\"subnet\":\"$SUBNET_CIDR\"" | head -n1)"
  [ -n "$line" ] || line="$(printf '%s' "$json" | tr '{}' '\n' | grep '"default_gateway":true' | head -n1)"
  nic="$(printf '%s' "$line" | sed -n 's/.*"name":"\([^"]*\)".*/\1/p' | head -n1)"
  [ -n "$nic" ] || return 1
  printf '%s' "$nic"
}

# Verify a qnet accepts a static-IP attach. A pull failure is not an attach failure, so a
# missing test image skips the check rather than condemning a working network.
QNET_TEST_IMAGE="alpine:latest"
qnet_attachable() {
  local net="$1" ip="$2"
  if ! $DOCKER image inspect "$QNET_TEST_IMAGE" >/dev/null 2>&1; then
    $DOCKER pull "$QNET_TEST_IMAGE" >/dev/null 2>&1 || {
      warn "Could not pull $QNET_TEST_IMAGE to verify qnet attachability - skipping the check."
      return 0
    }
  fi
  $DOCKER run --rm --network "$net" --ip "$ip" "$QNET_TEST_IMAGE" true >/dev/null 2>&1
}

create_lan_network() {
  info "Ensuring LAN network '$LAN_NET'"

  if [ "$LAN_NET" = "$HUB_NET" ] && net_exists "$LAN_NET"; then # the existing Hub is on it
    ok "'$LAN_NET' already exists"
    return
  fi

  if [ "$HOST_TYPE" = "qnap" ]; then
    # Reuse an existing qnet only if it accepts a static-IP attach. A non-attachable qnet
    # under another name is the user's - leave it alone.
    if net_exists "$LAN_NET" && [ "$(net_driver "$LAN_NET")" = "qnet" ]; then
      if qnet_attachable "$LAN_NET" "$HUB_IP"; then
        ok "Reusing existing qnet network '$LAN_NET' (verified attachable)"
        return
      fi
      warn "Existing '$LAN_NET' is a qnet but rejects a static-IP attach - removing the stale network."
      $DOCKER network rm "$LAN_NET" >/dev/null 2>&1 || true
    else
      local existing
      existing="$($DOCKER network ls --filter driver=qnet --format '{{.Name}}' | head -n1)"
      if [ -n "$existing" ] && qnet_attachable "$existing" "$HUB_IP"; then
        LAN_NET="$existing"
        ok "Reusing existing qnet network '$LAN_NET' (verified attachable)"
        return
      fi
    fi

    # Both opts are required: --opt=iface must be the physical NIC, not the vswitch that
    # carries the host route ($IFACE) - a vswitch qnet is not attachable; and --ipam-driver=qnet
    # is what makes a static --ip register a reservation. Without it the attach fails with
    # "cannot find IPAM config by mac address".
    local nic
    nic="$(qnap_physical_nic)" || die "Could not determine the physical NIC behind the LAN via
     Container Station's qnetwork-tool. Create the qnet manually in Container Station
     (Network -> Create -> physical adapter on $SUBNET_CIDR, gateway $GATEWAY), then re-run -
     this script reuses any attachable qnet."
    info "Creating qnet '$LAN_NET' bound to physical NIC '$nic' (LAN $SUBNET_CIDR gw $GATEWAY)"
    if ! $DOCKER network create -d qnet \
         --opt=iface="$nic" --ipam-driver=qnet --ipam-opt=iface="$nic" \
         --subnet="$SUBNET_CIDR" --gateway="$GATEWAY" \
         "$LAN_NET" >/dev/null 2>&1; then
      die "Failed to create the qnet network '$LAN_NET' (physical NIC '$nic'). Create one in
     Container Station (Network -> Create -> physical adapter on $SUBNET_CIDR, gateway $GATEWAY)
     and re-run - this script reuses any attachable qnet."
    fi
    # Never leave a broken qnet behind for a later run to reuse.
    if qnet_attachable "$LAN_NET" "$HUB_IP"; then
      ok "Created qnet network '$LAN_NET' (NIC $nic) - verified attachable at $HUB_IP"
      sleep 1 # let qnet IPAM release the test endpoint before start_hub claims the same IP
    else
      $DOCKER network rm "$LAN_NET" >/dev/null 2>&1 || true
      die "The qnet '$LAN_NET' was created but a static-IP attach test failed - removed it so a
     re-run won't reuse a broken network. Create the qnet in Container Station (Network -> Create ->
     physical adapter on $SUBNET_CIDR, gateway $GATEWAY) and re-run."
    fi
    return
  fi

  if net_exists "$LAN_NET"; then
    ok "'$LAN_NET' already exists"
    return
  fi
  local err
  if ! err="$($DOCKER network create -d macvlan \
      --subnet="$SUBNET_CIDR" --gateway="$GATEWAY" \
      -o parent="$IFACE" \
      "$LAN_NET" 2>&1 >/dev/null)"; then
    case "$err" in
      *"overlaps with other one"*|*"already using parent interface"*)
        if [[ "$err" == *"already using parent interface"* ]] && container_exists && hidden_network; then
          die "Docker on this device is too old for this repair. Update Docker to version 27 or newer, then run this command again. Your data stays."
        fi
        die "Another Docker network already uses your home network, and Hub cannot share it. Hub was not installed." ;;
    esac
    printf "%s\n" "$err" >&2
    lan_die "Failed to create macvlan network '$LAN_NET' on parent '$IFACE'.
     The NIC may not allow macvlan (promiscuous mode), or '$IFACE' is wrong."
  fi
  ok "Created macvlan '$LAN_NET' (parent $IFACE)"
}

# Docker 26 and older keeps a record of a network that was removed while its network card had another
# name, does not list it, and refuses a new one on that card. Docker 27 ignores the record.
hidden_network() {
  local major net
  major="$($DOCKER version -f '{{.Server.Version}}' 2>/dev/null | cut -d. -f1)"
  [[ "$major" =~ ^[0-9]+$ ]] && [ "$major" -lt 27 ] || return 1
  for net in $($DOCKER network ls -q --filter driver=macvlan --filter driver=ipvlan); do
    if [ "$($DOCKER network inspect -f '{{index .Options "parent"}}' "$net" 2>/dev/null)" = "$IFACE" ]; then return 1; fi
  done
}

net_driver() { $DOCKER network inspect "$1" --format '{{.Driver}}' 2>/dev/null; }

container_exists() { $DOCKER ps -a --format '{{.Names}}' | grep -qx "$HUB_NAME"; }
container_running() { [ "$($DOCKER inspect -f '{{.State.Running}}' "$HUB_NAME" 2>/dev/null)" = "true" ]; }
on_network() { $DOCKER inspect -f '{{range $k,$v := .NetworkSettings.Networks}}{{$k}} {{end}}' "$HUB_NAME" 2>/dev/null | grep -qw "$1"; }

# Of two networks Docker sends the traffic out over the one whose name comes first. Ours are named
# for that; a network of the user's may need the priority (Docker 28 and newer).
connect_lan() {
  local first=""
  if [[ "$(printf '%s\n' "$LAN_NET" "$SUITE_NET" | LC_ALL=C sort | head -n1)" = "$SUITE_NET" ]] \
     && $DOCKER network connect --help 2>/dev/null | grep -q -- --gw-priority; then first="--gw-priority 1"; fi
  $DOCKER network connect $first --ip "$HUB_IP" "$LAN_NET" "$HUB_NAME"
}

# Whether that user may use Docker only through sudo, once signed in again over ssh.
ssh_needs_sudo() {
  command -v sudo >/dev/null 2>&1 || return 1
  [ "$(id -u "$SSH_USER" 2>/dev/null)" != "0" ] || return 1
  if id -nG "$SSH_USER" 2>/dev/null | tr ' ' '\n' | grep -qx docker; then return 1; fi
  if [ "$(id -un)" = "$SSH_USER" ]; then [ "$DOCKER" != "docker" ]; return; fi
  ! sudo -n -u "$SSH_USER" docker info >/dev/null 2>&1
}

# A network that was removed while Hub was stopped, and made again above, has the same name but is
# another one: Hub does not start until it is connected again.
reconnect_networks() {
  local net id
  while IFS='|' read -r net id; do
    [ -n "$net" ] && [ "$($DOCKER network inspect "$net" --format '{{.Id}}' 2>/dev/null)" != "$id" ] || continue
    $DOCKER network disconnect -f "$net" "$HUB_NAME" >/dev/null 2>&1 || true
    [ "$net" != "$SUITE_NET" ] || $DOCKER network connect "$SUITE_NET" "$HUB_NAME" >/dev/null 2>&1 || true
  done < <($DOCKER inspect "$HUB_NAME" --format \
    '{{range $net, $cfg := .NetworkSettings.Networks}}{{$net}}|{{$cfg.NetworkID}}{{"\n"}}{{end}}' 2>/dev/null)
}

# Hub answers, or at least runs without Docker starting it again and again.
hub_stays_up() {
  local i state first=""
  for i in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19 20; do
    state="$($DOCKER inspect -f '{{.State.Running}} {{.State.Restarting}} {{.RestartCount}}' "$HUB_NAME" 2>/dev/null)" || return 1
    [ -n "$first" ] || first="$state"
    case "$state" in "false false "*) return 1 ;; esac
    if $DOCKER exec "$HUB_NAME" node -e "fetch('http://127.0.0.1:$HUB_PORT/api/health').then(r=>process.exit(r.ok?0:1),()=>process.exit(1))" >/dev/null 2>&1; then
      return 0
    fi
    sleep 1
  done
  [ "$state" = "$first" ] && [ "${state% *}" = "true false" ]
}

# The error Hub's program ended with in its last start. Other lines with "failed" or "error" in
# Hub's log are not a reason to stop, so they are never shown as one.
hub_last_error() {
  local since
  since="$($DOCKER inspect -f '{{.State.StartedAt}}' "$HUB_NAME" 2>/dev/null)" || return 0
  $DOCKER logs --since "$since" "$HUB_NAME" 2>&1 \
    | grep -E '^([A-Za-z]*Error( \[[A-Z0-9_]+\])?: |FATAL ERROR: |su-exec: |addgroup: |/[^ ]+: line [0-9]+: |exec )' | tail -n1 || true
}

# $1 = what Docker said, when it could not start Hub at all.
hub_failed() {
  local cause
  cause="$(grep -v '^$' <<<"${1:-}" | grep -vE '^(Error: )?failed to start containers: ' | head -n1 || true)"
  [ -n "$cause" ] || cause="$($DOCKER inspect -f '{{.State.Error}}' "$HUB_NAME" 2>/dev/null || true)"
  [ -n "$cause" ] || cause="$(hub_last_error)"
  [ -n "$cause" ] || die "Hub is installed but could not start, and it gave no reason. Run this command again. If it still does not start, contact Securius support."
  printf "%s\n" "$cause" >&2
  die "Hub is installed but could not start. The reason is in the line above. Fix it, then run this command again."
}

HUB_EXISTED="false"
start_hub() {
  info "Pulling Hub image (public, no login required)"
  $DOCKER pull "$HUB_IMAGE" >/dev/null || die "Failed to pull $HUB_IMAGE"
  ok "Image ready"

  if container_exists; then
    warn "Container '$HUB_NAME' already exists - not recreating."
    HUB_EXISTED="true"
    if ! container_running; then
      reconnect_networks
      # Before the start: Docker checks then that the address is still free.
      if [ -n "$HUB_NET" ] && ! on_network "$LAN_NET"; then connect_lan >/dev/null 2>&1 || true; fi
      local err
      err="$($DOCKER start "$HUB_NAME" 2>&1 >/dev/null)" || hub_failed "$err"
      ok "Started existing '$HUB_NAME'"
    fi
    hub_stays_up || hub_failed
    read_hub_lan
  else
    local ssh_sudo=""
    if ssh_needs_sudo; then ssh_sudo=1; fi
    info "Starting Hub on '$SUITE_NET'"
    # The /channel mount is how Hub hands self-update requests to the sidecar. The updater
    # recreates Hub from its live config, so this mount carries through a self-update.
    $DOCKER run -d \
      --name "$HUB_NAME" \
      --restart unless-stopped \
      $LOG_LIMIT \
      --dns "$DNS_PRIMARY" \
      --dns "$DNS_FALLBACK" \
      --network "$SUITE_NET" \
      -p 48080-48089:48080-48089 \
      -e PORT="$HUB_PORT" \
      -e DOCKER_SOCKET="$HOST_SOCKET" \
      -e DATA_DIR=/data \
      -e HUB_ALLOWED_HOSTS="${HUB_ALLOWED_HOSTS:-}" \
      -e SECURIUS_SSH_USER="$SSH_USER" \
      -e SECURIUS_SSH_SUDO="$ssh_sudo" \
      -v "$HOST_SOCKET:$HOST_SOCKET" \
      -v "$DATA_VOL:/data" \
      -v "$CHANNEL_VOL:/channel" \
      "$HUB_IMAGE" >/dev/null \
      || die "Failed to start the Hub container."
    ok "Hub container started"
  fi

  if on_network "$LAN_NET"; then
    ok "Hub already attached to '$LAN_NET'"
    MACVLAN_OK="true"
  else
    info "Attaching Hub to '$LAN_NET' at $HUB_IP"
    if connect_lan >/dev/null 2>&1; then
      ok "Hub attached to LAN at $HUB_IP"
      MACVLAN_OK="true"
    elif [ "$HOST_TYPE" = "qnap" ]; then
      die "Could not attach Hub to the qnet network with a static IP from the CLI.
     In Container Station, attach the '$HUB_NAME' container to your qnet network and
     assign it a static IP (suggested: $HUB_IP). Then open http://$HUB_IP:$HUB_PORT"
    else
      lan_die "Could not attach Hub to '$LAN_NET' at $HUB_IP."
    fi
  fi
}

# Restart the host's avahi-daemon so it re-announces under the changed hostname.
restart_host_avahi() {
  command -v systemctl >/dev/null 2>&1 || return 0
  systemctl is-active --quiet avahi-daemon 2>/dev/null || return 0
  if $SUDO systemctl restart avahi-daemon >/dev/null 2>&1; then
    ok "Host avahi-daemon restarted"
  else
    warn "Could not restart host avahi-daemon (mDNS ownership may take a moment to settle)."
  fi
}

# Ensure exactly one publisher owns securius.local, decided by whether Hub got its LAN IP.
# macvlan up: the container must own it, so yield the name from the host if the host holds it.
# macvlan down: the host keeps it and the container stays silent.
# Only renames a host we named securius-hub - never a NAS or a user's own machine.
configure_mdns_ownership() {
  info "Configuring mDNS ownership of ${HUB_HOSTNAME}.local (macvlan: ${MACVLAN_OK})"

  if [ "$MACVLAN_OK" != "true" ]; then
    # Host keeps the name here (host-port publishing works); the container does not advertise.
    info "macvlan not active - host keeps ${HUB_HOSTNAME}.local (host-port path); container stays silent. No change."
    return 0
  fi

  # Only our own standard-Linux image is named securius-hub; any other host never claims it.
  if ! is_nas && command -v hostnamectl >/dev/null 2>&1; then
    cur="$( (hostnamectl --static 2>/dev/null || hostname 2>/dev/null) | head -n1 )"
    if [ "$cur" = "$HUB_HOSTNAME" ]; then
      info "Yielding ${HUB_HOSTNAME}.local from the host (renaming host to ${HOST_ALT_NAME})"
      if $SUDO hostnamectl set-hostname "$HOST_ALT_NAME" >/dev/null 2>&1; then
        ok "Host renamed to ${HOST_ALT_NAME}"
        if [ -f /etc/hosts ]; then
          $SUDO sed -i "s/\b${HUB_HOSTNAME}\b/${HOST_ALT_NAME}/g" /etc/hosts 2>/dev/null \
            && ok "Updated /etc/hosts (${HUB_HOSTNAME} -> ${HOST_ALT_NAME})" \
            || warn "Could not update /etc/hosts."
        fi
        restart_host_avahi
      else
        warn "Could not change the host hostname - ${HUB_HOSTNAME}.local may resolve to the (unreachable) host IP."
      fi
    else
      info "Host is '${cur:-unknown}' (not ${HUB_HOSTNAME}) - no collision; the Hub container will own ${HUB_HOSTNAME}.local."
    fi
  else
    info "NAS / no hostnamectl - not renaming the host; the Hub container owns ${HUB_HOSTNAME}.local on its LAN IP."
  fi

  # Restart so the entrypoint re-detects the macvlan interface attached after the initial
  # start. Networks and static IP survive a restart.
  if $DOCKER restart "$HUB_NAME" >/dev/null 2>&1; then
    ok "Hub restarted - its avahi now owns ${HUB_HOSTNAME}.local at ${HUB_IP}"
  else
    warn "Could not restart Hub to enable mDNS; it will enable on its next restart."
  fi
}

# Self-update sidecar; recreates the Hub container on request (Hub can't replace its own
# running process). Needs only the Docker socket and the shared channel volume.
start_updater() {
  info "Pulling updater image (public, no login required)"
  $DOCKER pull "$UPDATER_IMAGE" >/dev/null || die "Failed to pull $UPDATER_IMAGE"
  ok "Image ready"

  if $DOCKER ps -a --format '{{.Names}}' | grep -qx "$UPDATER_NAME"; then
    warn "Container '$UPDATER_NAME' already exists - not recreating."
    [ "$($DOCKER inspect -f '{{.State.Running}}' "$UPDATER_NAME" 2>/dev/null)" = "true" ] \
      || { $DOCKER start "$UPDATER_NAME" >/dev/null && ok "Started existing '$UPDATER_NAME'"; }
  else
    info "Starting Hub updater sidecar"
    $DOCKER run -d \
      --name "$UPDATER_NAME" \
      --restart unless-stopped \
      $LOG_LIMIT \
      --dns "$DNS_PRIMARY" \
      --dns "$DNS_FALLBACK" \
      -v "$HOST_SOCKET:$HOST_SOCKET" \
      -v "$CHANNEL_VOL:/channel" \
      "$UPDATER_IMAGE" >/dev/null \
      || die "Failed to start the updater container."
    ok "Updater sidecar started"
  fi
}

summary() {
  printf "\n%b\n" "${C_G}${C_B}Securius Hub is up.${C_0}"
  printf "  Open:      %bhttp://securius.local:%s%b  (or http://securius.local - port 80 redirects)\n" "$C_B" "$HUB_PORT" "$C_0"
  printf "  Or by IP:  %bhttp://%s:%s%b  (if mDNS/securius.local doesn't resolve on your device)\n" "$C_B" "$HUB_IP" "$HUB_PORT" "$C_0"
  printf "  LAN IP:    %s  (interface %s, gateway %s)\n" "$HUB_IP" "$IFACE" "$GATEWAY"
  printf "  Networks:  %s (LAN) + %s (internal)\n" "$LAN_NET" "$SUITE_NET"
  printf "  Updater:   %s installed - Hub can update itself from its UI\n" "$UPDATER_NAME"
  printf "\n"
  printf "  From here, install Shield and other products in the Hub UI. Any passwords\n"
  printf "  (e.g. your Pi-hole password) are entered there - never in this installer.\n"
  printf "\n"
  printf "  %bOpen the URL from another device on your LAN%b (a phone, laptop, or\n" "$C_Y" "$C_0"
  printf "  over VPN). The machine you ran this on cannot reach Hub's own LAN IP - that's\n"
  printf "  a normal macvlan/qnet limitation, not a failure.\n\n"
  if [ -n "$NEW_PIHOLE_IP" ]; then
    warn "Pi-hole's new address is $NEW_PIHOLE_IP. If your router uses Pi-hole as its DNS server, enter this address there."
  fi
}

# Informational only. NOT a contract point and NOT a consent gate: this installer places
# files, it does not conclude an agreement, and nothing here may be worded as "by installing
# you accept the Terms". Acceptance happens at checkout, where the customer ticks it.
#
# It is printed anyway because the intended-use limit is a real operating constraint and the
# person at the terminal is the person who decides where this runs. Deliberately no prompt:
# the installer is routinely piped from curl, where an interactive read would either hang or
# silently consume the script itself from stdin.
intended_use_notice() {
  printf "\n%b\n" "${C_B}Intended use${C_0}"
  echo "  Securius is designed to run on your local network, behind your router - not"
  echo "  exposed directly to the public internet."
  echo "  Exposing the device or its management interface to the internet is outside"
  echo "  its intended use."
  echo "  Full terms: https://securius.net/terms"
  echo
}

main() {
  printf "%b\n\n" "${C_B}Securius Suite installer${C_0}"
  intended_use_notice
  require_home # before anything else: nothing may be asked or taken on the network of a provider
  detect_host_type
  require_cable
  ensure_docker
  detect_lan
  resolve_hub_ip
  create_lan_network # first: when it cannot be made, nothing else was created
  GIVEN="$GIVEN $HUB_IP"
  create_suite_network
  put_back
  ensure_volumes
  start_hub
  configure_mdns_ownership
  if [ "$HUB_EXISTED" = "true" ]; then hub_stays_up || hub_failed; fi
  start_updater
  summary
}

main "$@"
