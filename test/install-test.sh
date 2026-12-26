#!/usr/bin/env bash
# Tests for install.sh. They remove every container, network and volume of the Docker engine they
# run on: use a throwaway one (docker:dind), never a real device.
#   THROWAWAY_ENGINE=yes bash install-test.sh ./install.sh [case...]
# LAN and GW: the network of that engine. The device itself is at $HOST.
# A bridge that sends broadcasts back to where they came from (Docker Desktop: "hairpin") is not a home network: an
# address Hub gave up then looks used, and no_address* get .98. Turn it off: bridge link set dev <port> hairpin off.
# The cases of a new router need a second one on the same cable: ROUTER2=<its address>/<prefix>.
set -uo pipefail
[ "${THROWAWAY_ENGINE:-}" = "yes" ] || { echo "Set THROWAWAY_ENGINE=yes on a throwaway Docker engine."; exit 2; }

SCRIPT="$(readlink -f "$1")"; shift
IF="$(ip route | awk '/^default/{print $5; exit}')"
GW="$(ip route | awk '/^default/{print $3; exit}')"
HOST="$(ip -4 addr show "$IF" | awk '/inet /{print $2; exit}')"; PREFIX="${HOST#*/}"; HOST="${HOST%/*}"
LAN="$(ip route | awk -v i="$IF" '$0 ~ "dev " i && $1 ~ "/" {print $1; exit}')"
B="${HOST%.*}"
TMP="$(mktemp -d)"
NOT_STARTED="Hub is installed but could not start. The reason is in the line above. Fix it, then run this command again."
NO_REASON="Hub is installed but could not start, and it gave no reason. Run this command again. If it still does not start, contact Securius support."
CANNOT_SHARE="Another Docker network already uses your home network, and Hub cannot share it. Hub was not installed."
CHANGED="Your router or network card has changed. Hub's home network is set up again. Your data stays."
NEW_DNS="If your router uses Pi-hole as its DNS server, enter this address there."
WIFI="This device is connected only over Wi-Fi. Hub needs a network cable. Connect the device to your router with a cable, then run this command again."
FAILED=0

reset() {
  local x
  x="$(docker ps -aq)"; [ -z "$x" ] || docker rm -f $x >/dev/null
  docker network prune -f >/dev/null; docker volume prune -af >/dev/null
  rm -rf "$TMP/bin" # the pretend commands of the case before
  ip neigh flush dev "$IF" 2>/dev/null || true # a device seen by the case before looks like a used address
}
run() { bash "${1:-$SCRIPT}" >"$TMP/out" 2>&1; RC=$?; }
bad() { echo "    $*"; BAD=1; }
is() { [ "$2" = "$3" ] || bad "$1: got '$2', expected '$3'"; }
says() { grep -qF -- "$1" "$TMP/out" || bad "not printed: $1"; }
silent() { ! grep -qF -- "$1" "$TMP/out" || bad "printed: $1"; }
hub() { docker inspect securius-hub -f "$1" 2>/dev/null; }
hub_ip() { hub "{{with index .NetworkSettings.Networks \"${1:-securius-lan}\"}}{{.IPAddress}}{{end}}"; }
all_there() { docker ps -a --format '{{.Names}} {{.State}}' | sort; docker network ls -q --no-trunc | sort; docker volume ls -q | sort; }
macvlan() { docker network create -d macvlan -o parent="$IF" "$@" >/dev/null; }
user_box() { docker run -d --name "$@" alpine:3 sleep 9999 >/dev/null; }
finished() { is "exit code" "$RC" 0; silent "$NO_REASON"; says "Securius Hub is up."; is "Hub runs" "$(hub '{{.State.Running}}')" true; }
line_above() { grep -FB1 -- "$NOT_STARTED" "$TMP/out" | head -n1; }

