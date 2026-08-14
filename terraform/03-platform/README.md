# 03-platform

Terceira e última camada. Ela sobe o pipeline CDC dentro do cluster EKS criado pela camada 01, usando as imagens publicadas pela camada 02.

É a única camada que fala com o Kubernetes.

```
RDS Postgres ──WAL──> Kafka Connect ──> Kafka ──> delta-writer ──> S3 (Delta)
     ^                 (+ Debezium)      (KRaft)
     │
data-generator
```

Nenhum recurso AWS novo é criado aqui. Os únicos objetos fora do Kubernetes são o volume EBS do Kafka, que nasce em runtime pelo CSI driver.

---

## Ordem de execução

Esta camada tem uma cadeia de dependências **real**, não apenas de referência. Cada etapa precisa que a anterior esteja *funcionando*, não só criada.

```
namespace  +  storage class  +  secret (credenciais do RDS)
        │
        ▼
kafka (StatefulSet)                    wait_for_rollout = true
        │                              espera o pod ficar Ready
        ▼
kafka-connect (Deployment)             wait_for_rollout = true
        │                              espera /connectors responder
        │
        │      data-generator-setup (Job)     wait_for_completion = true
        │              cria tabelas, REPLICA IDENTITY, publication
        │                       │
        └───────────┬───────────┘
                    ▼
        debezium-register (Job)                wait_for_completion = true
                faz PUT na API do Connect
                    │
        ┌───────────┼───────────┐
        ▼                       ▼
  delta-writer          data-generator-seed (Job)
  (Deployment)                  │
                                ▼
                    data-generator-insert/update/delete
                    (Deployments, replicas = 0)
```

### Por que essa ordem exata

**Kafka antes do Connect.** O Connect cria três tópicos internos (`connect-configs`, `connect-offsets`, `connect-status`) ao iniciar. Sem broker no ar, ele entra em loop de reconexão.

**`setup` antes do conector.** O conector está configurado com `publication.autocreate.mode = "disabled"`, ou seja, ele **exige** que a publication já exista no Postgres. Quem a cria é o `cmd/setup`. Se o conector fosse registrado antes, falharia com `Publication 'dbz_publication' does not exist`.

**Conector antes do `seed`.** Esta é a ordem que faz a demonstração ficar boa. Quando o conector é registrado, ele tira um snapshot das tabelas — que nesse momento estão **vazias**. Depois o `seed` insere as linhas, e elas chegam ao Kafka como eventos `op: "c"` de verdade, não como leituras de snapshot (`op: "r"`).

Se você inverter, as 100 linhas iniciais aparecem como snapshot e você não vê o CDC acontecendo.

**`seed` antes dos geradores contínuos.** O `insert`/`update`/`delete` sorteiam linhas existentes. Sem dados, o `update` e o `delete` não têm o que fazer.

### Como o Terraform espera de verdade

Três mecanismos, e vale entender a diferença:

| Mecanismo                    | Onde                    | O que faz                                  |
|---                           |---                      |---                                         |
| `wait_for_rollout = true`    | StatefulSet, Deployment | espera todas as réplicas ficarem **Ready** |
| `wait_for_completion = true` | Job                     | espera o Job terminar com sucesso          |
| `depends_on`                 | vários                  | ordena o que não é inferível pelo código   |

`wait_for_rollout` só é útil se houver **readinessProbe**. Sem ela, o Kubernetes considera o pod pronto assim que o container inicia — e o Terraform seguiria adiante com um Kafka que ainda está formatando o disco. Por isso o Kafka tem `tcp_socket` na 9092 e o Connect tem `http_get` em `/connectors`.

O `delta-writer` e os geradores usam `wait_for_rollout = false` de propósito: eles são o fim da cadeia, e travar o `apply` esperando por eles não traz garantia nenhuma.

---

## Ordem de destruição

```bash
cd terraform/03-platform && terraform destroy
cd ../02-images          && terraform destroy
cd ../01-infra           && terraform destroy
```

Ou `make destroy` da raiz do projeto.

### O órfão que esta camada resolve

Lá na camada 01 ficou pendente o único vazamento real da arquitetura: o volume EBS do Kafka é criado em runtime pelo CSI driver, **não está no state do Terraform**, e por padrão o Kubernetes preserva PVCs quando o StatefulSet é apagado.

Duas configurações fecham isso:

```hcl
resource "kubernetes_storage_class_v1" "gp3" {
  reclaim_policy = "Delete"
}

resource "kubernetes_stateful_set_v1" "kafka" {
  spec {
    persistent_volume_claim_retention_policy {
      when_deleted = "Delete"
      when_scaled  = "Retain"
    }
  }
}
```

A cadeia fica: apagar o StatefulSet → apaga o PVC → apaga o volume EBS.

**`when_scaled = "Retain"`** é deliberadamente diferente. Reduzir réplicas de 3 para 1 **não** deve apagar o disco dos brokers removidos — isso destruiria dados de um cluster que ainda está vivo. Só a remoção do StatefulSet inteiro limpa.

Confira depois do destroy:

```bash
aws ec2 describe-volumes --filters Name=status,Values=available \
  --query 'Volumes[].{ID:VolumeId,GB:Size}' --output table
```

Vazio é o esperado.

### O que ainda exige atenção

**O replication slot no Postgres.** Destruir esta camada remove o Kafka Connect, mas o slot `debezium_slot` **continua existindo no RDS**. Enquanto ele existir e ninguém consumir, o Postgres segura WAL.

Se você destruir só a camada 03 e deixar o RDS de pé por dias, o `max_slot_wal_keep_size` da camada 01 (8 GB) é o que impede o disco de encher. Ele invalida o slot em vez de derrubar o banco.

Para limpar explicitamente:

```sql
SELECT pg_drop_replication_slot('debezium_slot');
```

Se você destruir o `01-infra` junto, o RDS some e a questão desaparece.

---

## Como rodar

```bash
cd terraform/03-platform

terraform init
terraform apply
```

Primeira execução: ~8 minutos, a maior parte esperando o Kafka formatar o volume e o Connect subir a JVM.

### Dar play na carga

Os geradores contínuos nascem com `replicas = 0`. O pipeline fica montado e quieto.

```bash
kubectl -n cdc scale deploy/data-generator-insert \
                     deploy/data-generator-update \
                     deploy/data-generator-delete --replicas=1
```

Ou, de forma versionada:

```hcl
generator_load = {
  insert = 1
  update = 1
  delete = 1
}
```

Para parar, `--replicas=0`.

### Ver o CDC funcionando

Quatro janelas, seguindo o dado pelo caminho:

```bash
# 1. o gerador escrevendo no Postgres
kubectl -n cdc logs -f deploy/data-generator-insert

# 2. os tópicos que o Debezium criou
kubectl -n cdc exec kafka-0 -- /opt/kafka/bin/kafka-topics.sh \
  --bootstrap-server localhost:9092 --list

# 3. os eventos crus chegando no Kafka
kubectl -n cdc exec kafka-0 -- /opt/kafka/bin/kafka-console-consumer.sh \
  --bootstrap-server localhost:9092 --topic cdc.public.users --from-beginning

# 4. o delta-writer gravando no S3
kubectl -n cdc logs -f deploy/delta-writer
```

E o resultado final:

```bash
aws s3 ls s3://<bucket>/cdc/cdc_public_users/ --recursive
```

Você deve ver arquivos `.parquet` e a pasta `_delta_log/` com os commits JSON.

Status do conector:

```bash
kubectl -n cdc exec deploy/kafka-connect -- \
  curl -s http://localhost:8083/connectors/postgres-cdc/status
```

