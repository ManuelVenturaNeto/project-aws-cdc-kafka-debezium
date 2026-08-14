# 02-images

Segunda camada. Ela **constrói as quatro imagens Docker e publica no ECR** que a camada 01 criou vazio.

Não cria nada na AWS além dos objetos dentro dos repositórios ECR. Não toca no Kubernetes.

```
services/kafka/Dockerfile           --build--> ECR: project-cdc/kafka:v1
services/kafka-connect/Dockerfile   --build--> ECR: project-cdc/kafka-connect:v1
services/delta-writer/Dockerfile    --build--> ECR: project-cdc/delta-writer:v1
services/data-generator/Dockerfile  --build--> ECR: project-cdc/data-generator:v1
```

## Por que Terraform para construir imagem?

Vale ser honesto: **não é o lugar mais comum.** Normalmente quem constrói imagem é um pipeline de CI (GitHub Actions, GitLab CI), e o Terraform só consome a referência pronta.

Usar Terraform aqui tem um ganho e um custo.

O ganho: um único fluxo de trabalho. Você roda `terraform apply` três vezes e tem tudo de pé, sem precisar de CI configurado, sem `make`, sem script de shell paralelo ao Terraform. Para um projeto de estudo local, isso reduz bastante o atrito.

O custo: o Terraform passa a depender de um daemon Docker na sua máquina, e o "state" de uma imagem é um conceito escorregadio — o Terraform sabe que construiu, mas não sabe se o conteúdo do `Dockerfile` mudou a menos que você diga (é o que os `triggers` fazem).

Se este projeto virasse produção, esta camada sairia e daria lugar a um pipeline.

---

## Pré-requisitos

**Um daemon Docker rodando localmente.** O provider `kreuzwerker/docker` conversa com o socket do Docker; ele não constrói nada na nuvem.

```bash
docker info
```

Se der `Cannot connect to the Docker daemon`, nada nesta camada funciona.

**A camada 01 aplicada.** É ela que cria os repositórios ECR cujas URLs esta camada lê.

---

## Ordem de execução

```
NÍVEL 0
  data.terraform_remote_state.infra      le o state da camada 01
  data.aws_ecr_authorization_token.this  pede credencial temporaria do ECR

NÍVEL 1
  docker_image.this["kafka"]             build local
  docker_image.this["kafka-connect"]     build local
  docker_image.this["delta-writer"]      build local
  docker_image.this["data-generator"]    build local
        (os quatro em paralelo)

NÍVEL 2
  docker_registry_image.this[...]        push para o ECR
```

A dependência entre build e push é **implícita**: `docker_registry_image` faz `for_each` sobre `docker_image.this`, então cada push espera seu build. Não é preciso `depends_on`.

Os quatro builds rodam em paralelo. O Docker serializa parte disso internamente, mas camadas em cache são reaproveitadas.

**Tempo típico:** primeira execução ~5 min (baixa as imagens base, compila o Go, instala as dependências Python). Execuções seguintes, segundos, se nada mudou.

---

## Ordem de destruição

```
cd 03-platform  && terraform destroy
cd 02-images    && terraform destroy
cd 01-infra     && terraform destroy
```

Destruir esta camada:

1. remove as imagens **do ECR** (porque `keep_remotely = false`);
2. remove as imagens **do Docker local** (porque `force_remove = true`).

Se você destruir a 02 com a 03 ainda de pé, os pods continuam rodando (a imagem já está baixada no node), mas qualquer pod novo ou reinício falha com `ImagePullBackOff`. Por isso a ordem.

**Nota:** mesmo que esta camada não seja destruída, o `force_delete = true` nos repositórios ECR da camada 01 garante que nada fica órfão no destroy final. A limpeza aqui é para não deixar lixo no meio do caminho.

---

## Como rodar

```bash
cd terraform/02-images

terraform init
terraform apply
```

Conferir o que foi publicado:

```bash
aws ecr list-images --repository-name project-cdc/kafka
```

---

