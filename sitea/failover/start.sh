#!/bin/sh
# Container entry point. HAProxy runs in master-worker mode so site-mode.sh can reload it
# without restarting Keepalived (a restart would move the shared address to the other PC).
set -e
haproxy -W -f /cfg/haproxy.cfg -p /run/haproxy.pid &
mkdir -p /etc/keepalived
install -m 600 /cfg/keepalived.conf /etc/keepalived/keepalived.conf
exec keepalived -n -l