`"state": "RUNNING"` nas duas chaves (`connector` e `tasks`) significa que está tudo certo.

---

# Arquivo por arquivo

## `versions.tf`

```hcl
provider "kubernetes" {
  host                   = local.infra.cluster_endpoint
  cluster_ca_certificate = base64decode(local.infra.cluster_ca_data)

  exec {
    api_version = "client.authentication.k8s.io/v1beta1"
    command     = "aws"
    args        = ["eks", "get-token", "--cluster-name", ..., "--region", ...]
  }
}
```

Três coisas acontecendo aqui.

**`host`** — o endereço da API do Kubernetes, vindo do state da camada 01. É por isso que as camadas são separadas: este valor não existe até o cluster ser criado, e o Terraform configura providers **antes** de criar recursos.

**`cluster_ca_certificate`** — o certificado da autoridade que assinou o TLS da API. Sem ele, o provider não confiaria no certificado do servidor. O `base64decode` é necessário porque o EKS entrega em base64.

**`exec`** — o mecanismo de autenticação. Em vez de guardar um token (que expira em 15 minutos), o provider **executa um comando** para obter um fresco a cada operação.

Na prática, roda:

```bash
aws eks get-token --cluster-name project-cdc-eks --region us-east-1
```

que devolve JSON com um token temporário. É o mesmo mecanismo que o seu `~/.kube/config` usa depois de `aws eks update-kubeconfig`.

**Consequência prática:** o CLI da AWS precisa estar instalado e autenticado na máquina que roda o Terraform. Se `aws sts get-caller-identity` falhar, esta camada falha com `Unauthorized`, e a mensagem não diz que o problema é o CLI.

### Não está no código

**`config_path = "~/.kube/config"`** — alternativa que usa o kubeconfig existente. Mais simples de começar, mas frágil: depende do contexto ativo do seu `kubectl`. Se você trocar de cluster com `kubectl config use-context`, o Terraform passa a aplicar no cluster errado. A configuração explícita não tem esse risco.

---

## `variables.tf`

### `kafka_storage_size` — default `"20Gi"`

Tamanho do PVC do broker. Com a carga do `data-generator` (~3,5 eventos/s, ~2 KB cada), são ~600 MB/dia. Com 7 dias de retenção, ~4 GB. Sobra bastante.

**`Gi` não é `G`.** No Kubernetes, `Gi` = gibibyte = 2³⁰ bytes; `G` = gigabyte = 10⁹. A diferença é ~7%. Use `Gi`, que é a convenção.

**Aumentar depois é possível** (a StorageClass tem `allow_volume_expansion = true`), mas **diminuir não é**. EBS só cresce.

### `kafka_retention_bytes` / `kafka_retention_hours`

A trava que impede o Kafka de encher o próprio disco.

```
5368709120 bytes = 5 GiB por partição
168 horas        = 7 dias
```

Quando **qualquer um** dos dois limites é atingido, o Kafka apaga os segmentos mais antigos. Ele não cresce indefinidamente.

Manter `retention_bytes` bem abaixo de `storage_size` é o que garante que o broker se autolimita antes do volume acabar.

**Falha se você desligar isso:** o disco enche, o Kafka recebe `ENOSPC` e para de aceitar escrita. O Debezium não consegue publicar, o replication slot para de avançar, e o WAL do RDS começa a crescer. Uma falha vira duas.

### `kafka_cluster_id` — default `"cdc-kafka-cluster-0001"`

Identificador do cluster KRaft. Ele é gravado no disco quando o broker formata o volume pela primeira vez.

**Precisa ser estável.** Se você mudar esta variável com um volume já formatado, o broker se recusa a iniciar:

```
Inconsistent cluster ID: expected cdc-kafka-cluster-0001, got outro-id
```

O formato exigido não é livre: o Kafka espera um **UUID base64url de 22 caracteres** (alfabeto `A-Za-z0-9-_`). Por acaso — e verificado — `cdc-kafka-cluster-0001` tem exatamente 22 caracteres válidos e é aceito pelo `kafka-storage.sh format`.

Para gerar um aleatório de verdade:

```bash
docker run --rm --entrypoint /opt/kafka/bin/kafka-storage.sh apache/kafka:4.1.0 random-uuid
```

### `topic_prefix` — default `"cdc"`

O Debezium nomeia tópicos como `<prefixo>.<schema>.<tabela>`:

```
cdc.public.users
cdc.public.movies
cdc.public.rentals
```

Ele amarra três coisas: o nome dos tópicos, a regex do `delta-writer` (`^cdc\..*`) e o caminho no S3 (`s3://bucket/cdc/`). Mudar aqui muda os três de uma vez, porque todos derivam desta variável.

### `debezium_publication` / `debezium_slot_name`

**Publication** é um objeto do Postgres que define *quais tabelas* entram na replicação lógica. Criada pelo `cmd/setup`.

**Replication slot** é o marcador de *até onde* um consumidor leu, e o que impede o Postgres de descartar o WAL adiante daquele ponto. Criado pelo próprio Debezium ao iniciar.

A distinção importa no diagnóstico:

```sql
SELECT * FROM pg_publication;         -- o que é capturado
SELECT * FROM pg_replication_slots;   -- quem está lendo e até onde
```

⚠️ **Slot é a peça perigosa.** Se o Debezium sumir e o slot ficar, o Postgres segura WAL indefinidamente. O `max_slot_wal_keep_size` da camada 01 é a rede de proteção.

### `source_tables` — default `["public.users", "public.movies", "public.rentals"]`

Vira `table.include.list` no conector. O schema é obrigatório: `public.users`, não `users`.

**Se você adicionar uma tabela:** ela precisa entrar aqui **e** na publication (que o `cmd/setup` cria a partir da lista de tabelas do Go). São dois lugares — é o ponto de acoplamento mais frágil do projeto.

O `delta-writer` não precisa de mudança: a regex `^cdc\..*` pega qualquer tópico novo automaticamente.

### `delta_writer_batch_records` / `delta_writer_batch_seconds`

500 registros ou 30 segundos, o que vier primeiro.

Estes números controlam o *small files problem*. Cada flush gera pelo menos um Parquet e um commit no `_delta_log`. Lotes pequenos demais produzem milhares de arquivos minúsculos, que degradam a leitura e incham o log de transações.

Lotes grandes demais aumentam a latência (você espera mais para ver o dado no S3) e o risco de reprocessamento numa falha.

Com ~3,5 eventos/s, o gatilho que vai disparar quase sempre é o de **tempo**: 30 s × 3,5 ≈ 105 registros, longe dos 500.

### `generator_load` — default tudo `0`

Réplicas de cada gerador contínuo. Zero deixa o pipeline montado e parado — você dá play quando quiser.

Usa um `object` em vez de três variáveis soltas porque são conceitualmente uma coisa só, e assim o `terraform plan` mostra a mudança agrupada.

---

## `data.tf`

```hcl
data "terraform_remote_state" "infra" {
  backend = "local"
  config  = { path = var.infra_state_path }   # ../01-infra/terraform.tfstate
}

data "terraform_remote_state" "images" {
  backend = "local"
  config  = { path = var.images_state_path }  # ../02-images/terraform.tfstate
}
```

Esta camada lê **dois** states, abrindo direto os arquivos das pastas vizinhas. Da 01 vêm cluster, banco, bucket e os nomes do contrato de Pod Identity; da 02, as referências das imagens. Em ambos os casos só os *outputs* são visíveis — o que não estiver em `outputs.tf` da camada de origem não chega aqui.

