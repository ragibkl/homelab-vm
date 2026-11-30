#!/bin/sh
# Isolated workspace network on the Coder VM (2026-11-30). Workspaces of the
# owners listed in the template (local.isolated_owners, e.g. izzthedude) run
# on Docker network `coder-isolated` (172.26.0.0/24) instead of the default
# bridge, with public DNS. They get the internet only:
#   - no traffic between containers on that network (icc off), and Docker's
#     own isolation already blocks it to the default bridge (other
#     workspaces, incl. the owner's browser on 9222) and to Coder's network;
#   - FORWARD (DOCKER-USER): anything from the network to private ranges is
#     dropped: vmbr1/vmbr0/pve (10/8), other Docker nets (172.16/12),
#     192.168/16, CGNAT and link-local;
#   - INPUT: new connections from it to this VM (sshd, 7080, ...) dropped.
# Their Coder agent uses the public access URL (via the edge), so nothing
# private is needed. Idempotent; run at boot by coder-isolated-net.service.
set -eu
NET=coder-isolated SUBNET=172.26.0.0/24 BR=br-coder-iso
docker network inspect "$NET" >/dev/null 2>&1 || docker network create "$NET" \
  --driver bridge --subnet "$SUBNET" \
  --opt com.docker.network.bridge.name="$BR" \
  --opt com.docker.network.bridge.enable_icc=false >/dev/null
iptables -N DOCKER-USER 2>/dev/null || true
# Remove our old rules (tagged), then insert at the top.
for chain in DOCKER-USER INPUT; do
  iptables -S "$chain" | grep -- '--comment coder-isolated' | sed 's/^-A/-D/' |
    while read -r rule; do eval "iptables $rule"; done
done
for dst in 169.254.0.0/16 100.64.0.0/10 192.168.0.0/16 172.16.0.0/12 10.0.0.0/8; do
  iptables -I DOCKER-USER 1 -s "$SUBNET" -d "$dst" -m comment --comment coder-isolated -j DROP
done
iptables -I INPUT 1 -i "$BR" -m conntrack --ctstate NEW -m comment --comment coder-isolated -j DROP
echo "coder-isolated: network $NET ($SUBNET) and firewall rules in place"
