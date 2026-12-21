# openwrt-sysupgrade-pipeline

Pipeline em Bash que atualiza o **firmware inteiro** de roteadores OpenWrt (sysupgrade) sem perder
configuração nem acesso: faz backup, grava a imagem nova com os mesmos pacotes, completa o que o
flash desfez e compara o estado **antes × depois**. Um roteador por vez, com o outro segurando a
internet.

> *if it isn't monitored, it isn't in production* — e um upgrade que ninguém conferiu também não.

## O problema

Atualizar OpenWrt pela interface é fácil. Difícil é saber, depois, que **nada sumiu**:

- O sysupgrade guarda só o que está no keep-list (`/etc/sysupgrade.conf`) mais os conffiles dos
  pacotes. Script feito à mão em `/usr/bin` ou `/etc/init.d` **desaparece** sem aviso.
- Pacotes extras não voltam sozinhos numa imagem padrão.
- Serviço que estava habilitado pode voltar desabilitado (e vice-versa).
- Se o roteador atualizado é o gateway e algo dá errado, você está sem rede para consertar.

Numa casa com dois roteadores (principal + reserva, cada um numa operadora, com failover e túneis
WireGuard), cada um desses itens já derrubou alguma coisa. A pipeline transforma o upgrade num
processo repetível, que para sozinho antes de causar estrago.

## Arquitetura

```mermaid
flowchart TD
    A[1 PREFLIGHT<br/>lock · board · par vivo · owut check] --> B[2 KEEP-LIST<br/>repo → roteador · orfaos.sh]
    B --> C[3 RETRATO<br/>coleta.sh: estado ANTES]
    C --> D[4 BACKUP<br/>sysupgrade -b → NAS · confere tarball]
    D -->|dry-run para aqui| Z((fim))
    D -->|--apply| E[5 FIRMWARE<br/>owut download + verify]
    E --> F[6 FLASH<br/>owut install · espera boot_id novo]
    F --> G[7 RECONCILIA<br/>pacotes e serviços = retrato]
    G --> H[8 VERIFICA<br/>antes × depois · internet · DNS · par]
    H --> R[(relatório + Telegram ✅/⚠️/❌)]
    A & B & D & E & F & H -. falha .-> X[❌ para · diz qual tarball restaura]
```

| # | Etapa | O que faz | Para se |
|---|---|---|---|
| 1 | PREFLIGHT | lock global, board, par vivo, espaço em `/tmp`, `owut check` | par fora/sem internet/reiniciado há < 15 min, board errado, owut não diz *safe* |
| 2 | KEEP-LIST | `/etc/sysupgrade.conf` ← `roteadores/<pasta>/sysupgrade.conf`; roda `orfaos.sh` | sobra arquivo que o flash apagaria |
| 3 | RETRATO | `coleta.sh`: pacotes, serviços, links, rotas, portas, peers WG, cron, sysctl, hashes, UCI | — |
| 4 | BACKUP | `sysupgrade -b` → NAS; confere que o tarball tem todo o keep-list | tarball pequeno ou incompleto |
| 5 | FIRMWARE | `owut download` + `verify` — imagem do ASU **com os mesmos pacotes** | build ou verify falha |
| 6 | FLASH | `owut install` (mantém config); espera o **boot_id** mudar (até 12 min) | não volta, versão errada |
| 7 | RECONCILIA | reinstala pacote que faltou; religa/desliga serviços igual ao retrato | — |
| 8 | VERIFICA | antes × depois (10 tentativas, rotas e WG demoram); internet, DNS, par | algo que existia **sumiu** |

### Arquivos

```
pipeline.sh            orquestra as 8 etapas (roda num servidor da LAN, não no roteador)
coleta.sh              roda DENTRO do roteador: imprime o "retrato" em seções === nome
orfaos.sh              roda DENTRO do roteador: lista o que o flash apagaria
routers.conf.example   nome | ip | pasta | par | board esperado
roteadores/<pasta>/    sysupgrade.conf (keep-list versionado de cada roteador)
lib/tg-notify.sh       Telegram com veredito ✅/⚠️/❌ e prioridade P1–P4
exemplos/              um log e um relatório de exemplo (inventados)
```

## Como usar

Pré-requisitos: OpenWrt com `apk` e `owut` (24.10+/25.x), acesso SSH por chave aos roteadores, e um
servidor Linux na LAN com `bash`, `ssh`, `tar`, `curl` (e `sshpass` só se não houver chave).

