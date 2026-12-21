#!/bin/sh
# coleta.sh — roda DENTRO do roteador (via `ssh ... sh -s < coleta.sh`) e imprime o retrato do
# estado em secoes "=== nome". A pipeline tira um retrato antes e outro depois do sysupgrade e
# compara secao por secao: o que existia antes e sumiu depois e falha.

sec() { echo "=== $1"; }

sec versao;   . /etc/openwrt_release; echo "$DISTRIB_RELEASE $DISTRIB_REVISION"
sec board;    cat /tmp/sysinfo/board_name
sec world;    sort /etc/apk/world
sec rcd;      ls /etc/rc.d/ | sed -E 's/^[SK][0-9]+//' | sort -u
sec initd;    ls /etc/init.d/ | sort
sec links;    ip -br link | awk '$2 ~ /UP|UNKNOWN/ {sub(/@.*/, "", $1); print $1}' | sort -u
sec rotas;    ip -4 route show table all | grep -vE ' table local|^local |^broadcast ' \
                | sed -E 's/ (proto (static|kernel|boot)|scope link|linkdown|onlink)//g; s/ +$//' \
                | sed -E '/pppoe/ s/[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+/<ppp>/g' | sort -u   # IP do PPPoE muda a cada conexao
# porta de escuta do WG sem ListenPort fixo e sorteada a cada boot: vira o nome da interface
WGSED=$(wg show all listen-port 2>/dev/null | awk '{printf "s/:%s$/:wg-%s/;", $2, $1}')
sec portas;   netstat -lntu 2>/dev/null | awk 'NR>2 {print $1, $4}' | sed -E 's/tcp6?/tcp/; s/udp6?/udp/' \
                | sed -E "${WGSED:-p;d}" \
                | awk '{i = match($2, /:[^:]+$/); a = substr($2, 1, i - 1)      # IP publico/IPv6 da operadora muda
                        if (a ~ /^fe80:/) a = "<link-local>"       # o do pppoe e aleatorio por sessao
                        else if (a !~ /^(0\.0\.0\.0|127\.|192\.168\.|10\.|::1?$|fd)/) a = "<dyn>"
                        pt = substr($2, i)
                        if ($1 == "udp" && substr(pt, 2) + 0 >= 32768) pt = ":<efemera>"   # umdns sorteia a porta a cada boot
                        print $1, a pt}' | sort -u
sec wg;       for i in $(wg show interfaces 2>/dev/null); do wg show "$i" peers | sed "s#^#$i #"; done | sort
sec crontab;  sort /etc/crontabs/root 2>/dev/null
sec sysctl;   cat /etc/sysctl.d/*.conf 2>/dev/null | grep -v '^#' | grep . | sort
sec hashes;   sysupgrade -l 2>/dev/null | while read -r f; do [ -f "$f" ] && sha256sum "$f"; done | sort -k2
sec uci;      uci export 2>/dev/null
