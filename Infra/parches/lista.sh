#!/usr/bin/env bash
# Solo simulación (no instala nada): la lista de parches de SEGURIDAD que se pueden instalar sin tocar kernel, Docker, red, arranque ni systemd.
set -u
apt-get update -qq 2>&1 | tail -2
EXCL='^(linux-|docker|containerd|runc|grub|shim|cloud-init|netplan|libnetplan|snapd|lxd|lxcfs|apparmor|iptables|libip4tc|libip6tc|libxtables|ufw|nftables|systemd|libsystemd|libudev|udev|dbus|libdbus|libnss-systemd|libpam-systemd|initramfs|multipath|open-vm|qemu|ubuntu-advantage|ubuntu-pro|netfilter|conntrack|bridge-utils|resolvconf|isc-dhcp|dhcpcd|libseccomp|networkd-dispatcher|klibc|libklibc|busybox-initramfs|amd64-microcode|intel-microcode|ntfs-3g|libntfs|cryptsetup|mdadm|open-iscsi|finalrd|overlayroot|friendly-recovery|plymouth|libplymouth|fwupd|bolt|gh$)'
LISTA=/root/parches-lista-candidata.txt
apt-get -s upgrade 2>/dev/null | grep '^Inst ' | grep 'focal-security' | awk '{print $2}' | grep -v -E "$EXCL" | sort -u > "$LISTA"
echo "== $(hostname) · parches de seguridad candidatos: $(wc -l < "$LISTA") (de $(apt-get -s upgrade 2>/dev/null | grep '^Inst ' | grep -c 'focal-security') de seguridad pendientes)"
echo "-- excluidos por tocar kernel, Docker, red, arranque o systemd: $(apt-get -s upgrade 2>/dev/null | grep '^Inst ' | grep 'focal-security' | awk '{print $2}' | grep -E "$EXCL" | tr '\n' ' ')"
echo "-- simulación de instalarlos con --only-upgrade:"
apt-get -s install --only-upgrade $(cat "$LISTA") > /tmp/.sim_lista.txt 2>&1
echo "   Inst (se instalan/actualizan): $(grep -c '^Inst ' /tmp/.sim_lista.txt) · Remv (se QUITAN): $(grep -c '^Remv ' /tmp/.sim_lista.txt) · errores: $(grep -c -E '^E:' /tmp/.sim_lista.txt)"
grep -E '^(E:|Remv )' /tmp/.sim_lista.txt | head -10 | sed 's/^/   /'
echo "   paquetes que entran y NO estaban en la lista (dependencias nuevas): $(grep '^Inst ' /tmp/.sim_lista.txt | awk '{print $2}' | sort -u | comm -13 "$LISTA" - | tr '\n' ' ')"
grep -E 'Need to get|After this operation' /tmp/.sim_lista.txt | sed 's/^/   /'
echo "-- los más delicados de la lista: $(grep -E '^(libc6|libc-bin|libssl1.1|openssl|openssh-server|openssh-client|sudo|libpam0g|libpam-modules|bash|python3.8|rsyslog|apt|dpkg|login|passwd|util-linux|mount|policykit-1|libgnutls30|curl|libcurl4|git|tar|perl|rsync)$' "$LISTA" | tr '\n' ' ')"
echo "-- el resto: $(grep -v -E '^(libc6|libc-bin|libssl1.1|openssl|openssh-server|openssh-client|sudo|libpam0g|libpam-modules|bash|python3.8|rsyslog|apt|dpkg|login|passwd|util-linux|mount|policykit-1|libgnutls30|curl|libcurl4|git|tar|perl|rsync)$' "$LISTA" | wc -l) paquetes"
rm -f /tmp/.sim_lista.txt