t_fresh() { # 7: also on a network larger than /24
  run; finished; is address "$(hub_ip)" "$B.99"
  if [ "$PREFIX" -le 24 ]; then silent "Subnet prefix"; silent "claim window"; fi
  is subnet "$(docker network inspect securius-lan -f '{{(index .IPAM.Config 0).Subnet}}')" "$LAN"
}
t_stopped() { # 9
  run; local id ip; id="$(hub '{{.Id}}')"; ip="$(hub_ip)"
  docker exec securius-hub sh -c 'echo keep > /data/mine'; docker stop securius-hub >/dev/null
  run; finished; is "same Hub" "$(hub '{{.Id}}')" "$id"; is address "$(hub_ip)" "$ip"
  is data "$(docker exec securius-hub cat /data/mine)" keep; says "http://$ip:48080"
}
t_running() { run; silent "has changed"; silent "new address"; local id ip; id="$(hub '{{.Id}}')"; ip="$(hub_ip)"; run; finished; is "same Hub" "$(hub '{{.Id}}')" "$id"; is address "$(hub_ip)" "$ip"; }
t_no_address() { # 9: the first install was cut before Hub got its address
  run; local id; id="$(hub '{{.Id}}')"; docker network disconnect securius-lan securius-hub; docker network rm securius-lan >/dev/null
  run; finished; is "same Hub" "$(hub '{{.Id}}')" "$id"; is address "$(hub_ip)" "$B.99"
}
t_no_address_stopped() { run; docker network disconnect securius-lan securius-hub; docker stop securius-hub >/dev/null; run; finished; is address "$(hub_ip)" "$B.99"; }
t_networks_gone() { # 9: "docker network prune" while Hub was stopped
  run; local id ip; id="$(hub '{{.Id}}')"; ip="$(hub_ip)"
  docker stop securius-hub securius-hub-updater >/dev/null; docker network prune -f >/dev/null
  run; finished; is "same Hub" "$(hub '{{.Id}}')" "$id"; is address "$(hub_ip)" "$ip"
}
t_address_taken() { # 9: Docker's own error
  run; local ip; ip="$(hub_ip)"; docker stop securius-hub >/dev/null; user_box taker --network securius-lan --ip "$ip"
  run; [ "$RC" != 0 ] || bad "exit code 0"; says "$NOT_STARTED"; silent "Hub is up"; silent "$NO_REASON"
  case "$(line_above)" in *"Address already in use"*) ;; *) bad "line above: $(line_above)" ;; esac
}
crashing() { docker network create securius-suite >/dev/null; docker create --restart unless-stopped --name securius-hub --network securius-suite alpine:3 sh -c "$1" >/dev/null; }
t_crash() { # 9: Hub's own last error
  crashing 'echo "[hub] something failed, not important"; echo "Error: EACCES: permission denied, open /data/x" >&2; echo "    at Object.open (node:fs:1:1)" >&2; echo; echo "Node.js v24.0.0" >&2; exit 1'
  run; [ "$RC" != 0 ] || bad "exit code 0"; says "$NOT_STARTED"; silent "Hub is up"
  silent "$NO_REASON"
  is "line above" "$(line_above)" "Error: EACCES: permission denied, open /data/x"
}
t_crash_no_cause() { crashing 'echo starting; exit 1'; run; [ "$RC" != 0 ] || bad "exit code 0"; silent "$NOT_STARTED"; silent "Hub is up"; is "last line" "$(tail -n1 "$TMP/out")" "ERROR: $NO_REASON"; }