É essa dupla leitura que torna a ordem `01 → 02 → 03` obrigatória: os dois arquivos precisam existir antes.

```hcl
data "aws_secretsmanager_secret_version" "db" {
  secret_id = local.infra.db_master_secret_arn
}

db_credentials = jsondecode(data.aws_secretsmanager_secret_version.db.secret_string)
```

Aqui a senha do RDS é finalmente lida — **em tempo de execução**, a partir do ARN.

O segredo gerado pelo RDS é um JSON:

```json
{"username": "postgres", "password": "aB3$xY9..."}
```

Por isso o `jsondecode`. Depois se usa `local.db_credentials.password`.

⚠️ **A senha entra no state desta camada em texto claro.** É inevitável: o Terraform precisa do valor para criar o `Secret` do Kubernetes.

Como o state aqui é um arquivo local, isso significa uma senha de produção em claro no seu disco. Duas consequências práticas: o `.gitignore` **precisa** ignorar `*.tfstate` (ignora), e esse arquivo não deve ser copiado ou compartilhado casualmente. Se um dia esta camada rodar em CI, o state tem que ir para um backend criptografado — não por comodidade, mas por causa desta linha.

### Os nomes DNS

```hcl
kafka_bootstrap = "kafka.${namespace}.svc.cluster.local:9092"
kafka_pod_dns   = "kafka-0.kafka.${namespace}.svc.cluster.local"
connect_url     = "http://kafka-connect.${namespace}.svc.cluster.local:8083"
```

O DNS interno do Kubernetes segue o formato:

```
<service>.<namespace>.svc.cluster.local
```

E para pods de um StatefulSet com Service headless, existe um nome **por pod**:

```
<pod>.<service>.<namespace>.svc.cluster.local
kafka-0.kafka.cdc.svc.cluster.local
```

Essa distinção é o coração do próximo arquivo.

### `debezium_config`

O mapa que vira o JSON do conector. Explicado em `debezium.tf`.

---

## Que objetos esta camada cria

Antes de entrar arquivo por arquivo, vale um mapa. Esta camada declara oito tipos de objeto do Kubernetes:

| Tipo             | Onde                                                       | Blocos | Objetos |
|---               |---                                                         |---     |---      |
| `Namespace`      | `namespace.tf`                                             | 1      | 1       |
| `Secret`         | `namespace.tf`, `debezium.tf`                              | 2      | 2       |
| `StorageClass`   | `storage.tf`                                               | 1      | 1       |
| `Service`        | `kafka.tf`, `kafka-connect.tf`                             | 2      | 2       |
| `ServiceAccount` | `delta-writer.tf`                                          | 1      | 1       |
| `StatefulSet`    | `kafka.tf`                                                 | 1      | 1       |
| `Deployment`     | `kafka-connect.tf`, `delta-writer.tf`, `data-generator.tf` | 3      | 5       |
| `Job`            | `data-generator.tf`, `debezium.tf`                         | 3      | 3       |

A coluna `Deployment` é a única onde os números divergem, e o motivo vale registrar: o bloco `kubernetes_deployment_v1.data_generator` usa `for_each = local.generators`, então um único bloco de código produz três Deployments — `data-generator-insert`, `-update` e `-delete`. É o mesmo mecanismo do `for_each` sobre as quatro imagens na camada 02.

**Repare no que não está na lista: `Pod`.** Nenhum é escrito neste projeto, e isso é deliberado.

### Por que nenhum Pod é declarado

Um Pod solto é órfão. Se o node morrer, ou o pod for despejado por falta de memória, ele simplesmente deixa de existir — não há quem o recrie. Por isso, em código de verdade, quase nunca se escreve um Pod diretamente. Escreve-se um **controller**, e ele cuida dos pods.

O que você declara é a *forma* do pod, dentro do bloco `template`:

```hcl
resource "kubernetes_deployment_v1" "delta_writer" {
  spec {
    replicas = 1

    template {          # <- daqui para baixo é a especificação do Pod
      metadata { labels = { ... } }

      spec {
        container {
          name  = "delta-writer"
          image = local.images["delta-writer"]
        }
      }
    }
  }
}
```

Esse `template` é a espec do pod. O controller lê e cria os pods reais, com nome gerado. Onde encontrar cada um:

| Arquivo             | Linha do `template` | Controller           | Pod resultante                    |
|---                  |---                  |---                   |---                                |
| `kafka.tf`          | 52                  | StatefulSet          | `kafka-0`                         |
| `kafka-connect.tf`  | 41                  | Deployment           | `kafka-connect-<hash>-<hash>`     |
| `delta-writer.tf`   | 29                  | Deployment           | `delta-writer-<hash>-<hash>`      |
| `debezium.tf`       | 25                  | Job                  | `debezium-register-<hash>`        |
| `data-generator.tf` | 40, 104, 179        | Job, Job, Deployment | setup, seed, insert/update/delete |

Cada controller tem uma promessa diferente:

| Controller      | Promessa                                                  | Nome do pod         |
|---              |---                                                        |---                  |
| **Deployment**  | manter N réplicas vivas; substituir a que morrer          | aleatório           |
| **StatefulSet** | identidade estável — nome, DNS e volume fixos por réplica | ordinal (`kafka-0`) |
| **Job**         | rodar até terminar com sucesso, uma vez                   | aleatório           |

É por isso que o Kafka é StatefulSet e não Deployment: `kafka-0` precisa reencontrar **o mesmo volume EBS** ao reiniciar, e o nome DNS `kafka-0.kafka.cdc.svc.cluster.local` precisa continuar válido. Um Deployment daria um nome novo a cada reinício e não amarraria o volume.

Se você comparar com um `pod.yaml` didático — aquele com `kind: Pod` e um container — a diferença é exatamente essa camada de cima. O conteúdo de `spec.containers` é o mesmo; o que muda é quem garante que ele continue existindo.

---

## `namespace.tf`

```hcl
resource "kubernetes_namespace_v1" "cdc" {
  metadata { name = local.namespace }
}
```

**Namespace** é o agrupamento lógico do Kubernetes. Ele dá isolamento de nomes (dois namespaces podem ter um Service `kafka`), um ponto para aplicar quota e política de rede, e — o mais prático aqui — permite apagar tudo de uma vez.

O nome vem de `local.infra.cdc_namespace`, **não** de uma variável local. É o contrato do Pod Identity: a camada 01 declarou a associação para um namespace específico, e criar o namespace com outro nome faria o `delta-writer` receber `AccessDenied` ao gravar no S3.

A cadeia completa do valor, de trás para frente:

```
terraform/terraform.tfvars   cdc_namespace = "cdc"
  └─> 01-infra          var.cdc_namespace  ->  output "cdc_namespace"
       └─> 03-platform  local.infra.cdc_namespace  ->  local.namespace
```

Um único lugar para editar, e as duas camadas acompanham.

Vale notar que este é o único namespace que o projeto cria. O `kube-system` — onde vivem `coredns`, `kube-proxy`, `vpc-cni` e o driver EBS CSI — já existe desde a criação do cluster, feito pelo próprio EKS. E o `default`, que o Kubernetes sempre cria, fica vazio aqui: todo objeto desta camada declara `namespace` explicitamente.

```hcl
resource "kubernetes_secret_v1" "db" {
  data = {
    DB_HOST     = ...
    DB_PASSWORD = local.db_credentials.password
  }
}
```

As credenciais do RDS num `Secret`, consumidas pelos Jobs e Deployments do `data-generator` via `secretKeyRef`.

⚠️ **`Secret` do Kubernetes é apenas base64, não criptografia.** Qualquer pessoa com permissão de leitura no namespace vê o valor:

```bash
kubectl -n cdc get secret postgres-credentials -o jsonpath='{.data.DB_PASSWORD}' | base64 -d
```

O ganho real sobre uma variável de ambiente hardcoded é: o valor não está no Git, é gerenciado centralmente, e pode ser rotacionado sem rebuild de imagem. Para criptografia de verdade, seria preciso o `encryption_config` do EKS (desligado na camada 01 por causa do custo residual da chave KMS) ou um operador como o External Secrets.

Note que o `delta-writer` **não** usa este Secret. Ele não fala com o Postgres, e o acesso ao S3 vem por Pod Identity — sem credencial nenhuma armazenada.

---

## `storage.tf`

```hcl
resource "kubernetes_storage_class_v1" "gp3" {
  storage_provisioner    = "ebs.csi.aws.com"
  reclaim_policy         = "Delete"
  volume_binding_mode    = "WaitForFirstConsumer"
  allow_volume_expansion = true

  parameters = {
    type      = "gp3"
    encrypted = "true"
    fsType    = "ext4"
  }
}
```

A "receita" de disco. Quando um PVC pede `storageClassName: gp3`, é isto que determina o que será criado.

**`storage_provisioner = "ebs.csi.aws.com"`** — qual driver atende o pedido. É o addon instalado na camada 01. Se o addon não estiver lá, o PVC fica `Pending` para sempre e ninguém atende.

**`reclaim_policy = "Delete"`** — apagou o PVC, a AWS apaga o volume EBS. A alternativa `Retain` mantém o volume desconectado na conta, cobrando indefinidamente, esperando limpeza manual. `Delete` é o que fecha o ciclo do destroy.

**`volume_binding_mode = "WaitForFirstConsumer"`** — a configuração mais importante do arquivo.

Volumes EBS são **zonais**: um volume criado na `us-east-1a` só pode ser conectado a instâncias da `us-east-1a`.

| Modo                   | Comportamento                                                                                                      |
|---                     |---                                                                                                                 |
| `Immediate`            | cria o volume assim que o PVC existe, numa AZ qualquer. Depois o scheduler descobre que não há node lá. Pod trava. |
| `WaitForFirstConsumer` | espera o scheduler escolher o node, e **só então** cria o volume — na AZ certa, por construção.                    |

O sintoma do modo errado é `volume node affinity conflict` nos eventos do pod.

*(Como a camada 01 fixa o node group numa AZ única, este projeto estaria protegido de qualquer forma. Mas a configuração certa deve estar aqui — é ela que continua correta se você um dia expandir para múltiplas AZs.)*

**`allow_volume_expansion = true`** — permite aumentar o PVC depois, editando o `kafka_storage_size`. Sem isso, crescer exigiria recriar o StatefulSet e perder os dados.

**`fsType = "ext4"`** — o sistema de arquivos que o CSI cria no volume cru. `xfs` é uma alternativa com melhor desempenho em arquivos grandes; `ext4` é o padrão seguro.

---

## `kafka.tf`

### O Service headless

```hcl
resource "kubernetes_service_v1" "kafka" {
  spec {
    cluster_ip                  = "None"
    publish_not_ready_addresses = true
    ...
  }
}
```

**`cluster_ip = "None"` é o que faz o Service ser *headless*** — e isso muda completamente o comportamento.

|                | Service normal            | Service headless                      |
|---             |---                        |---                                    |
| IP             | um IP virtual único       | nenhum                                |
| DNS do service | resolve para o IP virtual | resolve para **os IPs dos pods**      |
| DNS por pod    | não existe                | `kafka-0.kafka.cdc.svc.cluster.local` |
| Balanceamento  | round-robin no kube-proxy | o cliente escolhe                     |

**Por que o Kafka precisa disso.** Um cliente Kafka não fala com "um broker qualquer". Ele descobre a topologia do cluster, aprende qual broker é líder de qual partição, e conecta **diretamente naquele broker**. Um IP virtual que sorteia destinos quebraria o protocolo.

Com Service headless + StatefulSet, cada broker ganha um endereço estável e previsível — e é isso que se anuncia em `KAFKA_ADVERTISED_LISTENERS`.

### `publish_not_ready_addresses`

**Por padrão, um Service só publica no DNS os pods que estão `Ready`.** Faz sentido para um Service comum: você não quer mandar tráfego para um pod quebrado.

Mas o Kafka em KRaft precisa resolver **o próprio nome** durante a inicialização, para falar com o quorum de controllers:

```hcl
KAFKA_CONTROLLER_QUORUM_VOTERS = "0@kafka-0.kafka.cdc.svc.cluster.local:9093"
```

E aí nasce um deadlock perfeito:

```
Kafka inicia
  -> tenta resolver kafka-0.kafka.cdc.svc.cluster.local
     -> o DNS nao tem o registro, porque o pod nao esta Ready
        -> o pod so fica Ready quando a readinessProbe na 9092 responder
           -> a probe so responde quando o Kafka subir
              -> o Kafka nao sobe porque nao resolveu o proprio nome
```

O sintoma seria `UnknownHostException` no log.

`publish_not_ready_addresses = true` manda o Kubernetes criar o registro DNS **assim que o pod recebe IP**, sem esperar o `Ready`. É exatamente para isso que o campo existe: Kafka, ZooKeeper e Cassandra em StatefulSet enfrentam esse risco, porque todos precisam formar quorum antes de estarem operacionais.

*(Com uma réplica só, em modo combinado broker+controller, o nó fala consigo mesmo e o problema pode não aparecer. A linha está aqui como precaução — ela passa a ser obrigatória no dia em que houver mais de um broker.)*

Não enfraquece nada. O acesso normal ao Kafka é pelo nome do pod, não pelo Service, e o `kafka-connect` — que usa Service comum — continua recebendo tráfego só quando está pronto.

### `KAFKA_LOG_DIRS` aponta para um subdiretório, não para a raiz do volume

```hcl
env {
  name  = "KAFKA_LOG_DIRS"
  value = "/var/lib/kafka/data/logs"
}
```

Repare no `/logs` no fim. Sem ele, o Kafka **não sobe** — e o erro não tem relação óbvia com a causa:

```
KafkaException: Found directory /var/lib/kafka/data/lost+found,
'lost+found' is not in the form of topic-partition
Kafka's log directories (and children) should only contain Kafka topic data.
```

**Por que existe um `lost+found`.** Quando o CSI driver provisiona o volume EBS, ele o formata em **ext4**. Todo sistema de arquivos ext4 cria, na raiz, um diretório chamado `lost+found` — é onde o `fsck` deposita arquivos órfãos ao recuperar o disco de uma falha.

O volume é montado em `/var/lib/kafka/data`, então esse diretório aparece exatamente onde o Kafka espera encontrar apenas dados de tópico. E o Kafka é rígido: tudo dentro de `log.dirs` precisa ter a forma `topico-particao`. Ele encontra `lost+found`, não reconhece, e aborta com `fatal fault`.

A solução é não usar a raiz do volume como `log.dirs`. Apontando para `data/logs`, o Kafka cria e gerencia esse subdiretório, e o `lost+found` fica ao lado, ignorado:

```
/var/lib/kafka/data/
├── lost+found     <- do ext4, o Kafka nem olha
└── logs/          <- log.dirs de verdade
```

**Isso vale para qualquer volume em bloco**, não só EBS: GCE PD, Azure Disk, Ceph RBD. Sempre que o `log.dirs` for a raiz de um volume formatado, o mesmo erro aparece.