# Arquivo por arquivo

## `versions.tf`

```hcl
required_providers {
  aws    = { source = "hashicorp/aws",      version = "~> 6.0" }
  docker = { source = "kreuzwerker/docker", version = "~> 4.0" }
}
```

**Dois providers.** O `aws` serve só para pedir o token de autenticação do ECR. Todo o trabalho pesado é do `docker`.

**`kreuzwerker/docker`** não é da HashiCorp — é mantido pela comunidade. Repare que o `source` tem um namespace diferente de `hashicorp/`. Isso é normal no Registry do Terraform, mas vale saber: providers de terceiros têm ciclo de vida próprio e podem ficar sem manutenção.

```hcl
provider "docker" {
  registry_auth {
    address  = data.aws_ecr_authorization_token.this.proxy_endpoint
    username = data.aws_ecr_authorization_token.this.user_name
    password = data.aws_ecr_authorization_token.this.password
  }
}
```

Isto é o equivalente declarativo de:

```bash
aws ecr get-login-password | docker login --username AWS --password-stdin <conta>.dkr.ecr.us-east-1.amazonaws.com
```

O ECR não aceita usuário e senha fixos. Ele emite um **token temporário**, válido por **12 horas**, obtido com suas credenciais IAM. O `username` é sempre a string literal `AWS`; a senha é o token.

**`proxy_endpoint`** é a URL do registry com o prefixo `https://`. O provider usa isso para saber a qual registry aquele par de credenciais se aplica — você poderia ter vários blocos `registry_auth` para registries diferentes.

**Falha:** se um `apply` demorar mais de 12 horas (não acontece aqui) ou se o state guardar um token velho, o push falha com `no basic auth credentials`. A solução é rodar de novo — o `data source` busca um token novo a cada execução.

### Não está no código

**`host`** — por padrão o provider usa `unix:///var/run/docker.sock`. Para apontar para um daemon remoto: `host = "tcp://192.168.1.10:2376"`.

**`ssh_opts`** — para construir num host remoto via SSH, útil quando sua máquina é ARM e você quer construir em x86 de verdade.

---

## `shared.tf` e `terraform.tfvars`

Symlinks para os arquivos reais em `terraform/`, os mesmos usados pelas outras camadas:

```
terraform/
├── shared.tf                    <- arquivo real: as declaracoes
├── terraform.tfvars             <- arquivo real: os valores
├── 01-infra/
│   ├── shared.tf         -> ../shared.tf
│   └── terraform.tfvars  -> ../terraform.tfvars
├── 02-images/
│   ├── shared.tf         -> ../shared.tf
│   └── terraform.tfvars  -> ../terraform.tfvars
└── 03-platform/
    ├── shared.tf         -> ../shared.tf
    └── terraform.tfvars  -> ../terraform.tfvars
```

Cada diretório Terraform só enxerga arquivos `.tf` do próprio diretório — não há herança entre
pastas irmãs. O symlink dá a declaração a cada camada sem duplicar o conteúdo.

O nome `terraform.tfvars` é carregado automaticamente pelo Terraform a partir do diretório de
trabalho, o que dispensa o `-var-file`.

Esta camada usa apenas `region`, `name_prefix` e `image_tag`. As outras três variáveis são
declaradas e não usadas — o que é válido em Terraform e não gera aviso. É justamente isso que
permite um arquivo único servir às três camadas.

## `variables.tf`

### `build_platform` — default `"linux/amd64"`

**Esta variável evita a falha mais irritante do projeto.**

Imagem Docker é compilada para uma arquitetura de CPU específica. Por padrão, o `docker build` produz uma imagem para a arquitetura **da máquina que constrói**.

Se você estiver num Mac com chip M1/M2/M3/M4, ou em qualquer máquina ARM, o build gera `linux/arm64`. Os nodes do EKS são `AL2023_x86_64_STANDARD`, ou seja, `linux/amd64`.

O resultado é que a imagem sobe para o ECR sem erro, o pod é agendado sem erro, e o container morre imediatamente com:

```
exec /usr/local/bin/insert: exec format error
```

O erro não menciona arquitetura. Você fica olhando para o Dockerfile procurando um caminho errado.

Forçar `platform = "linux/amd64"` resolve — o Docker usa emulação (QEMU) para construir. O custo é build mais lento em máquina ARM, especialmente para o Go e para a compilação de wheels Python.

**Se você migrar os nodes para Graviton** (`m6g.large` + `AL2023_ARM_64_STANDARD`), mude esta variável para `linux/arm64`. As duas coisas precisam casar.

### `keep_images_on_destroy` — default `false`

Controla o `keep_remotely` do push.

- `false` — `terraform destroy` **apaga as imagens do ECR**. Destroy limpo.
- `true` — as imagens ficam. Útil se você quiser destruir esta camada sem perder o que já publicou.

O default é `false` porque o objetivo declarado é que `destroy` não deixe nada para trás.

---

## `data.tf`

```hcl
data "terraform_remote_state" "infra" {
  backend = "local"

  config = {
    path = var.infra_state_path
  }
}
```

**`terraform_remote_state`** lê os *outputs* de outro state. É o canal oficial entre camadas.

O nome confunde: o "remote" quer dizer *de outro state*, não *num servidor remoto*. Com `backend = "local"` e um `path`, ele abre o arquivo `terraform.tfstate` da camada 01, que está na pasta ao lado. O default de `infra_state_path` é `../01-infra/terraform.tfstate` — por isso esta camada só funciona se a 01 já tiver sido aplicada: sem o `apply`, o arquivo não existe.

Ponto importante: ele lê **apenas os outputs**, não o state inteiro. Se um valor não estiver declarado em `outputs.tf` da camada 01, ele não existe aqui. É por isso que aquele arquivo é tão detalhado.

Isso também explica por que perder o state da camada 01 é grave: além de deixar recursos órfãos na AWS, quebra as camadas seguintes, que ficam sem saber onde publicar.

```hcl
data "aws_ecr_authorization_token" "this" {}
```

Sem argumentos — pega o token da conta e região atuais do provider `aws`. É executado a cada `plan`/`apply`, sempre devolvendo um token fresco.

```hcl
locals {
  infra           = data.terraform_remote_state.infra.outputs
  repository_urls = local.infra.ecr_repository_urls
}
```

Apelidos para encurtar. `local.infra.db_host` lê melhor que `data.terraform_remote_state.infra.outputs.db_host`.

### O mapa de imagens

```hcl
images = {
  kafka = {
    context    = abspath("${path.module}/../../services/kafka")
    dockerfile = "Dockerfile"
  }
  ...
}
```

**`path.module`** é o diretório deste código (`terraform/02-images`). **`abspath()`** converte para caminho absoluto — o provider Docker precisa disso porque o daemon pode ter um diretório de trabalho diferente.

**`context`** é o *build context*: a pasta que o Docker empacota e envia ao daemon. Tudo que o `COPY` referencia precisa estar dentro dela. É por isso que `dockerfile` é um caminho **relativo ao context** — o Dockerfile precisa estar dentro do que foi enviado.

As quatro seguem o mesmo padrão: **o context é a pasta do serviço, e o `Dockerfile` mora dentro dela**, ao lado do código.

```hcl
data-generator = {
  context    = abspath("${path.module}/../../services/data-generator")
  dockerfile = "Dockerfile"
}
```

Isso importa mais do que parece no `data-generator`: o build precisa do `go.mod`, do `go.sum` e de `cmd/`. Se o context apontasse para uma pasta que contivesse só o `Dockerfile`, o `COPY . .` não enxergaria o código-fonte e o build falharia.

A alternativa seria usar a raiz do repositório como context — mas aí o Docker empacotaria `.git`, `terraform/`, tudo. Lento e desnecessário. Manter o `Dockerfile` ao lado do código é, aliás, a convenção tanto em Go quanto em Python.

