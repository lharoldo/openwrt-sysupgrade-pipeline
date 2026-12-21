#!/usr/bin/env bash
# pipeline.sh — atualiza o FIRMWARE INTEIRO de um roteador OpenWrt sem perder configuração nem
# acesso: faz backup, grava a imagem nova (mesmos pacotes, via owut/ASU), completa a configuração
# e confere ANTES × DEPOIS. Um roteador por vez.
#
#   ./pipeline.sh rt-reserva              DRY-RUN: preflight + keep-list + retrato + backup, para antes do flash
#   ./pipeline.sh rt-reserva --apply      faz tudo: ... + firmware + flash + reconcilia + verifica
#   ./pipeline.sh rt-reserva --verificar  refaz SÓ a etapa 8 contra o retrato da última execução
#
# Etapas:
#   1 PREFLIGHT  lock (um por vez), par vivo e com internet, board certo, owut diz "safe to proceed"
#   2 KEEP-LIST  /etc/sysupgrade.conf <- repo; aborta se sobrar arquivo que o flash apagaria
#   3 RETRATO    estado completo ANTES (pacotes, serviços, rotas, portas, WG, cron, UCI, hashes)
#   4 BACKUP     sysupgrade -b -> NAS; confere que o tarball tem todo o keep-list
#   5 FIRMWARE   owut download (imagem ASU com os MESMOS pacotes) + verify            [--apply]
#   6 FLASH      owut install (mantém config) e espera o roteador voltar               [--apply]
#   7 RECONCILIA serviços habilitados/desabilitados e pacotes iguais ao retrato        [--apply]
#   8 VERIFICA   compara ANTES × DEPOIS; o que existia e sumiu = falha                [--apply]
#
# Para o roteador que é o GATEWAY, rodar DESTACADO (systemd-run): a rede pisca durante o flash
# e a sessão SSH de quem disparou cai junto.
set -uo pipefail

DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
[ -r "$DIR/.env" ] && . "$DIR/.env"
NOME="${1:?uso: $0 <nome em routers.conf> [--apply|--verificar]}"
APPLY=false;     [ "${2:-}" = "--apply" ]     && APPLY=true
VERIFICAR=false; [ "${2:-}" = "--verificar" ] && VERIFICAR=true