A alternativa seria `sub_path = "logs"` no `volume_mount`, que monta o subdiretório do volume direto em `/var/lib/kafka/data`. Funciona igual; escolhemos a variável de ambiente por ser visível na configuração, sem depender de um comportamento do Kubernetes.

### O StatefulSet

```hcl
service_name          = "kafka"
replicas              = 1
pod_management_policy = "OrderedReady"
```

**`service_name`** liga o StatefulSet ao Service headless. É essa ligação que cria os nomes DNS por pod.

**`pod_management_policy = "OrderedReady"`** — cria `kafka-0`, espera ficar Ready, depois `kafka-1`. Irrelevante com uma réplica, mas é o comportamento correto se você escalar: subir três brokers simultaneamente pode confundir a eleição do quorum KRaft.

### Em quais nodes o Kafka pode rodar

```hcl
affinity {
  node_affinity {
    required_during_scheduling_ignored_during_execution {
      node_selector_term {
        dynamic "match_expressions" {
          for_each = local.infra.node_labels

          content {
            key      = match_expressions.key
            operator = "In"
            values   = [match_expressions.value]
          }
        }
      }
    }
  }
}
```

Primeiro, uma distinção do EKS: **não existe master node aqui**. O control plane — API server, etcd, scheduler — roda na conta da AWS e nem aparece em `kubectl get nodes`. Todos os nodes que você enxerga são workers. Não há o taint `node-role.kubernetes.io/control-plane` que existiria num cluster feito com `kubeadm`, porque não há onde aplicá-lo.

Sem restrição nenhuma, o scheduler escolheria livremente entre os workers disponíveis. Este bloco reduz esse conjunto aos nodes que carregam o label `workload = cdc`, aplicado ao node group na camada 01:

```hcl
# 01-infra/locals.tf
node_labels = {
  workload = "cdc"
}

# 01-infra/eks.tf
labels = local.node_labels
```

**Por que label e não nome de node.** Daria para listar os nodes direto:

```hcl
key      = "kubernetes.io/hostname"
values   = ["ip-10-0-1-23.ec2.internal", "ip-10-0-1-45.ec2.internal"]
```

Funciona, e quebra na primeira substituição de node. Esses nomes vêm do IP privado da EC2 e mudam em upgrade do node group, node unhealthy ou recriação do cluster. Quando mudam, nenhum node casa e o pod fica `Pending` para sempre, com o evento `didn't match Pod's node affinity`. O label descreve **função**; o hostname descreve **identidade**, que é justamente o que não se pode fixar.

**Por que `dynamic`.** O valor vem de `local.infra.node_labels`, que é um mapa lido do output da camada 01. O bloco `dynamic` gera um `match_expressions` por entrada do mapa — hoje um, e continua correto se você adicionar um segundo label. Isso evita repetir a string `"cdc"` nas duas camadas, no mesmo espírito de `cdc_namespace` e `delta_writer_service_account`.

**`required` vs `preferred`.** Existem duas variantes:

| Bloco                                                  | Se nenhum node casar                     |
|---                                                     |---                                       |
| `required_during_scheduling_ignored_during_execution`  | pod fica `Pending` indefinidamente       |
| `preferred_during_scheduling_ignored_during_execution` | scheduler tenta, e agenda em outro lugar |

O `preferred` leva um `weight` de 1 a 100. Use `required` quando for restrição real, `preferred` quando for otimização.

O `IgnoredDuringExecution` nos dois nomes quer dizer que a regra vale **só na hora de agendar**. Se o label do node mudar depois, o pod que já roda não é despejado.

**Cuidado com AZ.** Hoje o node group vive numa subnet só, então todos os candidatos estão na mesma AZ. Se um dia você espalhar por zonas, o volume EBS entra na conta: ele é preso à AZ onde nasceu, e o pod só pode voltar para nodes daquela zona. Aí a restrição efetiva vem do PVC, não desta affinity, e o sintoma de conflito seria `node(s) had volume node affinity conflict`.

### Configuração do KRaft

Cada variável `KAFKA_*` é convertida pela imagem em uma propriedade do `server.properties`: minúsculas e `_` vira `.`. Assim `KAFKA_LOG_RETENTION_BYTES` → `log.retention.bytes`.

```hcl
env { name = "KAFKA_PROCESS_ROLES"  value = "broker,controller" }
```

**KRaft** substituiu o ZooKeeper. No Kafka 4.x o ZooKeeper foi **removido** — só existe KRaft.

Há dois papéis: **controller** cuida dos metadados (quais tópicos existem, quem é líder de qual partição); **broker** cuida dos dados. Declarar os dois é o *combined mode*, correto para cluster pequeno. Em produção com muitos brokers, separam-se.

```hcl
env { name = "KAFKA_CONTROLLER_QUORUM_VOTERS"  value = "0@kafka-0.kafka.cdc.svc.cluster.local:9093" }
```

Quem vota na eleição de líder dos metadados. Formato `<node_id>@<host>:<porta>`. Com um único nó, ele elege a si mesmo.

**É aqui que o Service headless prova seu valor:** este endereço precisa ser estável entre reinícios. Com Service normal não existiria nome por pod.

```hcl
env { name = "KAFKA_LISTENERS"             value = "PLAINTEXT://:9092,CONTROLLER://:9093" }
env { name = "KAFKA_ADVERTISED_LISTENERS"  value = "PLAINTEXT://kafka-0.kafka.cdc.svc.cluster.local:9092" }
```

Esta distinção causa mais problema do que qualquer outra configuração do Kafka.

- **`listeners`** — em quais interfaces e portas o broker **escuta**. `://:9092` significa todas as interfaces.
- **`advertised.listeners`** — o endereço que o broker **informa aos clientes** para que voltem a falar com ele.

O fluxo é:

```
1. cliente conecta em kafka.cdc.svc.cluster.local:9092
2. broker responde: "os dados que você quer estão em
                     kafka-0.kafka.cdc.svc.cluster.local:9092"
3. cliente abre uma nova conexão nesse endereço
```

Se o `advertised.listeners` apontasse para `localhost` ou para o IP do pod, o passo 3 falharia — o cliente tentaria um endereço que não resolve de fora. O sintoma é conexão inicial bem-sucedida seguida de timeout, com mensagens sobre "leader not available".

**Duas portas com propósitos diferentes:** 9092 é o tráfego de dados (produtores, consumidores, Connect); 9093 é o tráfego interno de metadados do KRaft. Clientes nunca falam com a 9093.

```hcl
env { name = "KAFKA_OFFSETS_TOPIC_REPLICATION_FACTOR"          value = "1" }
env { name = "KAFKA_TRANSACTION_STATE_LOG_REPLICATION_FACTOR"  value = "1" }
env { name = "KAFKA_TRANSACTION_STATE_LOG_MIN_ISR"             value = "1" }
```

O padrão desses tópicos internos é 3. **Com um broker só, pedir fator 3 é impossível** e o Kafka falha ao criar o tópico `__consumer_offsets` — que é onde ficam os offsets de todos os consumer groups. O sintoma é o `delta-writer` não conseguindo commitar offset, com `NOT_ENOUGH_REPLICAS`.

Fator 1 significa **sem redundância**: se o disco corromper, os dados somem. É aceitável aqui porque a fonte da verdade é o Postgres — no pior caso você apaga o slot e refaz o snapshot.

```hcl
env { name = "KAFKA_HEAP_OPTS"  value = "-Xmx1G -Xms1G" }
```

Heap da JVM. `-Xmx` é o máximo, `-Xms` o inicial; **iguais** para evitar o custo de a JVM redimensionar durante a operação.

