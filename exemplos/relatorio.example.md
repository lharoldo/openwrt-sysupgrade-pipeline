# rt-reserva — sysupgrade 20261221-1402

**Resultado:** ⚠️ 25.12.0 -> 25.12.5, com avisos

| | |
|---|---|
| Roteador | rt-reserva (192.168.1.2) |
| Versao antes | 25.12.0 |
| Versao alvo | 25.12.5 |
| Versao depois | 25.12.5 |
| Modo | apply |
| Backup | `/mnt/nas/backup/routers/rt-reserva-pre-25.12.5-20261221-1402.tar.gz` |

## Avisos
- UCI: 1 linha(s) mudaram na migracao — ver depois.txt

## Reconciliado apos o flash
- servico reabilitado: `wan-failover`
- servico reabilitado: `wg-extra`

Log completo: `pipeline.log`. Retratos (UCI mascarada): `antes.txt` / `depois.txt`.
