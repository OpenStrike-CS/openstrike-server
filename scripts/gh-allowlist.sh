#!/bin/sh
# Restores the GitHub Actions CIDR allowlist (source: api.github.com/meta
# "actions", IPv4, aggregated) and keeps one INPUT rule accepting SSH from
# it, ahead of ufw's default drop. The edge firewall cannot hold the list
# (50-rule limit), so this host is the filter. Refresh the conf when CI
# fails to reach this droplet, or let deploy-droplet.sh do it per deploy.
ipset restore -exist -f /etc/ipset-ghactions.conf
iptables -C INPUT -p tcp --dport 22 -m set --match-set ghactions src -j ACCEPT 2>/dev/null \
  || iptables -I INPUT 1 -p tcp --dport 22 -m set --match-set ghactions src -j ACCEPT
