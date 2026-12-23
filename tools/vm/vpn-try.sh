#!/bin/bash
# Run as root on the machine under test: does a VPN connection to the test
# server (tools/vm/openvpn-server.sh) come up? Exit 0 if it does.
#   vpn-try.sh ovpn udp|tcp HOST PORT    OpenVPN (client config from DIR/client.inline)
#   vpn-try.sh wg HOST PORT [SRCPORT]    WireGuard (keys in DIR), from SRCPORT if given
# DIR: where the server's client files were copied (default /tmp/vpn).
set -u
DIR=${DIR:-/tmp/vpn}
# A missing client or file is a broken test (3), never "blocked" (1).
case $1 in ovpn) need=(openvpn "$DIR/client.inline") ;; wg) need=(wg "$DIR/wg-client.key" "$DIR/wg-server.pub") ;; *) exit 2 ;; esac
command -v "${need[0]}" >/dev/null || exit 3
for f in "${need[@]:1}"; do [ -r "$f" ] || exit 3; done
case $1 in
  ovpn)
    proto=$2; [ "$proto" = tcp ] && proto=tcp-client
    cfg=$(mktemp); log=$(mktemp)
    { printf 'client\ndev tun\nproto %s\nremote %s %s\nnobind\nremote-cert-tls server\nroute-nopull\nconnect-retry-max 1\nverb 3\n' "$proto" "$3" "$4"
      cat "$DIR/client.inline"; } > "$cfg"
    # Under SELinux, a copy of the client (unlabeled) runs unconfined: the
    # test's own files in /tmp would otherwise be denied to it.
    bin=openvpn
    if command -v getenforce >/dev/null && [ "$(getenforce)" = Enforcing ]; then
      cp "$(command -v openvpn)" "$DIR/openvpn-bin"; bin="$DIR/openvpn-bin"
    fi
    "$bin" --config "$cfg" > "$log" 2>&1 & pid=$!
    for _ in $(seq 1 25); do grep -q "Initialization Sequence Completed" "$log" && break; sleep 1; done
    kill $pid 2>/dev/null; wait $pid 2>/dev/null
    grep -q "Initialization Sequence Completed" "$log"; rc=$?
    rm -f "$cfg" "$log"; exit $rc ;;
  wg)
    ip link del wgt 2>/dev/null
    ip link add wgt type wireguard || exit 2
    wg set wgt private-key "$DIR/wg-client.key" ${4:+listen-port $4} \
      peer "$(cat "$DIR/wg-server.pub")" endpoint "$2:$3" allowed-ips 10.12.0.1/32 persistent-keepalive 1
    ip addr add 10.12.0.2/24 dev wgt; ip link set wgt up
    # Connected = a completed handshake (either side may start it); traffic
    # starts one, and ping isn't on every image, so send a few packets by hand.
    ok=1; for _ in $(seq 1 25); do
      echo x > /dev/udp/10.12.0.1/9 2>/dev/null
      [ "$(wg show wgt latest-handshakes | awk '{print $2}')" != 0 ] && { ok=0; break; }
      sleep 1
    done
    ip link del wgt; exit $ok ;;
esac
exit 2