```bash
cp routers.conf.example routers.conf      # seus roteadores, o par de cada um e o board
cp .env.example .env && chmod 600 .env    # Telegram, destino do backup, DNS da LAN
$EDITOR roteadores/*/sysupgrade.conf      # o keep-list de cada roteador

./pipeline.sh rt-reserva                  # dry-run: etapas 1–4, para antes do flash
./pipeline.sh rt-reserva --apply          # atualiza de verdade

# o principal é o gateway: rodar DESTACADO, a rede pisca durante o flash
systemd-run --unit=sysupgrade-rt-principal "$PWD/pipeline.sh" rt-principal --apply
journalctl -fu sysupgrade-rt-principal

./pipeline.sh rt-principal --verificar    # refaz só a etapa 8 contra o último retrato
```

**Um por vez, reserva antes do principal.** A pipeline garante isso sozinha: pega um lock e se
recusa a mexer num roteador se o par estiver fora do ar, sem internet ou tiver reiniciado há
menos de 15 minutos.

O dry-run faz só as etapas 1 a 4. A única escrita dele é sincronizar o keep-list com o repo, e só
acrescentando: entrada que existe apenas no roteador faz a pipeline parar e pedir que você a
copie para o repo.

## Saída

- `runs/<data>-<roteador>/`: `relatorio.md`, `pipeline.log`, `antes.txt` / `depois.txt` com a UCI
  **mascarada** (senhas, chaves e PSKs viram `***`). Com `PUBLICA=1` vai para o git sozinho.
- `PRIV_DIR/<data>-<roteador>/` (**fora do git**, `chmod 700`): retratos crus e o tarball, que contêm chaves.
- Tarball também em `BACKUP_DIR/<roteador>-pre-<versão>-<data>.tar.gz`.
- Telegram:

```
P4 ℹ️ [openwrt-sysupgrade] rt-reserva: gravando 25.12.5 agora (era 25.12.0). Volta em ~4 min.
P2 ⚠️ [openwrt-sysupgrade] rt-reserva atualizado 25.12.0 → 25.12.5, com 1 aviso(s): UCI: 1 linha(s) mudaram na migracao
P2 ❌ [openwrt-sysupgrade] rt-principal: 3 arquivo(s) fora do keep-list — incluir em roteadores/rt-principal/sysupgrade.conf.
```

Exemplo completo em [`exemplos/pipeline.example.log`](exemplos/pipeline.example.log) e
[`exemplos/relatorio.example.md`](exemplos/relatorio.example.md).

## O que a comparação ignora (e por quê)

- IP do PPPoE, IPv6 da operadora e link-local do PPPoE: mudam a cada conexão.
- Porta de escuta do WireGuard sem `ListenPort` fixo: é sorteada a cada boot, então vira `wg-<iface>`.
  Idem portas UDP efêmeras (o `umdns` sorteia a sua).
- **Conteúdo** de arquivos preservados (logs, estado, JSON gerado) só é informado; a **presença** é verificada.
- UCI: linha alterada pela migração da versão nova vira ⚠️ aviso, não falha.
- Pacotes são comparados pelo **nome**: kernel e base-files mudam de versão no upgrade, por definição.

## Deu errado?

A mensagem de falha já diz qual tarball restaura. Se o roteador voltou mas ficou torto:
`scp` do tarball para o `/tmp` do roteador, depois `sysupgrade -r /tmp/<tarball>; reboot`. Se não
voltou, o outro roteador continua segurando a internet (por isso um por vez), e a recuperação é
pelo cabo na porta LAN, em modo failsafe.

## Lições aprendidas

- **O keep-list mente por omissão.** Na primeira execução, o `orfaos.sh` achou 9 arquivos feitos à
  mão (failover de WAN, túneis WireGuard extras, watchdogs) que teriam sumido no flash. Ele compara
  o overlay com o keep-list e com os arquivos dos pacotes instalados; o que sobra é perda.
- **Ping perdido não é reboot.** A primeira versão "viu" o roteador sair do ar sem ele ter gravado
  nada. Hoje o reinício é provado pelo `boot_id` do kernel.
- **Dry-run também escreve, e precisa ser seguro.** Uma versão sobrescrevia o keep-list do roteador
  com o do repo e apagava entradas que só existiam lá. Agora só acrescenta, e para se houver diferença.
- **Backup que não foi conferido é palpite.** O tarball é aberto e comparado com o keep-list antes
  de seguir; arquivo de 0 byte ou incompleto para a pipeline.
- **Ruído mata a comparação.** Sem normalizar IP do PPPoE, porta sorteada e conteúdo de log, todo
  upgrade "falhava" e ninguém mais olhava o relatório. Normalizar o que muda por natureza é o que
  deixa o ❌ ter significado.
- **Sem board no config, sem flash.** Imagem errada transforma roteador em tijolo; a pipeline se
  recusa a seguir se o board não estiver declarado e não bater.

## Licença

MIT. Veja [LICENSE](LICENSE).
