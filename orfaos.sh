#!/bin/sh
# orfaos.sh — roda DENTRO do roteador. Lista arquivos que o sysupgrade PERDERIA:
# estão no overlay (criados/alterados depois do flash), não pertencem a nenhum pacote
# (o owut reinstala os pacotes) e não estão cobertos pelo keep-list (sysupgrade -l).
# Saída vazia = nada se perde. Na primeira execução real ele achou 9 scripts feitos à mão
# (failover de WAN, túneis WireGuard extras, watchdogs) que sumiriam no flash.

T=/tmp/.orfaos; mkdir -p $T

sysupgrade -l 2>/dev/null | sort -u > $T/keep
awk '/^F:/ {d = substr($0, 3)} /^R:/ {print "/" d "/" substr($0, 3)}' /lib/apk/db/installed | sort -u > $T/owned
( cd /overlay/upper && find . \( -type f -o -type l \) | sed 's#^\.##' ) | sort -u > $T/upper

# estado de runtime / gerado pelo próprio sistema — some e volta sozinho, não é perda.
# Acrescente aqui arquivos de estado dos SEUS scripts (ex.: '|^/etc/meu-watchdog\.ultimo$').
IGNORAR='^/(run|var|tmp|rom)(/|$)|^/(lib/apk|etc/apk|etc/opkg|usr/lib/opkg)/|^/etc/(rc\.d|modules\.d|uci-defaults)/|^/etc/(board\.json|hotplug(-preinit)?\.json|xattr\.conf|urandom\.seed|passwd-|shadow-|group-)$'

# busybox não tem comm: diferença de conjuntos com awk
awk 'FILENAME == ARGV[1] {k[$0] = 1; next} FILENAME == ARGV[2] {o[$0] = 1; next} !($0 in k) && !($0 in o)' \
    $T/keep $T/owned $T/upper | grep -vE "$IGNORAR"

rm -rf $T
