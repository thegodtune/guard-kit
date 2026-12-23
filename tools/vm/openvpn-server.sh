#!/bin/bash
# A company's OpenVPN server for the company-vpn VM test, run in a container
# on the test host (tools/vm-test.sh starts it; the VM reaches it at 10.0.2.2):
#   udp/1194 (10.8.0.0/24) and tcp/1194 (10.9.0.0/24), the same certificates.
# A full tunnel (redirect-gateway: all the machine's traffic leaves through
# the company, NATed here). It pushes its own DNS (10.8.0.1), which answers
# intranet.corp.test with 10.8.0.1 and every other name with 203.0.113.7: a
# machine whose DNS leaks to it gets that address, not a filtered answer.
# Writes the client's certificates to /srv/client.inline and says "ready".
set -euo pipefail
export DEBIAN_FRONTEND=noninteractive
apt-get update -qq && apt-get install -y -qq openvpn dnsmasq openssl iproute2 iptables >/dev/null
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
iptables -t nat -A POSTROUTING -s 10.8.0.0/16 ! -d 10.8.0.0/16 -j MASQUERADE
for i in $(seq 1 20); do ip -4 addr show tun0 2>/dev/null | grep -q 10.8.0.1 && break; sleep 1; done
dnsmasq --no-resolv --no-hosts --bind-dynamic --listen-address=10.8.0.1 --except-interface=lo \
  --address=/intranet.corp.test/10.8.0.1 --address=/#/203.0.113.7 --log-queries --log-facility=/srv/dns.log
{ echo "<ca>"; cat ca.crt; echo "</ca>"; echo "<cert>"; cat client.crt; echo "</cert>"; echo "<key>"; cat client.key; echo "</key>"; } > client.inline
chmod -R a+rwX /srv
echo ready > /srv/ready
exec tail -f /srv/udp.log /srv/tcp.log