### O hash do código-fonte

```hcl
source_hashes = {
  for name, image in local.images :
  name => sha1(join("", [
    for file in sort(tolist(fileset(image.context, "**"))) :
    filesha1("${image.context}/${file}")
  ]))
}
```

Este bloco resolve um problema real: **como o Terraform sabe que precisa reconstruir?**

Ele não sabe olhar para dentro de um Dockerfile. Sem ajuda, ele veria "o recurso `docker_image` existe e o nome não mudou" e não faria nada — você editaria o `main.py`, rodaria `apply`, veria `No changes` e ficaria com a imagem velha rodando.

A expressão faz, por imagem:

1. `fileset(context, "**")` — lista **todos** os arquivos, recursivamente
2. `sort(tolist(...))` — ordena, para que a mesma pasta produza sempre o mesmo resultado
3. `filesha1(...)` — hash de cada arquivo
4. `join` + `sha1` — combina tudo num hash só

Qualquer byte alterado em qualquer arquivo muda o hash, o `trigger` muda, e o Terraform reconstrói.

**`sort()` é essencial.** A ordem de `fileset` não é garantida entre execuções; sem ordenar, o hash mudaria sozinho e você teria rebuilds fantasma a cada `plan`.

**Limitação:** o hash cobre o *context*, não a imagem base. Se a tag `apache/kafka:4.1.0` for republicada com conteúdo diferente (acontece com tags móveis como `latest`), o Terraform não percebe. Para forçar: `terraform apply -replace='docker_image.this["kafka"]'`.

---

## `images.tf`

Dois recursos, duas etapas distintas.

```hcl
resource "docker_image" "this" {
  for_each = local.images
  name     = "${local.repository_urls[each.key]}:${var.image_tag}"
}
```

**`docker_image` constrói localmente.** Ao final, a imagem existe na sua máquina — aparece em `docker images` — e nada foi enviado a lugar nenhum.

O `name` já é a referência completa do ECR porque é assim que o Docker funciona: a "tag" da imagem **é** o endereço de destino. Não existe comando de push que receba destino separado; você marca a imagem com o endereço e empurra.

```
123456789012.dkr.ecr.us-east-1.amazonaws.com/project-cdc/kafka:v1
└──────────────────── name ─────────────────────────────────┘ └┬┘
                                                              tag
```

**`force_remove = true`** — no `destroy`, remove a imagem do disco local. Sem isso, sobram gigabytes em `docker images` que só o `docker system prune` limpa.

```hcl
build {
  context    = each.value.context
  dockerfile = each.value.dockerfile
  platform   = var.build_platform
}
```

**Não há `build_args` aqui, e isso é deliberado.** O provider aceita passar valores para
instruções `ARG` do Dockerfile, mas neste projeto a versão de cada imagem base fica escrita
direto no `FROM`.

O motivo é o `triggers` logo abaixo: ele observa o `source_hash`, que é calculado a partir dos
**arquivos** do context. Com a versão dentro do Dockerfile, editá-la muda o arquivo, muda o
hash, e a reconstrução acontece sozinha. Se a versão viesse de uma variável do Terraform, seria
preciso acrescentá-la também aos `triggers` — caso contrário mudar a variável não reconstruiria
nada, e você teria um botão desconectado do fio.

Uma variável do Terraform ganharia se você precisasse construir a mesma imagem em várias
versões a partir do mesmo Dockerfile. Não é o caso.

⚠️ Se um dia usar `build_args`, saiba que **eles não servem para segredo**: o valor fica gravado
no histórico de camadas e é recuperável com `docker history`. Para segredo existe
`RUN --mount=type=secret`.

```hcl
triggers = {
  source_hash = local.source_hashes[each.key]
  image_tag   = var.image_tag
  platform    = var.build_platform
}
```

**`triggers`** é um mapa arbitrário: quando qualquer valor muda, o recurso é recriado. Os três cobrem: mudou o código, mudou a tag de destino, mudou a arquitetura alvo.