1 GB de heap com `limits.memory = 2Gi` no container: a diferença é proposital. A JVM usa memória fora do heap (metaspace, buffers diretos, stacks de thread), e o Kafka depende fortemente do **page cache do sistema operacional**, que vive fora do heap. Dar todo o limite ao heap é um erro clássico — o container leva `OOMKilled` sem que o heap esteja cheio.

```hcl
env { name = "KAFKA_LOG_RETENTION_BYTES"  value = "5368709120" }
```

Não confunda: no Kafka, "log" **é o dado**, não log de aplicação. O `log.dirs` é onde ficam os segmentos das partições.

### Permissões do volume

```hcl
security_context {
  fs_group = 1000
}
```

O processo do Kafka na imagem `apache/kafka` roda como uid **1000** (`appuser`) — verificado. Quando o kubelet monta um volume EBS recém-formatado, o dono é `root`. Sem ajuste, o Kafka recebe `Permission denied` ao criar os segmentos.

**`fsGroup`** faz o kubelet aplicar `chown` recursivo no volume montado, com esse GID, antes de iniciar o container.

*(A imagem também faz `chown` em `/var/lib/kafka` no Dockerfile. As duas proteções cobrem casos diferentes: o Dockerfile cobre o diretório da imagem, o `fsGroup` cobre o volume montado por cima dele.)*

### Probes

```hcl
readiness_probe {
  tcp_socket { port = 9092 }
  initial_delay_seconds = 20
  failure_threshold     = 12
}
```

**Readiness** responde "posso receber tráfego?". Enquanto falha, o pod é removido dos endpoints do Service — ninguém tenta conectar.

**Liveness** responde "estou vivo?". Enquanto falha, o pod é **reiniciado**.

A diferença importa: uma liveness agressiva demais num serviço que demora a iniciar cria um loop de reinício infinito. Por isso a liveness aqui tem `initial_delay_seconds = 60` contra 20 da readiness.

`failure_threshold = 12` × `period_seconds = 10` = até 2 minutos para ficar pronto — folga para formatar o volume no primeiro boot.

### Retenção de PVC

```hcl
persistent_volume_claim_retention_policy {
  when_deleted = "Delete"
  when_scaled  = "Retain"
}
```

Explicado na seção de destruição, acima. É o que fecha o vazamento de volumes órfãos.

---

## `kafka-connect.tf`

```hcl
env { name = "GROUP_ID"              value = "cdc-connect" }
env { name = "CONFIG_STORAGE_TOPIC"  value = "connect-configs" }
env { name = "OFFSET_STORAGE_TOPIC"  value = "connect-offsets" }
env { name = "STATUS_STORAGE_TOPIC"  value = "connect-status" }
```

**Estas quatro variáveis colocam o Connect em modo `distributed`** — e isso é a diferença entre um pipeline que sobrevive a reinício e um que não sobrevive.

|                             | standalone                 | distributed              |
|---                          |---                         |---                       |
| Offsets (o LSN do Postgres) | arquivo local              | tópico `connect-offsets` |
| Configuração dos conectores | arquivo `.properties`      | tópico `connect-configs` |
| Status                      | memória                    | tópico `connect-status`  |
| Registrar conector          | editar arquivo e reiniciar | `PUT` na API REST        |

Em Kubernetes, **standalone é uma armadilha**: o estado vai para o disco do pod, o pod é efêmero, e a cada reinício o Debezium acha que é a primeira vez e **refaz o snapshot completo do Postgres**.

O nome "distributed" engana: **você pode rodar distributed com uma única réplica**, que é exatamente o caso aqui. Não é sobre quantidade de nós; é sobre *onde o estado mora*. Aqui ele mora dentro do próprio Kafka, que tem PVC e é durável.

**`GROUP_ID`** é o identificador do cluster Connect. Réplicas com o mesmo `GROUP_ID` dividem as tarefas entre si.

```hcl
env { name = "CONFIG_STORAGE_REPLICATION_FACTOR"  value = "1" }
```

Mesma razão dos tópicos internos do Kafka: com um broker, fator 3 é impossível.

```hcl
env { name = "CONNECT_KEY_CONVERTER_SCHEMAS_ENABLE"    value = "false" }
env { name = "CONNECT_VALUE_CONVERTER_SCHEMAS_ENABLE"  value = "false" }
```

Com `schemas.enable = true`, cada mensagem carrega o schema completo junto:

```json
{ "schema": { "type": "struct", "fields": [ ...100 linhas... ] },
  "payload": { "op": "c", "after": { "id": 42 } } }
```

O schema é maior que o dado. Com `false`, vem só o payload — mensagens muito menores e legíveis no `kafka-console-consumer`.

A alternativa séria seria Avro + Schema Registry, que dá mensagens compactas **e** evolução de schema controlada — ao custo de mais um serviço no cluster. Para uma demonstração de CDC, JSON sem schema é a escolha certa.

*(O `unwrap()` do `delta-writer` aceita os dois formatos, então trocar isso não quebra o consumidor.)*

```hcl
strategy { type = "Recreate" }
```

O padrão de um Deployment é `RollingUpdate`: sobe o pod novo antes de derrubar o velho. Para o Connect isso significaria dois processos disputando o mesmo replication slot do Postgres momentaneamente. `Recreate` derruba primeiro, sobe depois — aceita alguns segundos de indisponibilidade em troca de não ter concorrência.

```hcl
readiness_probe {
  http_get { path = "/connectors"  port = 8083 }
  failure_threshold = 30
}
```

`/connectors` só responde quando o Connect terminou de conectar ao Kafka e ler os tópicos internos. É um teste real de prontidão, não apenas "a porta abriu".

`failure_threshold = 30` × 10 s = até 5 minutos. A JVM do Connect é lenta para iniciar, e na primeira execução ela ainda cria os três tópicos internos.

---

## `debezium.tf`

### O problema que este arquivo resolve

O Kafka Connect não se configura por arquivo em modo distributed. Conectores são criados por **HTTP**, contra a API REST na porta 8083.

Mas o Terraform roda na sua máquina, e a API está **dentro** do cluster, sem Service do tipo LoadBalancer. Ele não alcança.

Três saídas possíveis:

| Abordagem                                         | Problema                                          |
|---                                                |---                                                |
| `null_resource` + `kubectl port-forward` + `curl` | frágil, exige kubectl no PATH, port-forward morre |
| Provider REST genérico                            | mesmo problema de rede                            |
| **Um Job que roda dentro do cluster**             | declarativo, retenta sozinho                      |

O Job é a escolha certa: ele roda *de dentro*, onde `kafka-connect:8083` resolve normalmente.

**E ele não precisa de imagem nova** — usa a própria `kafka-connect` do ECR, que já traz `curl` (verificado: curl 8.9.1). Sem dependência externa, sem quinto repositório.

### Configuração como Secret, não ConfigMap

```hcl
resource "kubernetes_secret_v1" "debezium_connector" {
  data = {
    "connector.json" = jsonencode(local.debezium_config)
  }
}
```

Duas decisões aqui.

**Secret e não ConfigMap** porque o JSON contém `database.password`.

**`jsonencode` e não heredoc.** A senha gerada pelo RDS é aleatória e pode conter `"`, `\`, `$`. Montar o JSON com string interpolada quebraria com essas senhas — de forma intermitente, dependendo da senha sorteada. O `jsonencode` escapa corretamente por construção.

O arquivo é montado como volume e lido pelo `curl` com `--data @/config/connector.json`. **A senha nunca passa por linha de comando**, onde apareceria em `ps` e em logs.

### `PUT` em vez de `POST`

```sh
curl -X PUT --data @/config/connector.json \
  http://kafka-connect:8083/connectors/postgres-cdc/config
