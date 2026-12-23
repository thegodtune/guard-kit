#!/bin/bash
# A company's OpenVPN server for the company-vpn VM test, run in a container
# on the test host (tools/vm-test.sh starts it; the VM reaches it at 10.0.2.2):
#   udp/1194 (10.8.0.0/24) and tcp/1194 (10.9.0.0/24), the same certificates.
# A full tunnel (redirect-gateway: all the machine's traffic leaves through
# the company, NATed here). It pushes its own DNS (10.8.0.1), which answers
# intranet.corp.test with 10.8.0.1 and every other name with 203.0.113.7: a
# machine whose DNS leaks to it gets that address, not a filtered answer.
# Also VPNs nobody named, which egress-guard must stop by the shape of their
# packets, whatever the port: OpenVPN on tcp/443 and udp/443, and WireGuard
# on udp/8443 (keys in /srv/wg-*).
# Inside its tunnel it hijacks plain DNS (port 53, to any address) to its
# own: only DNS over TLS to Families gets real answers through it.
# Writes the client's certificates to /srv/client.inline and says "ready".
set -euo pipefail
export DEBIAN_FRONTEND=noninteractive
apt-get update -qq && apt-get install -y -qq openvpn dnsmasq openssl iproute2 iptables wireguard-tools >/dev/null
cd /srv
openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes -days 2 -subj /CN=test-ca \
  -keyout ca.key -out ca.crt 2>/dev/null
for n in server client; do
  openssl req -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes -subj "/CN=$n" -keyout $n.key -out $n.csr 2>/dev/null
  [ $n = server ] && eku=serverAuth || eku=clientAuth
  printf 'extendedKeyUsage=%s\nkeyUsage=digitalSignature,keyAgreement\n' $eku > $n.ext
  openssl x509 -req -in $n.csr -CA ca.crt -CAkey ca.key -CAcreateserial -days 2 -extfile $n.ext -out $n.crt 2>/dev/null
done
common=(--daemon --topology subnet --ca ca.crt --cert server.crt --key server.key --dh none --keepalive 10 60
        --push "redirect-gateway def1" --push "dhcp-option DNS 10.8.0.1" --push "dhcp-option DOMAIN corp.test")
openvpn "${common[@]}" --dev tun0 --proto udp4 --port 1194 --server 10.8.0.0 255.255.255.0 --log /srv/udp.log
openvpn "${common[@]}" --dev tun1 --proto tcp4-server --port 1194 --server 10.9.0.0 255.255.255.0 --log /srv/tcp.log
openvpn "${common[@]}" --dev tun2 --proto udp4 --port 443 --server 10.10.0.0 255.255.255.0 --log /srv/udp443.log
openvpn "${common[@]}" --dev tun3 --proto tcp4-server --port 443 --server 10.11.0.0 255.255.255.0 --log /srv/tcp443.log
iptables -t nat -A POSTROUTING -s 10.8.0.0/14 ! -d 10.8.0.0/14 -j MASQUERADE
iptables -t nat -A PREROUTING -i tun+ -p udp --dport 53 -j DNAT --to-destination 10.8.0.1
iptables -t nat -A PREROUTING -i tun+ -p tcp --dport 53 -j DNAT --to-destination 10.8.0.1
wg genkey | tee wg-server.key | wg pubkey > wg-server.pub
wg genkey | tee wg-client.key | wg pubkey > wg-client.pub
ip link add wg0 type wireguard
wg set wg0 listen-port 8443 private-key wg-server.key peer "$(cat wg-client.pub)" allowed-ips 10.12.0.2/32
ip addr add 10.12.0.1/24 dev wg0 && ip link set wg0 up
for i in $(seq 1 20); do ip -4 addr show tun0 2>/dev/null | grep -q 10.8.0.1 && break; sleep 1; done
dnsmasq --no-resolv --no-hosts --bind-dynamic --listen-address=10.8.0.1 \
  --address=/intranet.corp.test/10.8.0.1 --address=/#/203.0.113.7 --log-queries --log-facility=/srv/dns.log
{ echo "<ca>"; cat ca.crt; echo "</ca>"; echo "<cert>"; cat client.crt; echo "</cert>"; echo "<key>"; cat client.key; echo "</key>"; } > client.inline
chmod -R a+rwX /srv
echo ready > /srv/ready
exec tail -f /srv/udp.log /srv/tcp.log /srv/udp443.log /srv/tcp443.log
