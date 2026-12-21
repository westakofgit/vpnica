#!/bin/sh
set -eu

mkdir -p /run/amneziawg /run/wireguard
amneziawg-go -f awg0 &
pid=$!
trap 'kill "$pid" 2>/dev/null || true' INT TERM

attempt=0
while [ ! -S /run/amneziawg/awg0.sock ]; do
  attempt=$((attempt + 1))
  [ "$attempt" -le 50 ] || exit 1
  sleep 0.1
done

awg setconf awg0 /etc/awg/awg0.conf
ip addr add 10.77.35.1/24 dev awg0
ip link set dev awg0 mtu 1300 up
iptables -t nat -A POSTROUTING -o eth0 -s 10.77.35.0/24 -j MASQUERADE
wait "$pid"