t_shared() { # 10 (a)
  macvlan --subnet "$LAN" --gateway "$GW" --aux-address shim="$B.97" mine
  user_box fixed --network mine --ip "$B.99"; user_box off --network mine --ip "$B.98"; docker stop -t0 off >/dev/null
  user_box auto --network mine
  local before; before="$(docker network inspect mine -f '{{.Id}} {{json .IPAM}} {{json .Options}} {{json .Labels}}')"
  run; finished; says "Using your existing network 'mine'."; is address "$(hub_ip mine)" "$B.96"
  ! docker network inspect securius-lan >/dev/null 2>&1 || bad "securius-lan was created"
  is "their network" "$(docker network inspect mine -f '{{.Id}} {{json .IPAM}} {{json .Options}} {{json .Labels}}')" "$before"
  docker start off >/dev/null || bad "their container no longer starts"
  docker stop securius-hub >/dev/null; run; finished; is "address, second run" "$(hub_ip mine)" "$B.96"
}
t_shared_name() { # a name after "securius-suite": Hub must still go out over the home network
  macvlan --subnet "$LAN" --gateway "$GW" vlan; run; finished
  case "$(docker exec securius-hub ip route show default)" in *"$GW"*) ;; *) bad "$(docker exec securius-hub ip route show default)" ;; esac
}
refused() { local before; before="$(all_there)"; run; [ "$RC" != 0 ] || bad "$1: exit code 0"; says "$CANNOT_SHARE"; is "$1: nothing changed" "$(all_there)" "$before"; }
t_not_shareable() { # 10 (b)
  macvlan --subnet "$B.128/25" part;                                               refused "part of it"; docker network rm part >/dev/null
  macvlan --subnet "$LAN" --gateway "$B.250" gw;                                   refused "other gateway"; docker network rm gw >/dev/null
  macvlan --subnet "$LAN" --gateway "$GW" -o macvlan_mode=private alone;            refused "private mode"; docker network rm alone >/dev/null
  macvlan --subnet "$LAN" --gateway "$GW" --internal inside;                        refused "internal"; docker network rm inside >/dev/null
  docker network create -d ipvlan -o parent="$IF" --subnet "$LAN" --gateway "$GW" ipv >/dev/null; refused ipvlan
}
# 14. No Wi-Fi here: the script reads a copy of /sys/class/net where the interface is a wireless one.
wifi_script() {
  rm -rf "$TMP/net"; mkdir -p "$TMP/net/$IF/wireless" "$TMP/net/$IF/device" "$TMP/bin"
  sed "s#/sys/class/net#$TMP/net#" "$SCRIPT" > "$TMP/wifi.sh"
}
t_wifi() {
  wifi_script; local before; before="$(all_there)"; run "$TMP/wifi.sh"
  [ "$RC" != 0 ] || bad "exit code 0"; says "$WIFI"; silent "Checking Docker"; is "nothing created" "$(all_there)" "$before"
}
t_wifi_and_cable() { # Wi-Fi is the first route, the cable the second one
  wifi_script; mkdir -p "$TMP/net/wlan9/wireless"; rm -r "$TMP/net/$IF/wireless"
  printf '#!/bin/sh\n[ "$*" = route ] && echo "default via %s dev wlan9 metric 50"\nexec /sbin/ip "$@"\n' "$GW" > "$TMP/bin/ip"; chmod +x "$TMP/bin/ip"
  PATH="$TMP/bin:$PATH" run "$TMP/wifi.sh"; finished; is parent "$(docker network inspect securius-lan -f '{{.Options.parent}}')" "$IF"
}