```

| Método | Endpoint                    | Comportamento                        |
|---     |---                          |---                                   |
| `POST` | `/connectors`               | cria. Se já existe, **409 Conflict** |
| `PUT`  | `/connectors/<nome>/config` | cria **ou** atualiza                 |

`PUT` é idempotente, que é exatamente o que o Terraform precisa: rodar o `apply` duas vezes não pode falhar.

Note que o `PUT` recebe apenas o objeto `config`, sem o envelope `{"name": ..., "config": {...}}` que o `POST` exige. O nome vem da URL.

```sh
until curl -sf ${connect_url}/connectors > /dev/null; do sleep 5; done
```

Rede de segurança: mesmo com `wait_for_rollout` no Deployment, o Job espera a API responder antes de tentar.

### O nome com hash

```hcl
name = "debezium-register-${substr(sha1(jsonencode(local.debezium_config)), 0, 8)}"
```

Jobs do Kubernetes são **imutáveis**: depois de criados, quase nenhum campo pode ser alterado. Se o nome fosse fixo, mudar a configuração do conector produziria `field is immutable` no apply.

Com o hash da configuração no nome, qualquer mudança gera um **nome novo** — o Terraform destrói o Job antigo e cria um novo, que aplica a configuração atualizada. Se nada mudou, o nome é o mesmo e nada acontece.

### A configuração do conector

```hcl
"connector.class" = "io.debezium.connector.postgresql.PostgresConnector"
"plugin.name"     = "pgoutput"
```

**`pgoutput`** é o plugin de decodificação lógica **nativo** do Postgres desde a versão 10. As alternativas (`decoderbufs`, `wal2json`) exigem instalar extensão no servidor — impossível no RDS, onde você não tem acesso ao sistema operacional.

```hcl
"publication.name"            = "dbz_publication"
"publication.autocreate.mode" = "disabled"
```

Por padrão o Debezium tenta criar a publication sozinho — o que exigiria privilégio de superusuário, que o RDS não concede.

Com `disabled`, ele **exige** que a publication já exista. É o `cmd/setup` que a cria, e é por isso que o Job de setup vem antes na cadeia de dependências.

```hcl
"slot.name" = "debezium_slot"
```

Nome do replication slot. Fixo e previsível para você conseguir inspecionar:

```sql
SELECT slot_name, active, wal_status,
       pg_size_pretty(pg_wal_lsn_diff(pg_current_wal_lsn(), restart_lsn)) AS atraso
FROM pg_replication_slots;
```

```hcl
"snapshot.mode" = "initial"
```

| Modo      | Comportamento                                |
|---        |---                                           |
| `initial` | snapshot na primeira vez, depois só o WAL    |
| `never`   | só o WAL — dados pré-existentes nunca chegam |
| `always`  | snapshot a cada início. Caro                 |

`initial` é o padrão sensato. Como o conector é registrado com as tabelas ainda vazias, o snapshot é instantâneo.

```hcl
"tombstones.on.delete" = "true"
```

Após cada `DELETE`, o Debezium emite uma **segunda** mensagem com a mesma chave e valor `null`. Isso é um *tombstone*, e serve para a compactação de log do Kafka poder descartar a chave.

O `delta-writer` ignora essas mensagens (`if value:`). Sem essa verificação, `json.loads(None)` lançaria exceção.

```hcl
"heartbeat.interval.ms" = "60000"
```

**Esta linha protege o seu banco**, e é bem pouco conhecida.

O replication slot só avança quando o Debezium confirma que processou até certo LSN. Mas ele só confirma quando recebe eventos das tabelas que captura.

Se as suas três tabelas ficarem paradas enquanto **outras** tabelas do banco recebem escrita, o WAL cresce e o slot **não avança** — porque nada relevante chegou para confirmar. O disco do RDS enche por causa de tabelas que você nem está capturando.

O heartbeat faz o Debezium emitir um evento vazio a cada 60 segundos, forçando o slot a avançar mesmo sem mudanças. É a diferença entre um pipeline seguro e uma bomba-relógio.

### Correção sobre schema history

Mencionei antes, ao explicar a tabela de estado, que o *schema history* do Debezium vai para um tópico. Isso vale para MySQL, Oracle e SQL Server — **não para Postgres**.

O conector Postgres não usa tópico de schema history: ele lê a estrutura atual das tabelas diretamente do banco, e a publication define o que é capturado. Por isso não há `schema.history.internal.*` nesta configuração.

---

## `data-generator.tf`

Três formas diferentes de rodar a mesma imagem.

### `dynamic "env"`

```hcl
dynamic "env" {
  for_each = local.generator_env

  content {
    name = env.value.name

    value_from {
      secret_key_ref {
        name = kubernetes_secret_v1.db.metadata[0].name
        key  = env.value.key
      }
    }
  }
}
```

**`dynamic`** gera blocos repetidos a partir de uma coleção. Sem ele, os seis blocos `env` estariam escritos à mão em três lugares — 18 blocos, e qualquer mudança em três arquivos.

**`value_from` + `secret_key_ref`** injeta o valor **por referência**. A senha não aparece no manifesto do Deployment; o kubelet a resolve na criação do pod.

A diferença prática: `kubectl get deploy -o yaml` mostra só a referência, não o valor.

Note que isso casa exatamente com o `internal/db/db.go` existente, que lê `DB_HOST`, `DB_USER`, `DB_PASSWORD` etc. do ambiente. O `godotenv.Load()` continua lá e simplesmente não encontra `.env` no container — o código já trata isso (`_ = godotenv.Load()`), e as variáveis vêm do ambiente real.

### Jobs vs Deployments

| Recurso                               | Uso                         | Por quê            |
|---                                    |---                          |---                 |
| Job `setup`                           | roda uma vez, cria schema   | tarefa que termina |
| Job `seed`                            | roda uma vez, carga inicial | tarefa que termina |
| Deployment `insert`/`update`/`delete` | roda até você parar         | processo contínuo  |

**Job** roda até completar com sucesso e para. **Deployment** mantém N réplicas rodando para sempre, reiniciando o que morrer.

Usar Deployment para o `setup` faria o Kubernetes reiniciá-lo em loop infinito, já que ele termina com sucesso — o que o Deployment interpreta como "o processo morreu, preciso subir de novo".

```hcl
restart_policy = "OnFailure"
backoff_limit  = 6
```

`OnFailure` reinicia o container se ele sair com código diferente de zero. `backoff_limit = 6` desiste após 6 tentativas, com espera exponencial entre elas.

Isso dá resiliência real: se o RDS ainda não aceitar conexão quando o `setup` rodar, ele tenta de novo sozinho.

### `replicas = 0`

```hcl
resource "kubernetes_deployment_v1" "data_generator" {
  for_each = local.generators
  spec {
    replicas = each.value.replicas
  }
}
```

Zero réplicas cria o Deployment sem criar pod nenhum. O objeto existe, configurado e pronto, esperando você dar play — com `kubectl scale` ou mudando `generator_load`.

**`wait_for_rollout = false`** é obrigatório aqui: com zero réplicas não há rollout, e o Terraform ficaria esperando para sempre por algo que nunca acontece.

---

## `delta-writer.tf`

```hcl
resource "kubernetes_service_account_v1" "delta_writer" {
  metadata {
    name      = local.infra.delta_writer_service_account
    namespace = kubernetes_namespace_v1.cdc.metadata[0].name
  }
}
```

**Esta ServiceAccount é metade de um contrato.** A outra metade está na camada 01:

```hcl
resource "aws_eks_pod_identity_association" "delta_writer" {
  namespace       = var.cdc_namespace
  service_account = var.delta_writer_service_account
  role_arn        = aws_iam_role.delta_writer.arn
}
```

A AWS mapeou `(cluster, namespace, service_account) → role IAM`. Se o nome aqui não bater exatamente, **nada falha na criação**. O pod sobe normal, roda normal, e falha só na primeira tentativa de escrita, com `AccessDenied`.

É por isso que o nome vem de `local.infra.delta_writer_service_account` — lido do state da camada 01 — e não de uma string repetida. Repetir a string seria criar uma chance de divergência silenciosa.

**Como o pod recebe a credencial:** o `eks-pod-identity-agent` (addon da camada 01) detecta a associação e injeta variáveis de ambiente no pod **no momento da criação**. O `boto3`, criado no `main.py`, as encontra pela cadeia padrão e obtém credenciais temporárias, que rotacionam sozinhas.

Nenhuma chave de acesso em Secret, em variável de ambiente, ou no código.

```hcl
security_context {
  run_as_non_root = true
  run_as_user     = 10001
}
```

O uid 10001 é o usuário `writer` criado no Dockerfile. Com `run_as_non_root = true`, o kubelet **verifica antes de iniciar** que o container não roda como root, e se recusa a iniciar se rodar. É uma verificação em tempo de execução, não uma confiança na imagem.

```hcl
env {
  name  = "KAFKA_TOPIC_PATTERN"
  value = "^${var.topic_prefix}\\..*"
}
```

Regex, não lista. O `\\.` no HCL vira `\.` na variável de ambiente — um ponto literal, não o coringa da regex.

O ganho: adicionar uma tabela nova no Postgres faz o `delta-writer` pegar o tópico novo sozinho, sem reconfiguração.

```hcl
replicas = 1
strategy { type = "Recreate" }
```

**Uma réplica, e não é por economia.**

O `src/delta_sink.py` usa `AWS_S3_ALLOW_UNSAFE_RENAME=true`, que desliga a proteção contra escrita concorrente na tabela Delta. Isso é seguro **apenas** com um único escritor.

Com duas réplicas: ambas leem que o último commit é o 41, ambas escrevem o `42.json`, uma sobrescreve a outra, e um commit inteiro é perdido em silêncio. A tabela fica inconsistente sem erro nenhum.

`Recreate` reforça: durante um deploy, nunca existem duas réplicas simultâneas.

⚠️ **Para escalar, é obrigatório configurar antes um locking provider com tabela DynamoDB.**

```hcl
termination_grace_period_seconds = 60
```

Quanto o Kubernetes espera entre o `SIGTERM` e o `SIGKILL`. O `src/shutdown.py` captura o `SIGTERM`, termina a iteração atual, faz o flush final e comita os offsets. 60 segundos dão folga para um lote grande terminar de subir para o S3.

O padrão de 30 s funcionaria na maioria dos casos; 60 evita reprocessamento desnecessário a cada deploy.

---

## `outputs.tf`

Esta camada não alimenta nenhuma outra — os outputs aqui são para **você**.

```hcl
output "expected_topics" {
  value = [for table in var.source_tables : "${var.topic_prefix}.${table}"]
}
```

```
cdc.public.users
cdc.public.movies
cdc.public.rentals
```

```hcl
output "expected_delta_tables" {
  value = [for table in var.source_tables :
    "${local.delta_s3_uri}/${replace("${var.topic_prefix}.${table}", ".", "_")}"]
}
```

O `replace` reproduz em HCL a mesma transformação que o `table_name()` do `src/delta_sink.py` faz em Python: pontos viram sublinhados, porque ponto em caminho S3 confunde algumas ferramentas de leitura Delta.

```
s3://bucket/cdc/cdc_public_users
```

Se você mudar essa regra no Python, mude aqui também — é um acoplamento que vale conhecer.

`port_forward_commands` e `start_load_command` são atalhos prontos com os nomes já interpolados, para copiar e colar sem montar à mão.

---

# Verificando ponta a ponta

O caminho de diagnóstico, seguindo o dado:

```
1. O gerador está escrevendo?
   kubectl -n cdc logs -f deploy/data-generator-insert