LINHA=$(grep "^$NOME|" "$DIR/routers.conf" 2>/dev/null) || { echo "roteador '$NOME' não está em routers.conf (copie de routers.conf.example)"; exit 2; }
IFS='|' read -r _ IP PASTA PAR BOARD_ESPERADO <<< "$LINHA"
TS=$(date +%Y%m%d-%H%M)
if $VERIFICAR; then                           # reaproveita a ultima execucao (o retrato ANTES dela)
    PRIV=$(ls -td "${PRIV_DIR:-/root/router-upgrade}"/*-"$NOME" 2>/dev/null | head -1)
    [ -f "$PRIV/antes.txt" ] || { echo "sem execucao anterior de $NOME com retrato"; exit 2; }
    TS=$(basename "$PRIV" | cut -d- -f1-2)
fi
RUN="$DIR/runs/$TS-$NOME"                          # retratos MASCARADOS + relatório
PRIV="${PRIV_DIR:-/root/router-upgrade}/$TS-$NOME"  # fora do git: retratos crus e tarball (têm chaves)
DESTINO="${BACKUP_DIR:-/mnt/nas/backup/routers}"
mkdir -p "$RUN" "$PRIV"; chmod 700 "$PRIV"

. "$DIR/lib/tg-notify.sh"
TG_P=P2   # prioridade padrão das mensagens desta pipeline

exec > >(tee -a "$RUN/pipeline.log") 2>&1

# SSH: chave por padrão; senha (ROUTER_PASS no .env, via sshpass -e) só se não houver chave.
# Chave de host conferida (accept-new: aceita só a 1ª vez, depois exige a mesma). O sysupgrade com
# keep-list preserva /etc/dropbear; se a chave mudar de propósito, apague a linha em $KNOWN_HOSTS.
KNOWN_HOSTS=${KNOWN_HOSTS:-$HOME/.ssh/known_hosts_roteadores}
SSHO=(-o StrictHostKeyChecking=accept-new -o UserKnownHostsFile="$KNOWN_HOSTS" -o ConnectTimeout=10
      -o ServerAliveInterval=10 -o LogLevel=ERROR)
if [ -n "${ROUTER_PASS:-}" ]; then export SSHPASS="$ROUTER_PASS"; SSHCMD=(sshpass -e ssh "${SSHO[@]}" -o PreferredAuthentications=password)
else SSHCMD=(ssh "${SSHO[@]}" -o BatchMode=yes); fi
ssh_r() {  # ssh_r <ip> <comando>  (stdin repassado)
    "${SSHCMD[@]}" "root@$1" "$2"
}
etapa() { echo; echo "━━━ [$(date +%T)] $* ━━━"; }
ok()    { echo "  ✅ $*"; }
aviso() { echo "  ⚠️  $*"; AVISOS+=("$*"); }
falha() {
    echo "  ❌ $*"
    local extra=""
    $FLASHOU && extra=" Restaurar: \`sysupgrade -r\` com $DESTINO/$(basename "$TARBALL")."
    tg_send "❌ [openwrt-sysupgrade] $NOME: $*.${extra}"
    relatorio "❌ FALHOU — $*"
    publica "falhou"
    exit 1
}
publica() {  # PUBLICA=1: o relatório vai para o repo sozinho (sem segredo: UCI mascarada)
    [ "${PUBLICA:-0}" = 1 ] || return 0
    ( cd "$DIR" && git add -f "$RUN" && git commit -qm "openwrt-sysupgrade: $NOME $TS — $1" && git push -q ) >/dev/null 2>&1 \
        || echo "  (relatório não publicado — commitar $RUN à mão)"
}
secao() {  # world compara so o NOME do pacote: kernel/base-files vem com versao presa e mudam no upgrade
    awk -v s="=== $2" '$0 == s {on = 1; next} /^=== / {on = 0} on' "$1" \
        | if [ "$2" = world ]; then sed -E 's/[=<>~].*//'; else cat; fi
}
sumiu() { comm -23 <(secao "$1" "$3" | sort -u) <(secao "$2" "$3" | sort -u); }  # antes - depois
mascara() { sed -E "s/^(\s*option (key|password|private_key|preshared_key|auth_pass|secret|psk)) .*/\1 '***'/"; }
relatorio() {
    {
        echo "# $NOME — sysupgrade $TS"
        echo
        echo "**Resultado:** $1"
        echo
        echo "| | |"; echo "|---|---|"
        echo "| Roteador | $NOME ($IP) |"
        echo "| Versao antes | ${VER_ANTES:-?} |"
        echo "| Versao alvo | ${VER_ALVO:-?} |"
        echo "| Versao depois | ${VER_DEPOIS:-—} |"
        echo "| Modo | $($APPLY && echo apply || echo dry-run) |"
        echo "| Backup | \`$DESTINO/$(basename "${TARBALL:-—}")\` |"
        echo
        [ ${#AVISOS[@]} -gt 0 ] && { echo "## Avisos"; printf -- '- %s\n' "${AVISOS[@]}"; echo; }
        [ -n "${RECONCILIADO:-}" ] && { echo "## Reconciliado apos o flash"; echo "$RECONCILIADO"; echo; }
        echo "Log completo: \`pipeline.log\`. Retratos (UCI mascarada): \`antes.txt\` / \`depois.txt\`."
    } > "$RUN/relatorio.md"
}

AVISOS=(); FLASHOU=false; TARBALL=""

if $VERIFICAR; then
    etapa "--verificar — so a etapa 8, contra $PRIV/antes.txt"
    FLASHOU=true; APPLY=true
    TARBALL=$(ls "$PRIV"/*.tar.gz | head -1)
    VER_ANTES=$(secao "$PRIV/antes.txt" versao | cut -d' ' -f1)
    VER_ALVO=$(ssh_r "$IP" ". /etc/openwrt_release; echo \$DISTRIB_RELEASE"); VER_DEPOIS=$VER_ALVO
else

# ───────────────────────────────────────────────────────────── 1 PREFLIGHT
etapa "1 PREFLIGHT — $NOME ($IP)"
exec 9>/run/lock/openwrt-sysupgrade.lock          # um lock para TODOS os roteadores
flock -n 9 || falha "outra atualizacao de roteador em andamento (lock) — um por vez"
ok "lock obtido (um roteador por vez)"

ssh_r "$IP" true || falha "$IP inalcancavel por SSH"
BOARD=$(ssh_r "$IP" "cat /tmp/sysinfo/board_name")
# board errado = imagem errada = roteador tijolo. Sem board no routers.conf, a pipeline se recusa.
[ -n "${BOARD_ESPERADO:-}" ] || falha "routers.conf sem o board esperado de $NOME (5º campo)"
[ "$BOARD" = "$BOARD_ESPERADO" ] || falha "board '$BOARD' != '$BOARD_ESPERADO'"
ok "board $BOARD"

UP_PAR=$(ssh_r "$PAR" "cut -d. -f1 /proc/uptime") || falha "par $PAR inalcancavel — nao mexo com o outro fora"
[ "$UP_PAR" -ge 900 ] || falha "par $PAR reiniciou ha ${UP_PAR}s (<15 min) — esperar estabilizar"
ssh_r "$PAR" "ping -c2 -W3 8.8.8.8 >/dev/null" || falha "par $PAR sem internet — nao tiro o outro do ar"
ok "par $PAR vivo ha $((UP_PAR/3600))h e com internet"

LIVRE=$(ssh_r "$IP" "df -k /tmp | awk 'NR==2 {print \$4}'")
[ "$LIVRE" -ge 60000 ] || falha "/tmp com ${LIVRE}KB livres (<60MB) — imagem nao cabe"

CHECK=$(ssh_r "$IP" "owut check 2>&1")
echo "$CHECK" | sed 's/^/    /'
VER_ANTES=$(echo "$CHECK" | awk '/^Version-from/ {print $2}')
VER_ALVO=$(echo "$CHECK"  | awk '/^Version-to/   {print $2}')
echo "$CHECK" | grep -q "It is safe to proceed" || falha "owut check NAO diz 'safe to proceed'"
ok "owut: $VER_ANTES -> $VER_ALVO, seguro"

# ───────────────────────────────────────────────────────────── 2 KEEP-LIST
etapa "2 KEEP-LIST — /etc/sysupgrade.conf a partir de roteadores/$PASTA/sysupgrade.conf"
KEEP_REPO="$DIR/roteadores/$PASTA/sysupgrade.conf"
if diff <(ssh_r "$IP" "cat /etc/sysupgrade.conf") "$KEEP_REPO" >/dev/null; then
    ok "keep-list do roteador = repo"
else
    diff <(ssh_r "$IP" "cat /etc/sysupgrade.conf") "$KEEP_REPO" | sed 's/^/    /'
    # entrada que só existe no roteador NÃO se apaga: uma versão antiga sobrescrevia a lista no dry-run
    SO_ROUTER=$(ssh_r "$IP" "cat /etc/sysupgrade.conf" | grep -v '^#' | grep -v '^$' | grep -vxF -f "$KEEP_REPO")
    [ -z "$SO_ROUTER" ] || { echo "$SO_ROUTER" | sed 's/^/    SO NO ROTEADOR: /'; falha "keep-list do roteador tem entradas fora do repo — copiar para roteadores/$PASTA/sysupgrade.conf"; }
    ssh_r "$IP" "cat > /etc/sysupgrade.conf" < "$KEEP_REPO"   # unica escrita do dry-run: so acrescenta
    ok "keep-list sincronizado com o repo"
fi
ORFAOS=$(ssh_r "$IP" "sh -s" < "$DIR/orfaos.sh")
[ -z "$ORFAOS" ] || { echo "$ORFAOS" | sed 's/^/    PERDERIA: /'; falha "$(echo "$ORFAOS" | wc -l) arquivo(s) fora do keep-list — incluir em roteadores/$PASTA/sysupgrade.conf"; }
ok "nenhum arquivo se perde no flash"

# ───────────────────────────────────────────────────────────── 3 RETRATO
etapa "3 RETRATO — estado antes"
ssh_r "$IP" "sh -s" < "$DIR/coleta.sh" > "$PRIV/antes.txt" || falha "coleta do retrato falhou"
mascara < "$PRIV/antes.txt" > "$RUN/antes.txt"
for s in world rcd rotas portas wg crontab hashes; do printf '    %-8s %3s linhas\n' "$s" "$(secao "$PRIV/antes.txt" $s | wc -l)"; done
ok "retrato salvo"

# ───────────────────────────────────────────────────────────── 4 BACKUP
etapa "4 BACKUP — sysupgrade -b"
TARBALL="$PRIV/$NOME-pre-$VER_ALVO-$TS.tar.gz"
ssh_r "$IP" "sysupgrade -b /tmp/pre.tar.gz >/dev/null 2>&1 && cat /tmp/pre.tar.gz; rm -f /tmp/pre.tar.gz" > "$TARBALL"
chmod 600 "$TARBALL"
TAM=$(stat -c %s "$TARBALL")
[ "$TAM" -ge 2000 ] || falha "tarball suspeito (${TAM} bytes)"
FALTANDO=$(comm -23 <(secao "$PRIV/antes.txt" hashes | awk '{print substr($2, 2)}' | sort -u) <(tar tzf "$TARBALL" | sort -u))
[ -z "$FALTANDO" ] || falha "tarball sem: $(echo $FALTANDO)"
mkdir -p "$DESTINO" && cp -p "$TARBALL" "$DESTINO/" || falha "cópia para $DESTINO falhou"
ok "$(basename "$TARBALL") — $((TAM/1024)) KB, $(tar tzf "$TARBALL" | wc -l) arquivos, em $DESTINO"

if ! $APPLY; then
    etapa "DRY-RUN — parado antes do flash"
    relatorio "ℹ️ dry-run OK — pronto para \`--apply\`"
    publica "dry-run ok"
    echo "  Para atualizar de verdade: $0 $NOME --apply"
    exit 0
fi

# ───────────────────────────────────────────────────────────── 5 FIRMWARE
etapa "5 FIRMWARE — owut download + verify ($VER_ALVO)"
ssh_r "$IP" "owut download 2>&1" | tail -8 | sed 's/^/    /'
[ "${PIPESTATUS[0]}" -eq 0 ] || falha "owut download falhou"
ssh_r "$IP" "owut verify 2>&1" | tail -3 | sed 's/^/    /'
[ "${PIPESTATUS[0]}" -eq 0 ] || falha "owut verify falhou — imagem nao confere"
ok "imagem construida com os mesmos pacotes e verificada"

# ───────────────────────────────────────────────────────────── 6 FLASH
etapa "6 FLASH — owut install (mantem a configuracao)"
tg_send "ℹ️ [openwrt-sysupgrade] $NOME: gravando $VER_ALVO agora (era $VER_ANTES). Volta em ~4 min."
# Reinício provado pelo boot_id do kernel, não por ping: na primeira versão um ping perdido foi
# lido como "reiniciou" sem o roteador ter gravado nada. OpenWrt não tem nohup: setsid.
BOOT_ANTES=$(ssh_r "$IP" "cat /proc/sys/kernel/random/boot_id")
ssh_r "$IP" "setsid sh -c 'sleep 3; owut install' >/tmp/owut-install.log 2>&1 </dev/null &"
FLASHOU=true
VOLTOU=false
for i in $(seq 1 144); do            # ate 12 min
    sleep 5
    B=$(ssh_r "$IP" "cat /proc/sys/kernel/random/boot_id" 2>/dev/null) || continue
    [ -n "$B" ] && [ "$B" != "$BOOT_ANTES" ] && { VOLTOU=true; break; }
    # ainda no boot antigo depois de 2 min = o install nem comecou; mostra por que
    [ "$i" -eq 24 ] && ssh_r "$IP" "tail -5 /tmp/owut-install.log" | sed 's/^/    owut: /'
done
$VOLTOU || { ssh_r "$IP" "tail -20 /tmp/owut-install.log" 2>/dev/null | sed 's/^/    owut: /'; falha "nao reiniciou/voltou em 12 min"; }
ok "reiniciou (boot_id novo) e voltou"
VER_DEPOIS=$(ssh_r "$IP" ". /etc/openwrt_release; echo \$DISTRIB_RELEASE")
[ "$VER_DEPOIS" = "$VER_ALVO" ] || falha "voltou em $VER_DEPOIS, esperado $VER_ALVO"
ok "de volta em $VER_DEPOIS"
sleep 60   # deixa netifd/pppoe/wg subirem antes de comparar

# ───────────────────────────────────────────────────────────── 7 RECONCILIA
etapa "7 RECONCILIA — deixa igual ao retrato"
ssh_r "$IP" "sh -s" < "$DIR/coleta.sh" > "$PRIV/depois.txt"
RECONCILIADO=""
for pkg in $(sumiu "$PRIV/antes.txt" "$PRIV/depois.txt" world); do
    ssh_r "$IP" "apk add $pkg" >/dev/null && RECONCILIADO+="- pacote reinstalado: \`$pkg\`"$'\n'
done
INITD_DEPOIS=$(secao "$PRIV/depois.txt" initd)
for svc in $(sumiu "$PRIV/antes.txt" "$PRIV/depois.txt" rcd); do      # estava habilitado, voltou desabilitado
    echo "$INITD_DEPOIS" | grep -qx "$svc" || continue
    ssh_r "$IP" "/etc/init.d/$svc enable; /etc/init.d/$svc start" && RECONCILIADO+="- servico reabilitado: \`$svc\`"$'\n'
done
for svc in $(sumiu "$PRIV/depois.txt" "$PRIV/antes.txt" rcd); do      # estava desabilitado (e existia), voltou habilitado
    secao "$PRIV/antes.txt" initd | grep -qx "$svc" || continue       # servico novo da versao: deixa como veio
    ssh_r "$IP" "/etc/init.d/$svc stop; /etc/init.d/$svc disable" && RECONCILIADO+="- servico desabilitado de novo: \`$svc\`"$'\n'
done
ssh_r "$IP" "/etc/init.d/sysctl restart" >/dev/null 2>&1
[ -n "$RECONCILIADO" ] && echo "$RECONCILIADO" | sed 's/^/    /' || ok "nada a reconciliar — o flash preservou tudo"

fi  # fim das etapas 1-7 (puladas no --verificar)

# ───────────────────────────────────────────────────────────── 8 VERIFICA
etapa "8 VERIFICA — antes x depois"
CRITICAS="world rcd links rotas portas wg crontab sysctl hashes"
for tentativa in $(seq 1 10); do     # rotas/WG/pppoe podem levar alguns minutos
    ssh_r "$IP" "sh -s" < "$DIR/coleta.sh" > "$PRIV/depois.txt"
    PENDENTE=""
    for s in $CRITICAS; do
        d=$(sumiu "$PRIV/antes.txt" "$PRIV/depois.txt" $s)
        [ "$s" = hashes ] && d=$(comm -23 <(secao "$PRIV/antes.txt" hashes | awk '{print $2}' | sort) <(secao "$PRIV/depois.txt" hashes | awk '{print $2}' | sort))
        [ -n "$d" ] && PENDENTE+="[$s] $(echo $d)"$'\n'
    done
    [ -z "$PENDENTE" ] && break
    echo "    tentativa $tentativa: ainda faltando -> $(echo "$PENDENTE" | head -3 | tr '\n' ' ')"
    sleep 30
done
mascara < "$PRIV/depois.txt" > "$RUN/depois.txt"
[ -z "$PENDENTE" ] || { printf "%s" "$PENDENTE" | sed 's/^/    SUMIU /'; falha "estado depois != antes: $(echo "$PENDENTE" | head -1)"; }
ok "pacotes, servicos, links, rotas, portas, WireGuard, cron, sysctl e arquivos preservados"
# conteudo: logs/estado/json gerados mudam sozinhos entre os retratos — so informa, nao falha
MUDOU=$(comm -23 <(secao "$PRIV/antes.txt" hashes | sort) <(secao "$PRIV/depois.txt" hashes | sort) | awk '{print $2}')
[ -n "$MUDOU" ] && echo "    (conteudo mudou desde o retrato, normal p/ log/estado: $(echo $MUDOU))"

UCI_SUMIU=$(sumiu "$PRIV/antes.txt" "$PRIV/depois.txt" uci | mascara)
[ -z "$UCI_SUMIU" ] && ok "UCI identica" || { echo "$UCI_SUMIU" | sed 's/^/    uci -/'; aviso "UCI: $(echo "$UCI_SUMIU" | wc -l) linha(s) mudaram na migracao — ver depois.txt"; }

ssh_r "$IP" "ping -c3 -W3 8.8.8.8 >/dev/null" || falha "sem internet a partir do roteador"
if [ -n "${DNS_CHECK:-}" ]; then
    ssh_r "$IP" "nslookup openwrt.org $DNS_CHECK >/dev/null" || falha "DNS da LAN ($DNS_CHECK) não resolve a partir do roteador"
fi
ssh_r "$IP" "ping -c2 -W3 $PAR >/dev/null" || falha "não alcança o par $PAR"
ok "internet, DNS da LAN e o par $PAR alcançáveis"

if [ ${#AVISOS[@]} -eq 0 ]; then
    relatorio "✅ $VER_ANTES -> $VER_DEPOIS, configuracao completa"
    if $VERIFICAR; then   # fecha o ❌ que a execução anterior mandou — nenhum erro fica sem resposta
        tg_send "✅ [openwrt-sysupgrade] $NOME: conferencia refeita — o ❌ anterior esta resolvido. Esta em $VER_DEPOIS, com internet e configuracao completa."
    else
        tg_send "✅ [openwrt-sysupgrade] $NOME atualizado $VER_ANTES → $VER_DEPOIS. Pacotes, servicos, rotas, WG e cron conferidos."
    fi
else
    relatorio "⚠️ $VER_ANTES -> $VER_DEPOIS, com avisos"
    tg_send "⚠️ [openwrt-sysupgrade] $NOME atualizado $VER_ANTES → $VER_DEPOIS, com ${#AVISOS[@]} aviso(s): ${AVISOS[0]}"
fi
publica "$(sed -n 3p "$RUN/relatorio.md" | sed 's/\*\*Resultado:\*\* //')"
etapa "FIM — $(sed -n 3p "$RUN/relatorio.md")"