```hcl
resource "docker_registry_image" "this" {
  for_each      = docker_image.this
  name          = each.value.name
  keep_remotely = var.keep_images_on_destroy

  triggers = {
    image_id = each.value.image_id
  }
}
```

**`docker_registry_image` faz o push.** É o segundo passo.

O `for_each` sobre `docker_image.this` (o recurso, não a variável) cria a dependência implícita: cada push espera seu build terminar.

**`triggers.image_id`** — o `image_id` é o SHA do conteúdo da imagem construída. Se o build produziu bytes diferentes, o ID muda e o push acontece de novo. Se o build foi idêntico (cache), o ID é o mesmo e o Terraform pula o push. Evita empurrar as mesmas camadas repetidamente.

### ⚠️ A armadilha da tag móvel

Este é o comportamento que mais confunde quem está começando com Kubernetes.

Suponha que você edite o `main.py`, rode `terraform apply` aqui, e a imagem `delta-writer:v1` seja reconstruída e publicada. **Os pods que já estão rodando continuam com o código velho.** E se você reiniciar o pod, é bem provável que ele **continue** com o código velho.

Motivo: o `imagePullPolicy` padrão do Kubernetes é `IfNotPresent`. Como o node já tem uma imagem chamada `delta-writer:v1` em cache, ele não baixa de novo. A tag é a mesma; para o node, é a mesma imagem.

Três formas de lidar:

**1. Trocar a tag a cada publicação** (o mais correto):
```hcl
image_tag = "v2"
```

**2. `imagePullPolicy: Always`** na camada 03 — o node consulta o registry a cada criação de pod. Simples, mas gasta uma chamada ao ECR por start.

**3. Usar o digest em vez da tag** — a forma à prova de erro:
```
project-cdc/delta-writer@sha256:abc123...
```

O digest identifica o **conteúdo**, não o rótulo. É por isso que `outputs.tf` exporta `image_digests`: a camada 03 pode referenciar a imagem por digest e nunca ter ambiguidade.

Durante o desenvolvimento, a combinação prática é `imagePullPolicy: Always` + a mesma tag. Para algo mais sério, digest.

---

## `outputs.tf`

```hcl
output "image_references" {
  value = { for name, image in docker_registry_image.this : name => image.name }
}
```

Mapa consumido pela camada 03:

```hcl
{
  "kafka"          = "123.dkr.ecr.us-east-1.amazonaws.com/project-cdc/kafka:v1"
  "kafka-connect"  = "...project-cdc/kafka-connect:v1"
  "delta-writer"   = "...project-cdc/delta-writer:v1"
  "data-generator" = "...project-cdc/data-generator:v1"
}
```

Ela lê `local.images["delta-writer"]` em vez de montar a string na mão. Se a tag mudar, a camada 03 acompanha sozinha.

```hcl
output "image_digests" {
  value = { for name, image in docker_registry_image.this : name => image.sha256_digest }
}
```

O digest de cada imagem, para quem quiser referenciar por conteúdo. Ver a armadilha da tag móvel, acima.

---

# Os Dockerfiles

## `services/kafka/Dockerfile`

```dockerfile
FROM apache/kafka:4.1.0

USER root
RUN mkdir -p /var/lib/kafka/data && chown -R appuser:appuser /var/lib/kafka
USER appuser

EXPOSE 9092 9093
```

A versão fica escrita no `FROM`, e é o único lugar onde ela existe. Mudá-la altera o
arquivo, o que muda o `source_hash` e dispara a reconstrução automaticamente — o mecanismo
está explicado em "O hash do código-fonte".

**A partir do Kafka 4.0 o ZooKeeper foi removido**; só existe KRaft. Isso simplifica bastante
a camada 03: um processo, não dois. Para conferir as tags disponíveis:

```bash
curl -s 'https://hub.docker.com/v2/repositories/apache/kafka/tags?page_size=20' \
  | python3 -c 'import json,sys; [print(t["name"]) for t in json.load(sys.stdin)["results"]]'
```