# N6-1. A new router with other addresses, or the network card under another name.
home() { ip addr flush dev "$IF"; ip addr add "$1" dev "$IF"; ip link set "$IF" up; ip route replace default via "$2" dev "$IF"; }
new_router() { home "${ROUTER2%.*}.2/${ROUTER2#*/}" "${ROUTER2%/*}"; }
old_router() { home "$HOST/$PREFIX" "$GW"; }
engine_restart() { # $1: what happens while Docker is off
  kill "$(cat /var/run/docker.pid)"; while [ -e /var/run/docker.pid ]; do sleep 0.2; done
  "$@"; (dockerd >/tmp/dockerd.log 2>&1 &); until docker info >/dev/null 2>&1; do sleep 0.3; done
}
rename_card() { ip link set "$IF" down; ip link set "$IF" name "$1"; IF="$1"; ip link set "$1" up; ip addr show "$1" | grep -q 'inet ' || ip addr add "$HOST/$PREFIX" dev "$1"; ip route replace default via "$GW" dev "$1"; }
pihole() { # as Hub makes it, with a list of the user's in its volume
  docker run -d --name securius-pihole --label securius.managed=pihole --restart unless-stopped --network securius-lan --ip "$1" -v securius-pihole-etc:/etc/pihole alpine:3 sleep 99999 >/dev/null
  docker network connect securius-suite securius-pihole; docker exec securius-pihole sh -c 'echo lists > /etc/pihole/mine'
}
box_ip() { docker inspect "$1" -f '{{with index .NetworkSettings.Networks "securius-lan"}}{{.IPAddress}}{{end}}'; }
kept() { # the same containers, running, with their data
  is "same Hub" "$(hub '{{.Id}}')" "$1"; is "same Pi-hole" "$(docker inspect securius-pihole -f '{{.Id}} {{.State.Running}}')" "$2 true"
  is "Hub's data" "$(docker exec securius-hub cat /data/mine)" keep; is "Pi-hole's data" "$(docker exec securius-pihole cat /etc/pihole/mine)" lists
}
t_new_router() {
  [ -n "${ROUTER2:-}" ] || { echo "     skipped, no ROUTER2"; return; }
  local b2="${ROUTER2%.*}" h p
  run; h="$(hub '{{.Id}}')"; docker exec securius-hub sh -c 'echo keep > /data/mine'; pihole "$B.97"; p="$(docker inspect securius-pihole -f '{{.Id}}')"
  user_box theirs --network securius-lan --ip "$B.60"
  for state in running stopped; do
    if [ "$state" = stopped ]; then old_router; run; finished; is "back at the old router" "$(hub_ip) $(box_ip securius-pihole)" "$B.99 $B.97"; docker stop -t1 securius-hub >/dev/null; fi
    new_router; run; finished; kept "$h" "$p"
    says "$CHANGED"; says "Pi-hole's new address is $b2.97. $NEW_DNS"; is "the last line" "$(grep . "$TMP/out" | tail -n1 | grep -c "Pi-hole's new address")" 1
    is "$state: address" "$(hub_ip)" "$b2.99"; is "Pi-hole's address" "$(box_ip securius-pihole)" "$b2.97"; is "a device at home opens Hub" "$(docker run --rm --network securius-lan alpine:3 wget -qO- -T5 "http://$b2.99:48080/api/health" | head -c 1)" "{"; is "their container" "$(box_ip theirs)" "$b2.60"
    is network "$(docker network inspect securius-lan -f '{{range .IPAM.Config}}{{.Subnet}} {{.Gateway}}{{end}}')" "$b2.0/24 ${ROUTER2%/*}"; says "http://$b2.99:48080"
    local id; id="$(docker network inspect securius-lan -f '{{.Id}}')"; run; finished; is "nothing to do the second time" "$(docker network inspect securius-lan -f '{{.Id}}') $(hub_ip)" "$id $b2.99"; silent "has changed"; silent "new address"
  done
  old_router
}
t_new_router_cut() { # cut off when the old network was already gone
  [ -n "${ROUTER2:-}" ] || { echo "     skipped, no ROUTER2"; return; }
  local b2="${ROUTER2%.*}" h p
  run; h="$(hub '{{.Id}}')"; docker exec securius-hub sh -c 'echo keep > /data/mine'; pihole "$B.97"; p="$(docker inspect securius-pihole -f '{{.Id}}')"
  new_router; docker network disconnect -f securius-lan securius-hub; docker network disconnect -f securius-lan securius-pihole; docker network rm securius-lan >/dev/null
  run; finished; kept "$h" "$p"; is address "$(hub_ip)" "$b2.99"; case "$(box_ip securius-pihole)" in "$b2".[5-9][0-9]) ;; *) bad "Pi-hole at '$(box_ip securius-pihole)'" ;; esac
  says "Pi-hole's new address is $(box_ip securius-pihole). $NEW_DNS"
  old_router
}
t_card_renamed_cut() { # cut off when the old network was already gone: Shield still knows Pi-hole's address, the router has it as DNS
  local h p was="$IF"
  run; h="$(hub '{{.Id}}')"; docker exec securius-hub sh -c 'echo keep > /data/mine'; pihole "$B.71"; p="$(docker inspect securius-pihole -f '{{.Id}}')"
  docker run -d --name securius-shield -e "PIHOLE_IP=$B.71" alpine:3 sleep 9999 >/dev/null
  engine_restart rename_card end0
  docker network disconnect -f securius-lan securius-hub; docker network disconnect -f securius-lan securius-pihole; docker network rm securius-lan >/dev/null
  run; finished; kept "$h" "$p"; is "Pi-hole's address" "$(box_ip securius-pihole)" "$B.71"; silent "new address"
  engine_restart rename_card "$was"
}
t_new_router_shared() { # Hub is on the user's own network, which is as old: it stays theirs, nothing is changed, and they hear what to do
  [ -n "${ROUTER2:-}" ] || { echo "     skipped, no ROUTER2"; return; }
  macvlan --subnet "$LAN" --gateway "$GW" mine; user_box theirs --network mine --ip "$B.60"; run; finished
  local all b2="${ROUTER2%.*}" h; h="$(hub '{{.Id}}')"; docker exec securius-hub sh -c 'echo keep > /data/mine'; all="$(all_there)"
  local before; before="$(docker network inspect mine -f '{{.Id}}') $(docker inspect theirs -f '{{json .NetworkSettings.Networks.mine.IPAMConfig}}')"
  new_router; run; [ "$RC" != 0 ] || bad "exit code 0"; silent "Hub is up"
  is "last line" "$(tail -n1 "$TMP/out")" "ERROR: Hub uses your own Docker network 'mine', and that network no longer matches your home network. Create it again with the new addresses, then run this command again."; silent "Hub was not installed"; silent "$CHANGED"
  is "their network" "$(docker network inspect mine -f '{{.Id}}') $(docker inspect theirs -f '{{json .NetworkSettings.Networks.mine.IPAMConfig}}')" "$before"; is "nothing changed" "$(all_there)" "$all"
  # They do it: with the containers stopped, then with Hub taken off the network
  local how; for how in stopped off; do
    if [ "$how" = off ]; then old_router; run; [ "$RC" != 0 ] || bad "back: exit code 0 at $(hub_ip mine)"; docker network disconnect -f mine securius-hub; fi
    docker rm -f theirs >/dev/null 2>&1; docker stop -t1 securius-hub >/dev/null; docker network rm mine >/dev/null
    if [ "$how" = stopped ]; then macvlan --subnet "$b2.0/24" --gateway "${ROUTER2%/*}" mine; run; finished; is "$how: address" "$(hub_ip mine)" "$b2.99"
    else macvlan --subnet "$LAN" --gateway "$GW" mine; run; finished; is "$how: address" "$(hub_ip mine)" "$B.99"; fi
    is "$how: same Hub" "$(hub '{{.Id}}') $(docker exec securius-hub cat /data/mine)" "$h keep"
  done
}
t_card_renamed() {
  local h p was="$IF"
  run; h="$(hub '{{.Id}}')"; docker exec securius-hub sh -c 'echo keep > /data/mine'; pihole "$B.97"; p="$(docker inspect securius-pihole -f '{{.Id}}')"
  engine_restart rename_card end0
  run; finished; kept "$h" "$p"; says "$CHANGED"; silent "new address"; is addresses "$(hub_ip) $(box_ip securius-pihole)" "$B.99 $B.97"
  is parent "$(docker network inspect securius-lan -f '{{.Options.parent}}')" end0
  engine_restart rename_card "$was"; run; finished; kept "$h" "$p"; is "addresses, back" "$(hub_ip) $(box_ip securius-pihole)" "$B.99 $B.97"
}
# N6-5. No QNAP here: a macvlan network that the script is told is a qnet one.
t_qnap_stopped() {
  macvlan --subnet "$LAN" --gateway "$GW" theirs; user_box off --network theirs --ip "$B.99"; docker stop -t0 off >/dev/null
  mkdir -p "$TMP/bin"
  printf '#!/bin/bash\nif [[ "$*" == *"--filter driver=qnet"* ]]; then a=("${@/driver=qnet/driver=macvlan}"); exec /usr/local/bin/docker "${a[@]}"; fi\n/usr/local/bin/docker "$@" | sed "s/^macvlan$/qnet/"; exit "${PIPESTATUS[0]}"\n' > "$TMP/bin/docker"; chmod +x "$TMP/bin/docker"
  sed 's/^detect_host_type() {/&\n  HOST_TYPE=qnap; return 0/' "$SCRIPT" > "$TMP/qnap.sh"
  PATH="$TMP/bin:$PATH" run "$TMP/qnap.sh"; finished; says "Reusing existing qnet network 'theirs'"
  is address "$(hub_ip theirs)" "$B.98"; docker start off >/dev/null 2>&1; is "their container starts" "$(docker inspect off -f '{{.State.Running}}')" true
}

[ $# -gt 0 ] || set -- $(declare -F | awk '$3 ~ /^t_/{print substr($3, 3)}')
for t in "$@"; do
  reset; BAD=0; "t_$t"
  if [ "$BAD" = 0 ]; then echo "ok   $t"; else echo "FAIL $t"; FAILED=$((FAILED+1)); sed 's/^/      | /' "$TMP/out" | tail -n "${TAIL:-4}"; fi
done
reset; rm -rf "$TMP"
echo "$FAILED failed"; [ "$FAILED" = 0 ]