2. O Postgres tem o slot ativo?
   SELECT slot_name, active, wal_status FROM pg_replication_slots;
   -> active deve ser true

3. O conector está rodando?
   kubectl -n cdc exec deploy/kafka-connect -- \
     curl -s localhost:8083/connectors/postgres-cdc/status
   -> "state": "RUNNING" em connector E em tasks

4. Os tópicos existem?
   kubectl -n cdc exec kafka-0 -- /opt/kafka/bin/kafka-topics.sh \
     --bootstrap-server localhost:9092 --list

5. Há eventos chegando?
   kubectl -n cdc exec kafka-0 -- /opt/kafka/bin/kafka-console-consumer.sh \
     --bootstrap-server localhost:9092 --topic cdc.public.users --max-messages 5

6. O delta-writer está gravando?
   kubectl -n cdc logs -f deploy/delta-writer
   -> "gravadas N linhas em s3://..."

7. Os arquivos chegaram?
   aws s3 ls s3://<bucket>/cdc/cdc_public_users/ --recursive
```

O primeiro passo que falhar aponta o componente com problema.

---

# Falhas conhecidas

| Sintoma                                | Causa                              | Correção                                |
|---                                     |---                                 |---                                      |
| PVC `Pending`                          | addon EBS CSI sem permissão        | conferir Pod Identity na camada 01      |
| `volume node affinity conflict`        | volume numa AZ, node em outra      | `WaitForFirstConsumer` (já configurado) |
| Kafka: `Permission denied` no log dir  | volume montado como root           | `fs_group = 1000` (já configurado)      |
| Kafka: `Inconsistent cluster ID`       | `kafka_cluster_id` mudou           | voltar o valor, ou apagar o PVC         |
| Connect: `NOT_ENOUGH_REPLICAS`         | fator de replicação 3 com 1 broker | os `*_REPLICATION_FACTOR = 1`           |
| Debezium: `Publication does not exist` | Job de setup não rodou             | conferir `depends_on`                   |
| Debezium: `must be superuser`          | falta `GRANT rds_replication`      | roda no `cmd/setup`                     |
| Debezium: `wal_level` insuficiente     | parameter group da camada 01       | `rds.logical_replication = 1`           |
| Cliente conecta e dá timeout           | `advertised.listeners` errado      | usar o FQDN do pod                      |
| delta-writer: `AccessDenied` no S3     | nome da ServiceAccount não bate    | vem de `local.infra.*`                  |
| delta-writer: `ExpiredToken`           | credencial buscada uma vez         | renovada a cada flush                   |
| Tabela Delta inconsistente             | mais de uma réplica                | manter `replicas = 1`                   |
| WAL do RDS crescendo                   | slot sem avançar                   | `heartbeat.interval.ms`                 |
| Job: `field is immutable`              | Job com nome fixo                  | hash da config no nome                  |
| `Unauthorized` no apply                | AWS CLI não autenticado            | `aws sts get-caller-identity`           |

---

# Custo adicional

Esta camada quase não acrescenta custo:

| Item                               | US$/mês  |
|---                                 |---       |
| Volume EBS do Kafka (20 GiB gp3)   | ~1,60    |
| Requisições S3 (PUT/LIST do Delta) | < 1      |
| Armazenamento S3                   | ~0,02/GB |

O peso está na camada 01 (cluster EKS, nodes, NAT, RDS): ~US$ 271/mês. O ciclo saudável continua sendo `apply` no começo da sessão de estudo e `destroy` no fim.