Uma imagem **fina**: ela quase não muda nada da base oficial.

**Por que existir, então?** Duas razões. Primeira, uniformidade — todas as quatro imagens seguem o mesmo caminho (build → ECR), sem um fluxo especial de espelhamento. Segunda, ela cria o ponto de extensão: quando você quiser adicionar um script de entrypoint, um `server.properties` customizado ou uma ferramenta de diagnóstico, o arquivo já está lá.

**O bloco `USER root` / `chown` / `USER appuser`** é o que faz o PVC funcionar. Quando o Kubernetes monta um volume EBS, ele monta como `root`. O processo do Kafka roda como `appuser` e receberia `Permission denied` ao tentar escrever no log dir. Criar o diretório com o dono certo na imagem resolve o caso comum.

*(Na camada 03 há uma segunda proteção para isso: `fsGroup` no `securityContext` do pod, que faz o kubelet ajustar o dono do volume montado.)*

**`EXPOSE`** é **documentação**, não configuração. Ele não abre porta nenhuma e não afeta o Kubernetes em nada — o que vale é o `containerPort` no manifesto. Serve para quem lê a imagem saber o que ela escuta.

- **9092** — porta dos clientes (produtores e consumidores)
- **9093** — porta do controller KRaft (comunicação interna de metadados)

## `services/kafka-connect/Dockerfile`

```dockerfile
FROM quay.io/debezium/connect:3.1

EXPOSE 8083
```

Ainda mais fina. A imagem `quay.io/debezium/connect` **já é** o Kafka Connect com os conectores Debezium instalados.

Note que o registry é **quay.io**, não Docker Hub — a Red Hat mantém o Debezium e publica lá.

**Compatibilidade importa:** a versão do Debezium precisa casar com a do Kafka Connect embutido
e conversar com a do broker. Usar a imagem oficial resolve o primeiro par; o segundo costuma ser
tolerante, já que o protocolo do Kafka é compatível entre versões próximas.

Vale reforçar, porque é a confusão mais comum: **Debezium não é um serviço separado.** É um plugin — um conjunto de `.jar` no classpath do Kafka Connect.

```
Pod kafka-connect
└── processo Java (Kafka Connect)
    ├── /kafka/connect/debezium-connector-postgres/
    ├── /kafka/connect/debezium-connector-mysql/
    └── ...
```

Não existe pod do Debezium. Existe um pod do Connect com o plugin dentro.

**8083** é a porta da API REST do Connect. É por ela que se registra o conector, na camada 03:

```bash
curl -X POST http://kafka-connect:8083/connectors -d @connector.json
```

**Alternativa (construir a sua):** partir de `confluentinc/cp-kafka-connect` e baixar os JARs do Debezium com `confluent-hub install` ou `curl`. Dá mais controle sobre a versão de cada peça, ao custo de manter isso funcionando. Use quando precisar de plugins que a imagem do Debezium não traz.

## `services/delta-writer/Dockerfile`

```dockerfile
FROM python:3.12-slim

ENV PYTHONUNBUFFERED=1 \
    PYTHONDONTWRITEBYTECODE=1
```

**`python:3.12-slim`** — variante enxuta (~150 MB contra ~1 GB da completa). Ela remove ferramentas de build e documentação. Se alguma dependência precisar compilar código C, o build falha aqui — mas `confluent-kafka`, `deltalake` e `pyarrow` distribuem *wheels* pré-compilados para `linux/amd64`.

**`PYTHONUNBUFFERED=1`** é praticamente obrigatório em container. Sem ele, o Python bufferiza a saída padrão quando ela não é um terminal — e num pod ela nunca é. O sintoma: `kubectl logs` não mostra nada por vários minutos, e depois despeja tudo de uma vez. Pior ainda: se o processo morrer, o buffer é perdido e **você não vê o log do erro que matou o pod**.

