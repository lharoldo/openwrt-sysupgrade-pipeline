#!/bin/bash
# lib/tg-notify.sh — notificação no Telegram com VEREDITO e PRIORIDADE.
#
# Toda mensagem começa com um emoji-veredito, sempre no mesmo lugar, para bater o olho e saber:
#   ✅ funcionou / normalizou     ⚠️ atenção (degradado)      ❌ a AÇÃO falhou
#   🔴 crítico (serviço fora)     ℹ️ informação               (🟠 aceito como meio-termo)
#
# Prioridade (prefixo na frente do emoji):
#   P1 crítico — casa/rede parada, intruso. Avisa sempre, inclusive de madrugada.
#   P2 alto    — serviço importante fora.
#   P3 médio   — degradado ou sem redundância.
#   P4 info    — relatório, normalizou.
#   Classe = 2º argumento do tg_send / 5º do tg_edge; senão $TG_P do script; senão P2.
#   Mensagem que começa com ✅ ou ℹ️ vira P4 se não vier classe explícita.
#
# Uso: o script define TG_TOKEN e TG_CHAT (lidos do .env) e faz `source` deste arquivo.
#   tg_send "<msg>" [P1..P4]
#   tg_edge <chave> <ruim:0|1> "<msg problema>" "<msg normalizou>" [P1..P4]
#       só envia na TRANSIÇÃO de estado — silêncio significa "nada mudou".
#   Em DRY=1 nada é enviado: a mensagem só é impressa.

TG_STATE="${TG_STATE:-/var/lib/tg-notify/$(basename "${0%.sh}").state}"

tg_classe() {   # tg_classe "<msg>" [classe] -> P1..P4
    case "${2:-}" in P1|P2|P3|P4) echo "$2"; return;; esac
    case "$1" in "✅"*|"ℹ️"*) echo P4; return;; esac
    case "${TG_P:-}" in P1|P2|P3|P4) echo "$TG_P";; *) echo P2;; esac
}

tg_send() {
    local cl; cl=$(tg_classe "$1" "${2:-}")
    if [ "${DRY:-0}" = 1 ]; then echo "   [DRY Telegram] $cl $1"; return 0; fi
    if [ -z "${TG_TOKEN:-}" ] || [ -z "${TG_CHAT:-}" ]; then
        echo "tg_send: TG_TOKEN/TG_CHAT não definidos — mensagem só no log: $cl $1" >&2; return 1
    fi
    curl -s -o /dev/null --max-time 20 -X POST \
        "https://api.telegram.org/bot${TG_TOKEN}/sendMessage" \
        --data-urlencode "chat_id=${TG_CHAT}" \
        --data-urlencode "text=${cl} $1"
}

tg_edge() {
    local key="$1" bad="$2" mbad="$3" mok="$4" cl="${5:-}" prev
    mkdir -p "$(dirname "$TG_STATE")" 2>/dev/null; touch "$TG_STATE" 2>/dev/null
    prev=$(grep "^${key}=" "$TG_STATE" 2>/dev/null | cut -d= -f2)
    if [ "$bad" = 1 ] && [ "$prev" != bad ]; then [ -n "$mbad" ] && tg_send "$mbad" "$cl"; fi
    if [ "$bad" = 0 ] && [ "$prev" = bad ];  then [ -n "$mok" ]  && tg_send "$mok"; fi
    [ "${DRY:-0}" = 1 ] && return 0
    grep -v "^${key}=" "$TG_STATE" > "$TG_STATE.t" 2>/dev/null; mv "$TG_STATE.t" "$TG_STATE" 2>/dev/null
    echo "${key}=$([ "$bad" = 1 ] && echo bad || echo ok)" >> "$TG_STATE"
}
