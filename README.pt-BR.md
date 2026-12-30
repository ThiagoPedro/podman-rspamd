# podman-rspamd

[![Licença: Apache-2.0](https://img.shields.io/badge/licen%C3%A7a-Apache--2.0-blue.svg)](LICENSE)
[![Podman rootless + Quadlet](https://img.shields.io/badge/Podman-rootless%20%2B%20Quadlet-892ca0.svg)](https://docs.podman.io/)
[![Rspamd 4.3.5](https://img.shields.io/badge/Rspamd-4.3.5-1f4e79.svg)](https://rspamd.com/)

**[English](README.md)**

Construa, instale e distribua o **Rspamd 4.3.5** com **Redis 8.12.2** e
**Unbound 1.26.3** usando **Podman nativo rootless** e **Quadlet/systemd** no
Debian — sem Docker Engine, sem Docker Compose, sem Podman Compose, sem Alpine
e sem containers privilegiados.

> **Estado do projeto:** revisão do repositório `R06` (isolamento de rede do
> Redis), homologada em 2026-12-30; a release da imagem OCI permanece
> `4.3.5-r04`, com os mesmos digests e locks fixados em `images/`. R06 é
> hardening preventivo (não correção de CVE): o Redis entra
> somente na bridge interna nativa `podman-rspamd-redis-net` (`Internal=true`,
> `10.222.1.0/24`), enquanto o Rspamd fica com duas redes e mantém DNS/saída. Os
> resultados de runtime documentados aqui foram validados com a bateria isolada
> (`tests/isolated_e2e.sh`), a bateria do perfil deployment
> (`tests/deployment_profile_e2e.sh`), o teste standalone
> (`tests/standalone_smoke.sh`) e o E2E stateless com usuário descartável
> (`tests/stateless_e2e.sh`) em Debian 13 / Podman 5.4.2 / Buildah 1.39.3. O
> perfil padrão permanece `deployment`. Nenhuma imagem ou pacote foi publicado
> em registry ou release.

## Índice

- [Objetivo](#objetivo)
- [Arquitetura](#arquitetura)
- [Imagem oficial do Rspamd × imagem derivada podman-rspamd](#imagem-oficial-do-rspamd--imagem-derivada-podman-rspamd)
- [Pré-requisitos](#pré-requisitos)
- [Versões suportadas](#versões-suportadas)
- [Estrutura do repositório](#estrutura-do-repositório)
- [Construção da imagem](#construção-da-imagem)
- [Instalação standalone](#instalação-standalone)
- [Instalação completa com Redis e Unbound (Quadlet)](#instalação-completa-com-redis-e-unbound-quadlet)
- [Gerenciamento via Quadlet e systemd](#gerenciamento-via-quadlet-e-systemd)
- [Portas e protocolos](#portas-e-protocolos)
- [Variáveis e configurações](#variáveis-e-configurações)
- [Geração segura de segredos](#geração-segura-de-segredos)
- [Persistência](#persistência)
- [Backup e restauração](#backup-e-restauração)
- [Atualização](#atualização)
- [Exportação e importação OCI](#exportação-e-importação-oci)
- [Desinstalação](#desinstalação)
- [Testes](#testes)
- [Resolução de problemas](#resolução-de-problemas)
- [Limitações e requisitos de segurança](#limitações-e-requisitos-de-segurança)
- [Licenciamento e créditos](#licenciamento-e-créditos)
- [Documentação](#documentação)

## Objetivo

O `podman-rspamd` oferece uma forma reproduzível, auditável e autocontida de
executar o antispam Rspamd em um único host Linux:

- **Rootless e nativo:** Podman rootless com unidades Quadlet geradas como
  serviços `systemd --user`; sem serviço rootful e sem camada de compatibilidade
  Docker.
- **Componentes separados:** Rspamd (imagem derivada `podman-rspamd`), Redis
  (imagem oficial) e Unbound (imagem Debian homologada) rodam em containers
  separados numa rede bridge privada. Redis e Unbound nunca são embutidos na
  imagem do Rspamd.
- **Fixado e verificável:** toda imagem executável é referenciada por digest
  `@sha256:`, com `Pull=never`, e os scripts de build/verificação/importação
  conferem os locks `images/rspamd/image.lock` e `images/unbound/image.lock`.
- **Padrões seguros:** nenhuma credencial predefinida, portas publicadas apenas
  em loopback, Redis/DNS privados, capabilities removidas, montagens somente
  leitura e rootfs somente leitura no Unbound.
- **Portátil:** o repositório não depende de diretório externo de projeto,
  caminho específico de host ou nome de usuário. Dados de runtime ficam em
  volumes nomeados do Podman no sistema de arquivos Linux nativo.

## Arquitetura

![Arquitetura do podman-rspamd](docs/assets/architecture-overview.svg)

- **Rspamd** (`podman-rspamd-rspamd`, `10.222.0.4`): proxy/Milter `11332`,
  normal/HTTP `11333`, controller `11334`. Publicado somente em
  `127.0.0.1:11332-11334`. Executa como UID/GID `11333`, sem capabilities e com
  `no-new-privileges`.
- **Redis** (`podman-rspamd-redis`, `10.222.1.2`, R06): estado de Bayes/
  histórico/greylist; `requirepass` via Podman secret, `protected-mode yes`, sem
  porta no host, AOF/RDB no volume nomeado `podman-rspamd-redis-data` (`/data`).
  Conectado **somente** à bridge interna `podman-rspamd-redis-net`
  (`Internal=true`, `10.222.1.0/24`), sem rota padrão externa/NAT.
- **Unbound** (`podman-rspamd-unbound`, `10.222.0.2`): resolvedor recursivo com
  validação DNSSEC, construído com pacotes Debian; sem forwarders públicos,
  rootfs somente leitura, todas as capabilities removidas, sem porta no host,
  acesso restrito a `10.222.0.0/24`.
- **Duas redes privadas (R06):** a original `podman-rspamd-net`
  (`10.222.0.0/24`, gateway `10.222.0.1`) mantém Unbound e Rspamd e fornece
  saída/rota padrão e DNS interno ao Rspamd; a interna dedicada
  `podman-rspamd-redis-net` (`10.222.1.0/24`, gateway `10.222.1.1`,
  `Internal=true`) liga somente Rspamd (`10.222.1.3`) e Redis (`10.222.1.2`).
  Unbound é alcançável só na rede original; Redis só na rede interna. Veja
  [docs/NETWORK_ISOLATION.md](docs/NETWORK_ISOLATION.md) para topologia,
  detecção de colisões, migração/rollback e a limitação de que `Internal=true`
  não é isolamento absoluto contra host privilegiado, workloads autorizados ou
  Rspamd atuando como proxy.
- **Persistência:** `deployment`/`lab` usam volumes nomeados
  `podman-rspamd-rspamd-data` (`/var/lib/rspamd`) e
  `podman-rspamd-redis-data` (`/data`). O perfil opcional **`stateless`**
  substitui o volume do Rspamd por tmpfs efêmero explícito (64 MiB) e guarda
  Bayes, dynconf, histórico e cache Hyperscan no volume persistente do Redis.
- **Configuração:** bind mounts somente leitura de `~/podman-rspamd/config`,
  separados em `base/` (compartilhado), `deployment/` (padrão), `lab/`
  (experimental, apenas testes) e `stateless/` (opcional explícito).

Diagramas e fluxos detalhados: [docs/ARCHITECTURE.md](docs/ARCHITECTURE.md).

## Imagem oficial do Rspamd × imagem derivada podman-rspamd

| | Imagem oficial do Rspamd (base upstream) | Imagem derivada `podman-rspamd` (construída por este projeto) |
| --- | --- | --- |
| Referência | `docker.io/rspamd/rspamd@sha256:1a6c426af1f1c3fa61f1e5d9e46d31ddda49b98dce0508a3811220b0b481ecf7` (`4.3.5`) | `localhost/podman-rspamd@sha256:7699a5bbf801e08688bce75d5de26a7017d1c8309ad0d81b68ef1f4ecd7fe186` (tag `4.3.5-r04`) |
| Construída por | Projeto upstream do Rspamd | `Containerfile` + `scripts/build-rspamd-image.sh` deste repositório |
| Base | Debian 13.8 `trixie-slim` | A mesma base oficial (sem alteração) |
| Diferença | — | Apenas labels OCI; nenhum pacote, usuário, entrypoint, comando, ambiente, porta ou camada alterado |
| Camadas do rootfs | 3 camadas OCI não comprimidas | `diff_ids` idênticos à imagem oficial |
| Image ID | `sha256:85ccbb91488b0fc36b361e089a1043161adcd28be829d6539fa36541580e4926` | `sha256:73b47057e2e5334c8d40778c1b854a2c05fcd787856774267cbedde847840e27` |
| Lock | Fixada em `Containerfile`, `scripts/common.sh` e docs | `images/rspamd/image.lock` |

A imagem derivada existe para dar ao projeto uma identidade OCI estável (título,
descrição, versão, revisão, origem, documentação, licença, labels de
receita/base) que possa ser verificada e futuramente publicada, executando
exatamente o payload oficial do Rspamd. Usar a imagem oficial diretamente
continua possível alterando `Image=` no Quadlet do Rspamd; o caminho suportado
do projeto usa a imagem derivada. A imagem e o lock do Unbound
(`localhost/rspamd-lab-unbound:…`, digest `sha256:62125614…`) são preservados
sem alteração; o nome histórico faz parte do hash da receita homologada.
Detalhes em [docs/IMAGES.md](docs/IMAGES.md).

## Pré-requisitos

- Debian 13 (trixie) ou Linux compatível com `systemd` e **cgroup v2**
  (controlador de memória habilitado). Uma VM Debian é recomendada para
  produção; WSL2 funciona com systemd habilitado, mas não é plataforma 24×7.
- **Podman rootless** (testado com **5.4.2**) e **Buildah 1.39.3**;
  `netavark`/`aardvark-dns`; usuário não-root com subuid/subgid e linger
  habilitado (`loginctl enable-linger "$USER"`).
- Python 3, Bash 5, `tar`, `ss`, `sha256sum`, `systemd-analyze` (para testes).
- Para o **podman-rspamd**: acesso de rede a `docker.io` para baixar a base
  oficial fixada do Rspamd (se ausente) e a imagem do Redis. Docker/Compose não
  são necessários.
- Para o **Unbound**: o arquivo OCI externo
  `unbound_1.26.3-deb13u1-r02_oci.tar` + `.sha256` importado com
  `scripts/import-image.sh`. **Disponibilidade atual:** o arquivo não está
  neste repositório e não foi publicado em release, registry ou URL de
  download; ele é atualmente fornecido separadamente pelo mantenedor por canal
  aprovado, ou pode ser exportado em um host que já tenha a imagem local
  travada com `scripts/export-image.sh --image unbound`. Rebuilds locais não
  são reprodutíveis bit a bit e em geral não batem com o lock; veja
  [docs/OCI_DISTRIBUTION.md](docs/OCI_DISTRIBUTION.md) para o nome exato,
  disponibilidade e procedimento de distribuição futura.
- Portas de loopback `11332-11334` livres (ou o próprio stack em execução,
  durante atualização).

## Versões suportadas

| Componente | Versão | Mecanismo de identidade |
| --- | --- | --- |
| podman-rspamd | `4.3.5-r04` (Rspamd 4.3.5) | `images/rspamd/image.lock` (digest `sha256:7699a5bb…`) |
| Redis | `8.12.2` (imagem oficial Debian trixie) | digest `sha256:2b35f3c1…` nos scripts e no Quadlet |
| Unbound | `1.26.3-0+deb13u1` (pacotes Debian 13) | `images/unbound/image.lock` (digest `sha256:62125614…`) |
| Build / runtime | Debian 13, Podman 5.4.2, Buildah 1.39.3, systemd 257, `linux/amd64` | hash da receita inclui a versão do Buildah; outras versões não validadas na R04 |

Sem atualização automática: imagens fixadas por digest e Quadlets usam
`Pull=never`.

## Estrutura do repositório

| Caminho | Conteúdo |
| --- | --- |
| `Containerfile` | Build principal: derivado OCI somente metadados da imagem oficial fixada do Rspamd |
| `.containerignore`, `.gitignore`, `.gitattributes`, `.editorconfig` | Contexto de build, higiene Git e convenções de editor |
| `Makefile` | Atalhos para build, verificação, checagens, instalação e exportação |
| `config/rspamd/{base,deployment,lab}/` | Perfis de configuração do Rspamd |
| `config/unbound/unbound.conf` | Configuração recursiva do Unbound, travada no lock |
| `config/healthchecks/` | Sondas de liveness e readiness |
| `images/rspamd/image.lock` | Lock da imagem derivada podman-rspamd |
| `images/unbound/{Containerfile,image.lock}` | Definição e lock preservados da imagem Unbound homologada |
| `quadlet/` | Seis unidades Quadlet (rede, dois volumes, três containers) e README |
| `scripts/` | `common.sh`, build/verify/ensure/export/import (`oci-archive-check.py`), install/start/stop/uninstall, backup/restore |
| `tests/` | Checagens estáticas, validador de links, auditoria da árvore pública, validação de Quadlets, bateria isolada, sondas e fixtures sintéticas |
| `examples/` | Execução standalone, drop-in systemd opcional, notas MTA/Milter e proposta de CI somente validação (não habilitada) |
| `docs/` | Arquitetura, configuração, imagens, distribuição OCI, operações, modelo de segurança, fontes e diagramas SVG |
| `.github/` | Templates de issue e pull request (nenhum workflow habilitado) |
| `AGENTS.md`, `CONTRIBUTING.md`, `SECURITY.md`, `CHANGELOG.md`, `NOTICE`, `LICENSE` | Governança, contribuição e licenciamento |

## Construção da imagem

```bash
# Baixa a base oficial fixada se necessário, constrói a imagem OCI derivada com
# timestamp fixo, embute o label da receita e verifica contra o lock:
bash scripts/build-rspamd-image.sh
# ou
make image
```

O script usa `podman build --format oci --platform linux/amd64 --pull-never
--timestamp 1798416000`, prepara um contexto mínimo em
`~/podman-rspamd/images/rspamd-build` e informa tag, digest, Image ID e tamanho.
Em seguida verifica a imagem contra `images/rspamd/image.lock` (tag, digest do
manifesto, Image ID, tamanho, Created, labels, anotações de base, hash da
receita, hash do Containerfile e `diff_ids` do rootfs). Qualquer divergência
falha fechado.

```bash
bash scripts/verify-image.sh --image rspamd
podman image inspect --format '{{.Id}} {{.Digest}} {{json .Labels}}' localhost/podman-rspamd:4.3.5-r04
```

Um `podman build` direto sem o build-arg da receita não corresponde ao lock; use
o script ou `make image`. O build é determinístico com a base, o timestamp e o
Buildah fixados (reproduz `sha256:7699a5bb…`). Fórmula da receita e política de
relock em [docs/IMAGES.md](docs/IMAGES.md).

## Instalação standalone

O modo standalone executa apenas a imagem derivada (sem Redis/Unbound) como
teste rápido: inicia o container do Rspamd em loopback e verifica `/ping`. Usa
a configuração padrão do upstream, incluindo a senha padrão do controller;
portanto **nunca exponha além do loopback** e não use como implantação de
produção. Passo a passo: [examples/standalone/README.md](examples/standalone/README.md).

`--network none` não publica porta: nesse modo de rede o Podman descarta o
mapeamento `-p`/`--publish` (com aviso), portanto `127.0.0.1:11334` nunca é
publicada e a verificação de `/ping` no host falha. O comando standalone usa a
rede rootless padrão do Podman, publica somente `127.0.0.1:11334` e mantém todas
as capabilities removidas e `no-new-privileges`. Ele não é conectado à rede
privada do stack e não tem Redis nem Unbound.

```bash
podman run --rm -d --name podman-rspamd-standalone \
  --cap-drop ALL --security-opt no-new-privileges \
  -p 127.0.0.1:11334:11334 \
  localhost/podman-rspamd@sha256:7699a5bbf801e08688bce75d5de26a7017d1c8309ad0d81b68ef1f4ecd7fe186
# /ping -> pong
python3 -c "import urllib.request; print(urllib.request.urlopen('http://127.0.0.1:11334/ping', timeout=5).read().decode())"
podman rm -f podman-rspamd-standalone
```

Este comando documentado é exercitado por `tests/standalone_smoke.sh`.

## Instalação completa com Redis e Unbound (Quadlet)

O stack completo é a implantação suportada: Rspamd + Redis + Unbound + rede
privada + volumes nomeados, gerenciados por `systemd --user` via Quadlets.

```bash
# 1. Construir e verificar a imagem derivada podman-rspamd
bash scripts/build-rspamd-image.sh

# 2. Disponibilizar a imagem Unbound fixada (arquivo OCI externo, importação offline)
bash scripts/import-image.sh --image unbound --archive /caminho/unbound_1.26.3-deb13u1-r02_oci.tar

# 3. Instalar arquivos, credenciais geradas, Podman secrets e Quadlets.
#    NÃO inicia serviços. Perfil padrão: deployment.
bash scripts/install.sh
# Somente para laboratório descartável: PODMAN_RSPAMD_PROFILE=lab bash scripts/install.sh

# 4. Iniciar em ordem de dependência e aguardar health + readiness autenticado
bash scripts/start.sh
```

O que `scripts/install.sh` faz:

1. Preflight: usuário não-root, Podman rootless com cgroup v2/systemd, sistema
   de arquivos nativo para `~/podman-rspamd` e diretório de Quadlets,
   `systemctl --user` acessível, portas de loopback `11332-11334` livres (ou
   pertencentes a este stack durante atualização).
2. Garante a imagem oficial do Redis por digest, a imagem derivada
   podman-rspamd (constrói + verifica se ausente) e a imagem Unbound (verifica
   se presente; constrói apenas se ausente, devendo bater com o lock).
3. Copia `config/rspamd/base/` mais o perfil selecionado (`deployment` por
   padrão) para `~/podman-rspamd/config/rspamd/local.d/` e os scripts de
   healthcheck para `~/podman-rspamd/config/healthchecks/`.
4. Gera `~/podman-rspamd/secrets/redis-password` e `controller-password`
   (`0700`/`0600`, somente se ausentes) e cria os Podman secrets
   `podman-rspamd-redis-server-auth`, `podman-rspamd-redis-client-auth` e
   `podman-rspamd-controller-auth` (com hash PBKDF2 produzido dentro da imagem
   fixada; a senha é passada apenas por ambiente).
5. Instala os seis arquivos Quadlet em `~/.config/containers/systemd/`, executa
   `systemctl --user daemon-reload` e confirma que as três unidades de container
   foram geradas.

`scripts/start.sh` inicia Unbound e Redis, aguarda `healthy`, inicia Rspamd,
aguarda `healthy` e então verifica `/ready` autenticado no controller.

Verificação básica após iniciar:

```bash
podman ps --filter name=podman-rspamd
python3 - <<'PY'
import urllib.request
print("ping:", urllib.request.urlopen("http://127.0.0.1:11334/ping", timeout=5).read().decode().strip())
pw = open("/home/USER/podman-rspamd/secrets/controller-password").read().strip()  # substitua USER
req = urllib.request.Request("http://127.0.0.1:11334/ready", headers={"Password": pw})
print("ready:", urllib.request.urlopen(req, timeout=5).read().decode())
PY
```

### Perfil `stateless` (opcional explícito)

`stateless` é uma variante explícita de `deployment`; nunca vira padrão e não
migra nem apaga volumes existentes automaticamente. Mantém os limiares de
deployment (`min_learns=200`, `min_tokens=11`, `new_schema=true`), desabilita
greylist e adiciona estado em Redis: `dynconf` (`backend="redis"`, chave
`rspamd_dynconf`), `history_redis` (lista comprimida
`podman_rspamd_history_zst`, TTL 432000 s, 200 linhas; populada por mensagens
via proxy/Milter) e cache Hyperscan no Redis (`podman_rspamd_zhs:<plataforma>:<hash>`,
TTL 30 dias, carregado por `GETEX` na recriação). `/var/lib/rspamd` é tmpfs
efêmero de 64 MiB (`PodmanArgs=--mount type=tmpfs,...tmpfs-mode=0750,chown=true`,
dono `11333:11333`); RRD/estatísticas e caches `.map` locais são reconstruídos
ao iniciar, enquanto Bayes, dynconf, histórico e cache Hyperscan permanecem no
Redis persistente.

```bash
# Seleção explícita; instalações deployment/lab existentes não são alteradas
PODMAN_RSPAMD_PROFILE=stateless bash scripts/install.sh
bash scripts/start.sh

# Atualização/reinstalação preserva o perfil gravado em ~/podman-rspamd/INSTALL_PROFILE
bash scripts/install.sh
```

Nenhuma imagem, digest, lock ou `Containerfile` muda. O volume legado
`podman-rspamd-rspamd-data`, se existir, é preservado e não é montado/apagado no
perfil `stateless`.

**Marcador de perfil e troca (R05.1):** `~/podman-rspamd/INSTALL_PROFILE` é
validado estritamente (`deployment`, `lab` ou `stateless`). Marcador
inválido/ilegível, divergência marcador/Quadlet/config ou marcador ausente em
estado stateless R05/R05.1 são recusados antes de qualquer parada/remoção/alteração
com orientação de correção não destrutiva; apenas o layout legado R04.1
comprovado sem marcador é aceito explicitamente como `deployment`. Troca de
perfil exige stack parado E containers removidos (`scripts/stop.sh` e depois
`scripts/uninstall.sh` sem `--purge`, mantendo volumes/estado), seguida de
`PODMAN_RSPAMD_PROFILE=<perfil> bash scripts/install.sh` explícito. O
`install.sh` grava o marcador atomicamente após validação e faz rollback de
arquivos/unidades se a instalação falhar (volumes nunca são tocados).

**Metadados de backup/restore (R05.1):** `scripts/backup.sh` copia apenas o
volume Redis no `stateless`, grava `profile=stateless`, inclui `BACKUP_INFO.txt`
no `MANIFEST.sha256` e arquiva o marcador em `state-config-secrets.tar.gz`. O
`restore.sh` valida estritamente manifesto, metadados, inventário de volumes,
marcador e consistência de config **antes** de criar estado ou volume; aceita o
formato legado R04.1 explícito, mas recusa backups R05 antigos incompletos,
metadados/marcador corrompidos ou divergentes e arquivos extras/ausentes.
SHA-256 detecta corrupção/inconsistência quando o manifesto é confiável, mas
não é assinatura nem garantia de autenticidade contra adulteração deliberada
do backup e do manifesto. Após restaurar, o `install.sh` reutiliza o marcador,
recria Podman secrets a partir dos arquivos e substitui templates/healthchecks
pelos arquivos do projeto para o perfil (edições personalizadas restauradas em
`local.d` devem estar nos templates do projeto para serem mantidas).

**Readiness, rollback e limites:** `/ready` reflete o worker controller, não a
disponibilidade do Redis nem a saúde ponta a ponta do fluxo de e-mail. Durante
queda do Redis o Rspamd continua saudável com o último estado dinâmico em cache
e `/ready` pode continuar 200, enquanto escritas de dynconf, histórico, refresh
do cache Hyperscan e aprendizado/Bayes falham até a recuperação; monitore o
Redis separadamente e não trate `/ready` isolado como disponibilidade do
serviço. `PODMAN_RSPAMD_PROFILE=deployment` explícito faz rollback ao perfil
padrão sem apagar os dados do Redis, mas o backend local de arquivos do
`deployment` **não** aplica automaticamente overrides de dynconf, histórico ou
cache Hyperscan gravados no Redis: manter chaves no Redis é preservação física,
não rollback funcional nem migração automática. O tmpfs de 64 MiB limita o
estado local (mapas/caches grandes podem esgotá-lo); RRD/estatísticas, `.map` e
outros caches locais são efêmeros e zeram. DKIM não está configurado (se
adicionado, use armazenamento persistente/Podman secrets, nunca tmpfs).
`history_redis` usa por padrão `subject_privacy = false`, TTL de 5 dias e 200
linhas: assuntos podem ficar armazenados no Redis; revise privacidade/retenção e
defina `subject_privacy = true` se necessário. O Redis é uma instância privada
única sem limite/eviction automáticos: use instância dedicada, monitore
memória/capacidade e evite descartar chaves Bayes/dynconf/histórico. Este
projeto é validado em laboratório, mas não oferece alta disponibilidade nem
certificação de produção. O segredo do controller mantém o hash
pré-calculado (`M0`); Lupa, `mandatory`, `pbkdf` e `--lua-env` foram avaliados e
registrados em [docs/SECURITY_MODEL.md](docs/SECURITY_MODEL.md) (Lupa/M1/M2 não
adotados). Detalhes em [docs/OPERATIONS.md](docs/OPERATIONS.md) e
[docs/CONFIGURATION.md](docs/CONFIGURATION.md).

Parar sem perder dados: `bash scripts/stop.sh`. Perfil padrão: `deployment`
(defaults upstream de Bayes, greylist desabilitado até decisão de política do
MTA). O perfil `lab` é experimental e usado apenas pelos testes.

## Gerenciamento via Quadlet e systemd

```bash
systemctl --user status podman-rspamd-rspamd.service podman-rspamd-redis.service podman-rspamd-unbound.service
systemctl --user restart podman-rspamd-rspamd.service
systemctl --user stop podman-rspamd-rspamd.service podman-rspamd-redis.service podman-rspamd-unbound.service
systemctl --user daemon-reload                 # após alterar arquivos Quadlet
journalctl --user -u podman-rspamd-rspamd.service -n 100 --no-pager
```

- `[Install] WantedBy=default.target` é aplicado pelo gerador Quadlet; não
  execute `systemctl enable` nas unidades geradas. Com linger habilitado, os
  serviços de usuário iniciam no boot.
- O Rspamd usa `Wants=` (não `Requires=`) para Redis e Unbound: indisponibilidade
  de dependência não derruba o Rspamd; ele reconecta quando a dependência volta.
- Limites de recursos opcionais podem ser adicionados por drop-in systemd; veja
  [examples/quadlet-dropin/10-resource-limits.conf](examples/quadlet-dropin/10-resource-limits.conf).
- Para alterar portas publicadas, edite as linhas `PublishPort=` em
  `quadlet/podman-rspamd-rspamd.container`, reinstale (`install.sh`) e reinicie.
  Mantenha endereços de loopback; veja [Limitações e requisitos de
  segurança](#limitações-e-requisitos-de-segurança).

## Portas e protocolos

| Porta | Onde | Protocolo / finalidade | Exposição |
| --- | --- | --- | --- |
| `11332/tcp` | worker proxy do Rspamd | Milter v6 (Sendmail) para integração com MTA | Somente `127.0.0.1` |
| `11333/tcp` | worker normal do Rspamd | API HTTP de scan (`/checkv2`) | Somente `127.0.0.1` |
| `11334/tcp` | controller do Rspamd | HTTP controller/UI/API (`/ping` aberto; `/ready`, `/stat`, learn autenticados) | Somente `127.0.0.1` |
| `6379/tcp` | Redis | Protocolo Redis com `requirepass` | Somente rede interna `podman-rspamd-redis-net` (`10.222.1.2`); nunca publicada |
| `5335/tcp+udp` | Unbound | DNS recursivo + DNSSEC | Somente rede privada `10.222.0.2` |
| `53/tcp+udp` (saída) | Unbound → Internet | DNS raiz/autoritativo e consultas RBL | Saída via NAT do Podman |

## Variáveis e configurações

Referência completa: [docs/CONFIGURATION.md](docs/CONFIGURATION.md).

| Variável | Padrão | Finalidade |
| --- | --- | --- |
| `PODMAN_RSPAMD_PROFILE` | `deployment` | Perfil de configuração (`deployment` ou `lab`) instalado por `scripts/install.sh` |
| `PODMAN_RSPAMD_DIST_DIR` | `~/podman-rspamd-dist` | Diretório externo para arquivos OCI exportados/importados |
| `PODMAN_RSPAMD_BACKUP_DIR` | `~/podman-rspamd-backups` | Diretório pai padrão de `scripts/backup.sh` |
| `FORCE_REBUILD_RSPAMD` / `FORCE_REBUILD_UNBOUND` | `0` | Força rebuild em `ensure-image.sh` mesmo com a imagem fixada presente |
| `UNBOUND_ALLOW_NEW_DIGEST` | `0` | Gatilho de relock revisado apenas em `build-unbound-image.sh` |
| `PODMAN_RSPAMD_HOME` | `~/podman-rspamd` | Diretório de estado (instalador exige o padrão; testes/backup/restore podem sobrescrever) |
| `PODMAN_RSPAMD_QUADLET_DIR` | `~/.config/containers/systemd` | Diretório de destino dos Quadlets |
| `PODMAN_RSPAMD_PODMAN` | `podman` | Prefixo opcional do comando Podman com opções globais (storage isolado em testes) |

Arquivos de configuração em `config/`, instalados em `~/podman-rspamd/config/`:

- `config/rspamd/base/`: `options.inc` (DNS interno `10.222.0.2:5335`,
  `task_timeout=15s`), `worker-controller.inc` (include do segredo,
  `secure_ip`, sem inputs de arquivo/shm), `worker-normal.inc`,
  `worker-proxy.inc` (`milter = yes`), `redis.conf`.
- `config/rspamd/deployment/`: `classifier-bayes.conf` (`min_learns=200`,
  `min_tokens=11`, `new_schema=true`) e `greylist.conf` (`enabled=false`,
  decisão de política do MTA documentada).
- `config/rspamd/lab/`: overrides experimentais usados apenas pelos testes
  (`min_learns=1`, greylist desabilitado). Nunca selecione o perfil `lab` em
  produção.
- `config/unbound/unbound.conf`: embutido na imagem Unbound travada (recursivo,
  validador DNSSEC, sem forwarders, acesso apenas `10.222.0.0/24`).

`scripts/install.sh` substitui as cópias de runtime em `local.d` e
`healthchecks` a cada execução; mantenha personalizações em
`config/rspamd/deployment/` de um fork (ou faça backup) antes de reinstalar.
Teste alterações com:

```bash
podman exec podman-rspamd-rspamd rspamadm configtest
python3 tests/sanitized_config.py     # campos em allow-list, senhas redigidas
```

Nunca publique `rspamadm configdump` bruto: ele expõe a senha do Redis.

## Geração segura de segredos

Nenhuma credencial é predefinida ou armazenada neste repositório.
`scripts/install.sh` cria:

| Arquivo local (`~/podman-rspamd/secrets/`, `0700`) | Modo | Podman secret | Conteúdo |
| --- | --- | --- | --- |
| `controller-password` | `0600` | `podman-rspamd-controller-auth` | 48 caracteres hex de `secrets.token_hex(24)`, transformados em hash dentro da imagem fixada com `rspamadm pw`; o secret guarda `password = "<hash PBKDF2>";` |
| `redis-password` | `0600` | `podman-rspamd-redis-server-auth` e `podman-rspamd-redis-client-auth` | 48 caracteres hex; secret servidor guarda `requirepass <senha>` e o cliente `password = "<senha>";` |

Alternativa manual de geração (nunca faça commit):

```bash
install -d -m 0700 ~/podman-rspamd/secrets
(umask 077; python3 -c 'import secrets; print(secrets.token_hex(24))' > ~/podman-rspamd/secrets/redis-password)
(umask 077; python3 -c 'import secrets; print(secrets.token_hex(24))' > ~/podman-rspamd/secrets/controller-password)
chmod 0600 ~/podman-rspamd/secrets/*-password
```

O instalador reutiliza arquivos e Podman secrets existentes. Passos de rotação
em [docs/CONFIGURATION.md](docs/CONFIGURATION.md). O arquivo da senha do
controller é lido por `scripts/start.sh`, `tests/http_checks.py` e
`config/healthchecks/rspamd-readiness.py` sem imprimir nem passar o valor em
argumentos de processo.

## Persistência

| Recurso | Tipo | Montagem | Dono / modo | Conteúdo |
| --- | --- | --- | --- | --- |
| `podman-rspamd-rspamd-data` | volume nomeado Podman (somente `deployment`/`lab`) | `/var/lib/rspamd` | `11333:11333` `0750` | estado local, RRD, dynconf JSON (file backend) e cache de mapas |
| (nenhum no `stateless`) | tmpfs efêmero | `/var/lib/rspamd` | `11333:11333` `0750` | RRD/estatísticas, cache `.map` e socket; perdidos/reconstruídos na recriação |
| `podman-rspamd-redis-data` | volume nomeado Podman | `/data` | `999:999` `0755` | AOF/RDB do Redis (Bayes, dynconf, histórico e cache Hyperscan no `stateless`) |
| `~/podman-rspamd/config` | diretório do host (FS Linux nativo) | bind mounts somente leitura | `0755`/`0644` | `local.d` e healthchecks |
| `~/podman-rspamd/secrets` | diretório do host | apenas via Podman secrets | `0700`/`0600` | credenciais geradas |

Os volumes sobrevivem a `scripts/stop.sh`, `systemctl --user stop`, recriação de
containers e `scripts/uninstall.sh` (sem `--purge`). O teste isolado comprova
que um marcador sintético em `/var/lib/rspamd`, uma chave Redis e o estado Bayes
sobrevivem à remoção/recriação dos containers. Nunca armazene dados de runtime em
`/mnt/c` ou outras montagens Windows. Não use `podman system prune/reset`.

## Backup e restauração

`scripts/backup.sh` e `scripts/restore.sh` implementam um fluxo consistente,
testado com recursos descartáveis. Backups contêm segredos locais: mantenha-os
privados (`0700`/`0600`), criptografados em repouso e fora do Git.

```bash
# Backup (stack parado; backup.sh recusa containers em execução)
bash scripts/stop.sh
bash scripts/backup.sh                                   # -> ~/podman-rspamd-backups/backup-<UTC>
# ou: bash scripts/backup.sh --output /diretorio/backup-seguro

# Restauração em ambiente limpo (verifica checksums, volumes, config e segredos)
bash scripts/uninstall.sh --purge
bash scripts/restore.sh --from /diretorio/backup-seguro
bash scripts/install.sh
bash scripts/start.sh
```

O diretório de backup contém `podman-rspamd-redis-data.tar`, mais
`podman-rspamd-rspamd-data.tar` para `deployment`/`lab` (não para `stateless`),
`state-config-secrets.tar.gz` (config, secrets e `INSTALL_PROFILE`),
`BACKUP_INFO.txt` (`backup_format=R05_1`, `profile=`, inventário exato
`volumes=`) e `MANIFEST.sha256`, que cobre todos os arquivos obrigatórios
incluindo o próprio `BACKUP_INFO.txt`. O `restore.sh` valida sintaxe/checksums
do manifesto e cobertura exata de arquivos, metadados/perfil/inventário de
volumes, marcador no arquivo e consistência config/perfil **antes** de criar
qualquer diretório de estado ou volume; restaura apenas volumes e marcador do
perfil; recusa sobrescrever containers, volumes, Quadlets ou estado existentes;
restaura modos (`0755` diretórios de config, `0644` arquivos, `0755`
healthchecks, `0700`/`0600` segredos) e corrige apenas a raiz de cada volume no
user namespace rootless (`podman unshare chown 11333:11333 … && chmod 0750`;
`999:999` e `0755` no Redis), pois `podman volume import` não preserva dono/modo
da raiz do volume. Backups legados R04.1 genuínos (sem metadados de perfil,
dois volumes legados, sem marcador) são aceitos explicitamente e restaurados
como `deployment`; backups R05 antigos com `BACKUP_INFO.txt` fora do manifesto,
arquivos extras/ausentes ou perfil/marcador/config divergentes são recusados
com orientação de recuperação não destrutiva. Após a restauração, o
`install.sh` preserva secrets e marcador restaurados, mas re-copia templates e
healthchecks do projeto para o perfil, substituindo edições personalizadas em
`local.d` (que devem estar nos templates do projeto). SHA-256 detecta corrupção
acidental/inconsistência com manifesto confiável, mas não é assinatura/MAC:
mantenha backups criptografados/privados e não dependa só de SHA-256 como prova
de autenticidade contra adulteração deliberada. Detalhes em
[docs/OPERATIONS.md](docs/OPERATIONS.md).

## Atualização

Não há atualização automática. Para atualizar Rspamd, Redis, Unbound ou a
configuração:

1. Use uma nova revisão revisada com Containerfile/digests atualizados, imagem
   reconstruída, locks e Quadlets atualizados e documentação revisada
   ([docs/IMAGES.md](docs/IMAGES.md)).
2. Execute checagens estáticas, de Quadlet e a bateria isolada completa;
   registre digests e Image IDs antigos/novos.
3. No host: `scripts/stop.sh` → `scripts/backup.sh` → implante a nova revisão →
   `scripts/build-rspamd-image.sh` (ou importe o arquivo revisado) →
   `scripts/install.sh` → `scripts/start.sh` → verifique `/ping`, `/ready`, scan
   benigno, GTUBE e Milter.
4. Rollback: volte à revisão anterior (os locks fixam os digests antigos) e,
   se os dados mudaram, restaure o backup pré-atualização em ambiente limpo.

## Exportação e importação OCI

Arquivos OCI são distribuídos separadamente do Git e nunca armazenados dentro
da árvore (`scripts/export-image.sh` recusa gravar ali). Exportações **devem**
usar `podman save --format oci-archive --uncompressed`: o save padrão recomprime
camadas para gzip, reescreve o manifesto e quebra o pin por digest. Arquivos
comprimidos são rejeitados fail-closed. Procedimento completo em
[docs/OCI_DISTRIBUTION.md](docs/OCI_DISTRIBUTION.md).

```bash
# Exportar (destino padrão: ~/podman-rspamd-dist/; ou --output /caminho/externo/arquivo.tar)
bash scripts/export-image.sh --image rspamd
bash scripts/export-image.sh --image unbound

# Conferir sidecar e conteúdo OCI estático contra os locks
sha256sum -c ~/podman-rspamd-dist/podman-rspamd_4.3.5-r04_oci.tar.sha256
python3 scripts/oci-archive-check.py \
  --archive ~/podman-rspamd-dist/podman-rspamd_4.3.5-r04_oci.tar \
  --lock images/rspamd/image.lock

# Importar no host de destino (storage padrão, antes de install.sh)
bash scripts/import-image.sh --image rspamd --archive /caminho/podman-rspamd_4.3.5-r04_oci.tar
bash scripts/import-image.sh --image unbound --archive /caminho/unbound_1.26.3-deb13u1-r02_oci.tar
bash scripts/verify-image.sh --image rspamd
bash scripts/verify-image.sh --image unbound

# Importação isolada para validação (não toca storage/containers padrão)
bash scripts/import-image.sh --image rspamd --isolated /tmp/podman-rspamd-iso \
  --archive /caminho/podman-rspamd_4.3.5-r04_oci.tar
```

**Publicação futura (não executada):** o repositório documenta a publicação
manual via GitHub Releases (anexar `.tar` + `.sha256` com comandos de
verificação) e via GitHub Container Registry usando os labels
`org.opencontainers.image.source`/`.licenses` (`podman tag`/`podman push`
manuais após aprovação). Nenhum release, tag, login em registry ou push foi
realizado nesta revisão; veja [docs/OCI_DISTRIBUTION.md](docs/OCI_DISTRIBUTION.md).

## Desinstalação

```bash
# Remove unidades, containers, Podman secrets e rede; MANTÉM volumes nomeados e ~/podman-rspamd
bash scripts/uninstall.sh

# Também remove volumes nomeados e ~/podman-rspamd (faça backup antes se necessário)
bash scripts/uninstall.sh --purge
```

As imagens são mantidas e nenhum prune/reset é executado; o script imprime os
comandos exatos de `podman rmi`. Veja [docs/OPERATIONS.md](docs/OPERATIONS.md).

## Testes

Todos os testes usam mensagens sintéticas (domínios `.invalid`, IPs de
documentação) e recursos isolados descartáveis; nunca alteram o storage padrão
do Podman nem imprimem segredos.

```bash
# Validação estática (sintaxe shell/Python, política do Containerfile, links internos, auditoria da árvore)
bash tests/static_checks.sh

# Links da documentação incluindo URLs externas (requer rede)
python3 tests/check_docs.py --online

# Geração de Quadlets com o gerador real do Podman + systemd-analyze verify (diretório temporário)
bash tests/check_quadlets.sh

# Bateria isolada completa (requer o arquivo OCI externo do Unbound e rede)
bash tests/isolated_e2e.sh --unbound-archive /caminho/unbound_1.26.3-deb13u1-r02_oci.tar

# Perfil padrão deployment em storage isolado (min_learns=200; sem reduzir limites)
bash tests/deployment_profile_e2e.sh --unbound-archive /caminho/unbound_1.26.3-deb13u1-r02_oci.tar

# Teste standalone do comando documentado (porta de loopback 11334)
bash tests/standalone_smoke.sh

# E2E real com Quadlet + systemd --user do perfil stateless/rollback (SOMENTE usuário de teste descartável)
PODMAN_RSPAMD_ALLOW_HOME_QUADLET_TEST=1 bash tests/stateless_e2e.sh

# Testes de segurança com stubs (não-root, HOME temporário isolado, sem rede/storage Podman):
# C1 preflight fail-closed/cleanup por ownership + C2/C3 perfil/marcador/backup/restore
bash tests/stateless_preflight_tests.sh
bash tests/profile_backup_tests.sh
bash tests/r06_network_tests.sh

# Sonda R06 somente leitura de um stack em execução (rede interna/rotas/
# ausência de saída externa/alias e autenticação do Redis/persistência AOF)
bash tests/redis_isolation_probe.sh
```

As baterias isoladas usam storage Podman próprio (`--root/--runroot`), redes
`podman-rspamd-net` (`10.222.0.0/24`) e interna `podman-rspamd-redis-net`
(`10.222.1.0/24`), estado temporário e portas de loopback
`28132-28134`, e fotografam o storage padrão antes/depois. Cobrem build +
verificação do lock, base Debian, Rspamd 4.3.5, metadados OCI e identidade de
camadas/runtime com a base oficial, execução rootless, privilégios e
capabilities, autenticação Redis/Bayes, Unbound/DNSSEC/RBL (14/14),
HTTP/Milter/GTUBE, persistência, backup/restauração, exportação/importação OCI e
rejeição de arquivo comprimido. `tests/isolated_e2e.sh` usa o perfil `lab`
(somente testes); `tests/deployment_profile_e2e.sh` homologa o perfil padrão
`deployment` (`min_learns=200`, `min_tokens=11`, greylist desabilitado conforme
documentado, `q1` recusada). Detalhes e sondas individuais:
[tests/README.md](tests/README.md). A proposta de CI somente validação em
`examples/ci/` **não está habilitada** e não publica nada.

## Resolução de problemas

| Sintoma | Resolução |
| --- | --- |
| Porta `11332-11334` em uso | Pare o processo conflitante; `ss -H -ltn 'sport = :11334'` identifica. Reexecutar `install.sh` com este stack rodando é tratado como atualização. |
| `Podman rootless=true is required` | Execute como usuário sem privilégios com Podman rootless; não use `sudo`. |
| `systemd --user is not reachable` | Habilite sessão de usuário/linger (`loginctl enable-linger "$USER"`), garanta `dbus-user-session`; no WSL configure `systemd=true` em `/etc/wsl.conf`. |
| `podman-rspamd image verified ... != lock` | A imagem local difere de `images/rspamd/image.lock`; reconstrua com os insumos/ferramenta fixados ou importe o arquivo aprovado. O build também pode falhar fechado se a base oficial foi baixada antes por tag (`rspamd/rspamd:4.3.5`) no mesmo storage, pois o Buildah passa a registrar a tag em `org.opencontainers.image.base.name`; construa em storage rootless limpo com a base baixada por digest (ex.: `XDG_DATA_HOME` separado) ou importe o arquivo travado. Nunca edite o lock. |
| Imagem importada com digest diferente / pin não resolve | O arquivo provavelmente foi exportado sem `--uncompressed`. Reexporte com `scripts/export-image.sh` e valide com `oci-archive-check.py`. |
| `/ready` retorna 401 ou 429 | 401: senha errada no secret ou `local.d` ilegível (diretórios `0755`, arquivos `0644`). 429: throttling após falhas de autenticação; aguarde e tente com a senha correta. |
| `permission denied` ao ler `/etc/rspamd/local.d` | Diretório bind-mounted sem permissão de leitura/execução para UID 11333; restaure `0755` em diretórios e `0644` em arquivos. |
| Sem símbolos DNS/RBL ou resultados `*_BLOCKED` | Verifique saúde do Unbound e saída UDP/TCP 53; teste `tests/rbl_dns_checks.py` no netns rootless. Test points públicos de RBL podem ser bloqueados pelo provedor. |
| Redis `NOAUTH` ou Bayes sem funcionar | Secrets servidor/cliente do Redis divergentes; rotacione/recrie os segredos de forma limpa ([docs/CONFIGURATION.md](docs/CONFIGURATION.md)). |
| Aviso `vm.overcommit_memory` no Redis | Ajuste do kernel do host; não alterado pelo projeto. Avalie `vm.overcommit_memory=1` em VM conforme a política da plataforma. |
| `11332` recusa HTTP | Esperado: a porta proxy fala apenas Milter; use `11333/checkv2` para scans HTTP. |
| Testes falham ao baixar imagens / checagens DNS | Downloads exigem acesso a `docker.io`; testes DNSSEC/RBL exigem DNS de saída e acesso aos test points públicos. |

Runbooks detalhados: [docs/OPERATIONS.md](docs/OPERATIONS.md).

## Limitações e requisitos de segurança

- Somente Podman rootless com systemd/cgroup v2; sem Docker, Compose ou
  containers privilegiados. Leia [SECURITY.md](SECURITY.md) e
  [docs/SECURITY_MODEL.md](docs/SECURITY_MODEL.md) antes de implantar.
- Os endpoints padrão **não têm TLS**: Milter/HTTP/controller são texto claro em
  loopback. Loopback é acessível por outros usuários/processos locais; não
  publique as portas em interfaces externas sem proxy TLS autenticado ou túnel
  e revisão de firewall.
- `/ping` do controller é intencionalmente sem autenticação; os demais endpoints
  exigem a senha gerada (a senha padrão upstream `q1` nunca é carregada;
  `secure_ip` não confia em loopback).
- Redis 8.x tem tri-licença upstream (AGPLv3/RSALv2/SSPLv1); valide o
  licenciamento para seu uso. Este repositório não redistribui binários Redis.
- O perfil `lab` (`min_learns=1`, greylist desabilitado) é apenas para testes. O
  perfil `deployment` usa padrões upstream de Bayes e desabilita greylist por
  padrão; revise ambos para seu ambiente de correio. Greylist/autolearn/expiry e
  `task_timeout` devem ser ajustados aos timeouts do seu MTA.
- O Rspamd pode baixar mapas online via HTTPS (comportamento upstream); revise
  egress/privacy. O Unbound tem log de consultas/respostas habilitado para
  observabilidade; revise retenção/privacidade em produção.
- WSL2 funciona com systemd habilitado, mas não é plataforma 24×7; VMs de
  produção devem validar boot/network-online separadamente.
- Rebuilds do Unbound não são reprodutíveis bit a bit; implante a imagem
  travada ou seu arquivo OCI. Atualizações de imagem exigem relock revisado e
  testes completos.
- Testes DNS/RBL dependem de DNS externo e test points públicos; redes
  restritas podem exigir arranjo dedicado de DNS/RBL em produção.
- **Limites do isolamento de rede do Redis (R06):** `Internal=true` remove a
  rota/NAT externa da rede do Redis, mas **não é isolamento absoluto**; host
  privilegiado, o usuário rootless/socket Podman, workload autorizado na rede
  interna ou Rspamd atuando como proxy/forwarder (o Rspamd fica intencionalmente
  com duas redes para DNS/saída) ainda podem mover tráfego. R06 é hardening
  preventivo sem alegação de CVE, mantém imagens/locks inalterados e exige
  verificar `10.222.1.0/24` contra rotas de host/VPN em produção antes do
  deploy (não assuma que a subnet do laboratório está livre em produção).
  Migração e rollback usam a sequência parada/backup/uninstall(sem purge)/
  install; não há promessa de migração a quente. Veja
  [docs/NETWORK_ISOLATION.md](docs/NETWORK_ISOLATION.md).
- **Limitações do `stateless` (R05.1):** `/var/lib/rspamd` é tmpfs
  efêmero de 64 MiB, então gráficos RRD/estatísticas e caches locais
  `.map`/compilados zeram na recriação do container (reconstruídos ao iniciar;
  não migram para Redis) e mapas locais grandes podem esgotar os 64 MiB. O
  Redis é uma instância privada única sem `maxmemory`/eviction automáticos; se
  compartilhado/limitado, configure memória/capacidade com cuidado ou use
  instância dedicada, nunca descartando Bayes/dynconf/histórico. `/ready`
  verifica apenas o worker controller (não o Redis): quedas do Redis deixam o
  Rspamd saudável com estado dinâmico em cache e falham escritas de
  dynconf/histórico/refresh Hyperscan/aprendizado até recuperar; monitore o
  Redis separadamente. `history_redis` usa por padrão `subject_privacy=false`,
  `expire=432000` (5 dias) e `nrows=200`; revise privacidade de assuntos e TTL.
  DKIM não está configurado. Rollback para `deployment` mantém chaves no Redis
  fisicamente, mas não aplica overrides/histórico Redis ao backend local. Não há
  alegação de alta disponibilidade/certificação de produção. O segredo do
  controller mantém o hash pré-calculado do baseline (`M0`); Lupa/`mandatory`/
  `pbkdf`/`--lua-env` foram avaliados em `docs/SECURITY_MODEL.md` (hash
  pré-calculado mantido porque segredos com senha em claro enfraquecem a
  proteção em repouso; Lupa/M1/M2 não adotados). A publicação do repositório
  continua manual.

## Licenciamento e créditos

- **Conteúdo próprio do repositório:** scripts, templates de configuração,
  unidades Quadlet, testes, documentação e diagramas são licenciados sob Apache
  License 2.0 — veja [LICENSE](LICENSE) e [NOTICE](NOTICE). O arquivo `LICENSE`
  preexistente é preservado sem alteração. Essa licença não relicencia
  componentes de terceiros.
- **Componentes upstream (não relicenciados):** Rspamd (Apache-2.0; modelo de
  idioma FastText embutido CC BY-SA 3.0; pacotes da base Debian), Redis
  (tri-licença 8.x AGPLv3/RSALv2/SSPLv1, container separado, não
  redistribuído), Unbound (BSD-3-Clause, NLnet Labs; pacotes Debian), Debian
  (diversas licenças DFSG), Podman/Buildah/PodmanHello (Apache-2.0), Podlet
  (MPL-2.0, apenas convenções consultadas, sem cópia de código), OCI
  image-spec (Apache-2.0, convenções de anotações/labels).
- **Labels da imagem × licenças upstream:** o label
  `org.opencontainers.image.licenses=Apache-2.0` da imagem derivada identifica
  apenas a contribuição/metadados próprios do projeto; as camadas de runtime
  contêm Rspamd, o modelo FastText (CC BY-SA 3.0) e pacotes Debian sob suas
  próprias licenças. O arquivo OCI do Unbound contém Unbound (BSD-3-Clause) e
  pacotes Debian.
- **Condição para publicação de binários:** nenhuma imagem, arquivo OCI,
  pacote ou release é publicado nesta revisão. A publicação de binários fica
  condicionada à validação e ao cumprimento das obrigações de redistribuição
  upstream (veja [NOTICE](NOTICE) e
  [docs/OCI_DISTRIBUTION.md](docs/OCI_DISTRIBUTION.md)).
- **Referências:** [docs/SOURCES.md](docs/SOURCES.md) lista os projetos e
  especificações consultados. Nenhum código ou asset desses projetos foi
  copiado para este repositório.

## Documentação

- [docs/ARCHITECTURE.md](docs/ARCHITECTURE.md) - topologia, unidades, modelo de saúde, fluxos e diagramas
- [docs/NETWORK_ISOLATION.md](docs/NETWORK_ISOLATION.md) - R06: rede interna do Redis, decisão de subnet, preflight fail-closed, migração/rollback e limitações
- [docs/CONFIGURATION.md](docs/CONFIGURATION.md) - perfis, portas, variáveis de ambiente, segredos e rotação
- [docs/IMAGES.md](docs/IMAGES.md) — identidades de imagem, oficial × derivada, locks, reprodutibilidade e política de atualização
- [docs/OCI_DISTRIBUTION.md](docs/OCI_DISTRIBUTION.md) — exportação/importação, validação, regras fail-closed e publicação manual futura
- [docs/OPERATIONS.md](docs/OPERATIONS.md) — instalação, ciclo de vida, backup/restauração, atualização, desinstalação e troubleshooting
- [docs/SECURITY_MODEL.md](docs/SECURITY_MODEL.md) — fronteiras de confiança, controles e riscos residuais
- [docs/SOURCES.md](docs/SOURCES.md) — referências upstream e como foram usadas
- [tests/README.md](tests/README.md) — suítes, sondas e detalhes da bateria isolada
- [config/README.md](config/README.md), [quadlet/README.md](quadlet/README.md), [images/unbound/README.md](images/unbound/README.md), [images/README.md](images/README.md)
- [CONTRIBUTING.md](CONTRIBUTING.md), [SECURITY.md](SECURITY.md), [AGENTS.md](AGENTS.md), [CHANGELOG.md](CHANGELOG.md)
- [README.md](README.md) — documentação em inglês