**`PYTHONDONTWRITEBYTECODE=1`** evita gerar `.pyc`. Numa imagem que roda uma vez e é descartada, é lixo.

```dockerfile
RUN pip install --no-cache-dir uv

COPY pyproject.toml uv.lock ./
RUN uv sync --locked --no-dev

COPY main.py ./
COPY src ./src
```

**A ordem é deliberada** e é a otimização mais importante de qualquer Dockerfile.

Cada instrução vira uma camada, e o Docker reaproveita camadas enquanto nada mudou. Como
`pyproject.toml` e `uv.lock` mudam raramente e o código muda toda hora, instalar as dependências
antes de copiar o código faz a etapa lenta ficar em cache. Você edita o código e o rebuild leva
segundos.

Se fosse `COPY . .` antes do `uv sync`, qualquer alteração no código invalidaria a camada das
dependências e reinstalaria tudo.

**`uv` no lugar do `pip`** — o `uv.lock` fixa as versões exatas de toda a árvore de dependências,
e `--locked` faz o build **falhar** se o lock estiver dessincronizado do `pyproject.toml`. É o que
garante que a sua máquina e o cluster instalem exatamente os mesmos pacotes.

**`--no-dev`** pula as dependências de desenvolvimento. **`--no-cache-dir`** no `pip install uv`
impede que os pacotes baixados fiquem dentro da imagem.

```dockerfile
RUN useradd --create-home --uid 10001 writer
USER writer
```

Container roda como `root` por padrão. Se alguém escapar do processo, está como root no container — e algumas fugas para o host dependem disso.

**UID explícito (10001)** importa no Kubernetes: permite usar `runAsNonRoot: true` e `runAsUser: 10001` no `securityContext`, e o kubelet consegue verificar que não é root **antes** de iniciar o container. Com usuário sem UID fixo, ele não tem como saber.

## `data-generator/Dockerfile`

**Multi-stage build** — o padrão para linguagens compiladas.

```dockerfile
FROM golang:1.26 AS build
WORKDIR /src

COPY go.mod go.sum ./
RUN go mod download

COPY . .
```

Mesma lógica de cache: dependências antes do código.

```dockerfile
RUN CGO_ENABLED=0 GOOS=linux go build -trimpath -o /out/setup ./cmd/setup && ...
```

**`CGO_ENABLED=0`** desliga a ligação com bibliotecas C e produz um binário **estático** — sem dependência de `libc`. É isso que permite copiar o binário para uma imagem Alpine (que usa `musl`, não `glibc`) e funcionar.

Sem essa flag, o binário compilado no `golang:1.26` (Debian, glibc) daria, no Alpine:

```
exec /usr/local/bin/insert: no such file or directory
```

O erro é enganoso: o arquivo **está** lá. O que falta é o *dynamic linker* que ele espera.

**`-trimpath`** remove caminhos absolutos de compilação do binário. Torna o build reprodutível e evita vazar a estrutura de pastas da sua máquina.

Os **cinco binários** — `setup`, `seed`, `insert`, `update`, `delete` — vão para a mesma imagem. Uma imagem, cinco comandos, escolhidos por `command` no manifesto do Kubernetes. Alternativa seria cinco imagens; não compensa, já que o código-base é o mesmo.

```dockerfile
FROM alpine:3.21
RUN adduser --disabled-password --uid 10001 generator
COPY --from=build /out/ /usr/local/bin/
USER generator
ENTRYPOINT ["/usr/local/bin/insert"]
```

**`COPY --from=build`** copia do estágio anterior. **O estágio de build inteiro é descartado**: o compilador Go, o módulo cache, os fontes — nada disso vai para a imagem final.

```
golang:1.26          ~800 MB   (descartado)
alpine:3.21 + bins    ~25 MB   (o que vai para o ECR)
```

**`ENTRYPOINT` vs `CMD`:** `ENTRYPOINT` é o executável; `CMD` são os argumentos padrão. No Kubernetes, `command:` sobrescreve o `ENTRYPOINT` e `args:` sobrescreve o `CMD`. Como aqui queremos trocar o binário conforme o Job, a camada 03 usará `command`.

### `data-generator/.dockerignore`

```
.env
.env.*
!.env.example
README.md
Dockerfile
.dockerignore
```

**Este arquivo é uma medida de segurança, não uma otimização.**

Sem ele, o `COPY . .` copiaria o `data-generator/.env` — que contém `DB_PASSWORD` — **para dentro da imagem**. Ela iria para o ECR, e qualquer pessoa com permissão de leitura no repositório poderia extrair o arquivo:

```bash
docker run --rm --entrypoint cat <imagem> /src/.env
```

Pior: camadas de imagem são **imutáveis**. Apagar o arquivo numa instrução seguinte não resolve — ele continua na camada anterior, recuperável com `docker history` e `docker save`.

O `.dockerignore` impede que ele sequer entre no build context.

**Regra geral:** todo projeto com `COPY . .` precisa de `.dockerignore`. No mínimo `.env`, `.git`, `node_modules`, credenciais.

---

# O código do delta-writer

Esta camada **constrói** a imagem do delta-writer; ela não descreve o que o código faz.

O serviço tem documentação própria, muito mais detalhada, em
[`services/delta-writer/README.md`](../../services/delta-writer/README.md): explicação linha
por linha na ordem de execução, as propriedades do Kafka, o formato do evento do Debezium,
a regra do lote e as garantias de entrega.

O mesmo vale para o [`delta-otimizer`](../../services/delta-otimizer/README.md), que compacta
os arquivos pequenos que o writer produz.


# Falhas conhecidas

| Sintoma                                      | Causa                          | Correção                                       |
|---                                           |---                             |---                                             |
| `Cannot connect to the Docker daemon`        | Docker parado                  | iniciar o Docker                               |
| `no basic auth credentials`                  | token do ECR velho             | rodar de novo                                  |
| `exec format error` no pod                   | imagem ARM em node x86         | `build_platform = "linux/amd64"`               |
| `no such file or directory` (binário existe) | binário Go dinâmico no Alpine  | `CGO_ENABLED=0`                                |
| `manifest unknown`                           | tag de imagem base inexistente | conferir o `FROM` do Dockerfile                |
| `No changes` após editar código              | trigger não pegou              | conferir se o arquivo está dentro do `context` |
| Pod roda código velho                        | tag móvel + `IfNotPresent`     | trocar tag, ou `imagePullPolicy: Always`       |
| `.env` dentro da imagem                      | falta `.dockerignore`          | já configurado                                 |
| `ExpiredToken` no delta-writer               | credencial buscada uma vez só  | já resolvido: renova a cada flush              |
| `RepositoryNotFoundException`                | camada 01 não aplicada         | aplicar a 01 primeiro                          |

---

# Custo

Praticamente zero. O ECR cobra **US$ 0,10/GB/mês** de armazenamento.

| Imagem         | Tamanho aproximado |
|---             |---                 |
| kafka          | ~450 MB            |
| kafka-connect  | ~1,0 GB            |
| delta-writer   | ~400 MB            |
| data-generator | ~110 MB (medido)   |

~2,0 GB ≈ **US$ 0,20/mês**.

Sobre os 110 MB do `data-generator`: são cinco binários Go estáticos de ~15 MB cada, mais o Alpine. Binário estático embute a runtime do Go inteira — não há biblioteca compartilhada entre eles. Construir uma imagem por comando não ajudaria (mesmo total); o que reduziria é um único binário com subcomandos, ou `-ldflags="-s -w"` para remover a tabela de símbolos (~30% menor, ao custo de stack traces piores).

Transferência do ECR para o EKS na mesma região é gratuita — e o Gateway Endpoint de S3 da camada 01 evita que o download das camadas passe pelo NAT.

A `aws_ecr_lifecycle_policy` da camada 01 expira imagens sem tag após 7 dias, evitando que rebuilds sucessivos acumulem custo em silêncio.
