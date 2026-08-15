# 01-infra

Primeira das três camadas do projeto. Ela provisiona **recipientes vazios** na AWS: rede, cluster Kubernetes, banco, bucket e repositórios de imagem. Nada de conteúdo — nenhuma imagem Docker, nenhuma tabela, nenhum pod.

| Camada       | O que faz                                    | Provider            |
|---           |---                                           |---                  |
| **01-infra** | Cria a infraestrutura AWS                    | `aws`               |
| 02-images    | Constrói imagens Docker e publica no ECR     | `aws`, `docker`     |
| 03-platform  | Sobe Kafka, Connect, Debezium e delta-writer | `aws`, `kubernetes` |

A separação não é organizacional, é **técnica**. O provider `kubernetes` precisa do endereço e do certificado do cluster para se conectar. Esses valores só existem *depois* que o cluster foi criado. Se estivessem no mesmo `apply`, no momento do `plan` eles seriam `(known after apply)` e o provider não conseguiria nem se inicializar. Terraform configura providers antes de criar recursos.

---

## Visão geral

```
                          INTERNET
                              |
                    +---------+---------+
                    |                   |
              [ Internet GW ]     seu notebook
                    |             (kubectl, terraform)
   VPC 10.0.0.0/16  |                   |
  +-----------------|-------------------|---------------------------+
  |                 |                   |                           |
  |  SUBNET PÚBLICA 10.0.101.0/24       | endpoint público da API   |
  |   +----------------+                |                           |
  |   |  NAT Gateway   |<---------------|---------+                 |
  |   |  (IP público)  |                          |                 |
  |   +--------+-------+                          |                 |
  |            | saída de mão única               |                 |
  |            v                                  |                 |
  |  SUBNET PRIVADA 10.0.1.0/24  (us-east-1a)     |                 |
  |   +---------------------------------------+   |                 |
  |   |  NODE 1              NODE 2           |   |                 |
  |   |  m5.large            m5.large         |---+ endpoint        |
  |   |  50 GB raiz          50 GB raiz       |     privado         |
  |   |                                       |                     |
  |   |  pods: kafka, kafka-connect,          |                     |
  |   |        delta-writer, data-generator   |                     |
  |   +--------+------------------+-----------+                     |
  |            |                  |                                 |
  |            | 5432             | PVC (criado em runtime)         |
  |            v                  v                                 |
  |   +----------------+   +----------------+                       |
  |   | RDS Postgres17 |   |   EBS gp3      |                       |
  |   | db.t4g.micro   |   |   (Kafka)      |                       |
  |   | privado        |   +----------------+                       |
  |   +----------------+                                            |
  |                                                                 |
  |  SUBNET PRIVADA 10.0.2.0/24  (us-east-1b)                       |
  |   (só existe para satisfazer o subnet group do RDS)             |
  |                                                                 |
  |  [ Gateway Endpoint S3 ] ---- rota privada, custo zero          |
  +-----------------|-----------------------------------------------+
                    |
              +-----+------+        +----------------+
              |  S3 Delta  |        |  ECR (4 repos) |
              +------------+        +----------------+
```

Fluxo dos dados quando tudo estiver de pé:

```
data-generator --INSERT/UPDATE/DELETE--> RDS Postgres
                                            |
                                        escreve WAL
                                            v
                            Debezium lê o WAL (replication slot)
                                            |
                                            v
                                     Kafka (tópicos CDC)
                                            |
                                            v
                                      delta-writer
                                            |
                                            v
                                    S3 (tabelas Delta)
```

---

## Ordem de execução

O Terraform monta um **grafo de dependências** lendo as referências entre recursos. Se `A` menciona `B.id`, então `B` é criado antes de `A`. Recursos sem relação entre si são criados **em paralelo** (10 por vez, por padrão).

Ordem real deste stack:

```
NÍVEL 0  (paralelo, sem dependência)
  data.aws_availability_zones
  aws_s3_bucket.delta
  aws_ecr_repository.this  (x4)
  data.aws_iam_policy_document.pod_identity_trust

NÍVEL 1
  module.vpc                       <- precisa de local.azs
  aws_s3_bucket_public_access_block, versioning, lifecycle
  aws_ecr_lifecycle_policy  (x4)
  aws_iam_role.ebs_csi
  aws_iam_role.delta_writer        <- precisa do ARN do bucket na policy

NÍVEL 2
  aws_vpc_endpoint.s3              <- route tables da VPC
  aws_db_subnet_group.postgres     <- subnets privadas
  aws_security_group.rds           <- vpc_id
  aws_db_parameter_group.postgres
  module.eks                       <- vpc_id + subnets   [~12 min]

NÍVEL 3
  aws_vpc_security_group_ingress_rule.rds_from_nodes  <- SG dos nodes
  aws_eks_pod_identity_association.ebs_csi            <- cluster_name
  aws_eks_pod_identity_association.delta_writer
  aws_db_instance.postgres         <- SG + subnet group + PG   [~8 min]

NÍVEL 4
  aws_eks_addon.ebs_csi            <- depends_on explícito
```

### Por que o `depends_on` explícito no addon

Este é o único ponto do stack onde a dependência **não** é inferível pelo código:

```hcl
resource "aws_eks_addon" "ebs_csi" {
  depends_on = [
    module.eks,
    aws_eks_pod_identity_association.ebs_csi,
    aws_iam_role_policy_attachment.ebs_csi,
  ]
}
```

São três problemas distintos sendo resolvidos:

**`module.eks`** — o recurso só referencia `module.eks.cluster_name`, que fica pronto assim que o *control plane* existe. Sem o `depends_on`, o Terraform criaria o addon em paralelo com o node group. Mas o addon EBS CSI instala um `Deployment` que precisa de um node para rodar. Sem nodes, ele fica em estado `DEGRADED`, e o Terraform espera até estourar timeout (20 min) e falhar. Referenciar o módulo inteiro força a espera pelos nodes.

**`aws_eks_pod_identity_association`** — o agente de Pod Identity injeta as credenciais AWS **no momento em que o pod é criado**. Se o controller do CSI subisse antes da associação existir, ele rodaria sem credencial e continuaria assim até alguém reiniciar os pods na mão. O sintoma seria um PVC eternamente `Pending` com `UnauthorizedOperation` nos eventos.

**`aws_iam_role_policy_attachment`** — criar a role não basta: ela precisa já ter a policy anexada. Sem isso existe uma janela em que a role existe mas não permite nada.

### Ordem entre as camadas

```
cd 01-infra     && terraform apply  # ~20 min
cd 02-images    && terraform apply  # ~5 min
cd 03-platform  && terraform apply  # ~8 min
```

Ou, da raiz do projeto, `make apply` — que faz exatamente isso.

Estritamente sequencial. A 02 lê o state da 01 para saber a URL do ECR. A 03 lê as duas para saber o endpoint do cluster e a referência das imagens.

---

## Ordem de destruição

O Terraform destrói na **ordem inversa** do grafo. Automático, não precisa de configuração.

```
cd 03-platform  && terraform destroy
cd 02-images    && terraform destroy
cd 01-infra     && terraform destroy
```

Ou `make destroy` da raiz.

**Destruir na ordem errada trava.** Se você rodar `destroy` no `01-infra` com o `03-platform` ainda de pé, o Terraform tenta apagar a VPC e recebe `DependencyViolation`, porque ainda existem ENIs (placas de rede) dos pods dentro das subnets.

### O que foi configurado para não sobrar nada

Cinco recursos se recusam a ser destruídos se estiverem "em uso". Cada um tem uma flag específica:

| Onde     | Flag                                  | Sem ela                                                                |
|---       |---                                    |---                                                                     |
| `s3.tf`  | `force_destroy = true`                | `BucketNotEmpty` — o S3 não apaga bucket com objetos dentro            |
| `ecr.tf` | `force_delete = true`                 | `RepositoryNotEmptyException` — não apaga repositório com imagens      |
| `rds.tf` | `skip_final_snapshot = true`          | O RDS exige um nome de snapshot final; sem ele, erro                   |
| `rds.tf` | `delete_automated_backups = true`     | Os backups automáticos sobrevivem à instância e continuam cobrando     |
| `rds.tf` | `deletion_protection = false`         | `InvalidParameterCombination` — a instância se recusa a ser apagada    |
| `iam.tf` | `force_detach_policies = true`        | `DeleteConflict` se alguma policy tiver sido anexada fora do Terraform |
| `eks.tf` | `encryption_config = null`            | Uma chave KMS ficaria em *pending deletion* por 7-30 dias, cobrando    |
| `eks.tf` | `create_cloudwatch_log_group = false` | O log group sobrevive ao cluster e retém logs cobrados                 |

`force_destroy` e `force_delete` são **perigosos em produção** — eles apagam dados sem perguntar. Aqui são corretos porque este é um ambiente descartável.

### ⚠️ O órfão que o Terraform NÃO resolve

Este é o único vazamento real da arquitetura, e ele nasce na camada 03.

O volume EBS do Kafka é criado em **runtime**, pelo driver CSI, quando o `StatefulSet` pede via `volumeClaimTemplate`. O Terraform nunca soube que ele existe — não está no state dele.

Consequência: `terraform destroy` no `03-platform` remove o `StatefulSet` e **deixa o PVC e o volume EBS para trás**. Você acha que destruiu tudo e continua pagando.

Pior: o Kubernetes, por padrão, *deliberadamente* preserva PVCs quando o StatefulSet é apagado. É uma decisão de design — assume-se que dado vale mais que aplicação.

Duas correções, ambas na camada 03:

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

`when_deleted = "Delete"` faz o PVC morrer junto com o StatefulSet; `reclaim_policy = "Delete"` faz o EBS morrer junto com o PVC. `when_scaled = "Retain"` mantém o disco ao reduzir réplicas, que é o comportamento seguro (reduzir de 3 para 1 não deve apagar dados de brokers).

**Confira sempre depois do destroy:**

```bash
aws ec2 describe-volumes \
  --filters Name=status,Values=available \
  --query 'Volumes[].{ID:VolumeId,GB:Size,Criado:CreateTime}' \
  --output table
```

`status=available` significa "existe e não está conectado a nada". Todo volume nessa lista é órfão. Um `gp3` de 20 GB esquecido custa ~US$ 1,60/mês para sempre.

### Outras falhas comuns de destroy

**`DependencyViolation` ao apagar a VPC.** Quando o cluster EKS é apagado, a AWS remove as ENIs que ele criou — mas às vezes com atraso de alguns minutos. Solução: esperar 5 minutos e rodar `terraform destroy` de novo. É idempotente.

**Um `Service` do tipo `LoadBalancer` na camada 03.** O Kubernetes cria um ELB e um security group que o Terraform desconhece. A VPC não é apagada enquanto eles existirem, e eles não somem sozinhos. Se a camada 03 usar `LoadBalancer`, é obrigatório destruí-la antes. Neste projeto não há nenhum — o acesso é via `kubectl port-forward`.

**Secret do RDS no Secrets Manager.** Com `manage_master_user_password`, o segredo é gerenciado pelo RDS e agendado para deleção junto com a instância. Ele fica ~7 dias em *scheduled deletion* antes de sumir. Isso é normal e não gera custo relevante.

---

## Como rodar

Esta é a primeira camada. Nada precisa existir antes dela.

```bash
cd terraform/01-infra

terraform init
terraform plan 
terraform apply
```

Não é preciso passar `-var-file`. O Terraform carrega sozinho o arquivo chamado
`terraform.tfvars` que estiver no diretório de trabalho, e cada camada tem o seu.

As variáveis de `shared.tf` não têm `default` de propósito. Se o `terraform.tfvars` sumir, o
Terraform pergunta o valor de cada uma interativamente em vez de assumir um palpite — um
`name_prefix` errado por engano criaria a infra inteira com nomes trocados.

Depois do apply:

```bash
aws eks update-kubeconfig \
  --region us-east-1 \
  --name project-cdc-eks

kubectl get nodes
```

### O que roda na sua máquina

Nada da infraestrutura. Vale deixar isso explícito, porque é fácil confundir.

Sua máquina roda apenas **clientes** — programas que montam uma requisição HTTPS, mandam para uma API na AWS e imprimem a resposta:

| Ferramenta  | Fala com               | O que roda localmente               |
|---          |---                     |---                                  |
| `terraform` | APIs da AWS            | só o binário que decide o que criar |
| `aws`       | APIs da AWS            | idem                                |
| `kubectl`   | endpoint da API do EKS | idem                                |

Os dois comandos acima são um bom exemplo. O `aws eks update-kubeconfig` **não conecta em lugar nenhum**: ele só escreve `~/.kube/config` com o endereço do cluster e a forma de autenticar. Já o `kubectl get nodes` faz uma chamada HTTPS ao control plane do EKS, que responde a lista — os nodes estão na AWS, sua máquina só perguntou.

É por isso que no diagrama lá em cima o notebook aparece **fora** da VPC, chegando pelo endpoint público da API.

**A única exceção do projeto** está na camada `02-images`: ela roda `docker build` de verdade, usando o Docker daemon da sua máquina para compilar as quatro imagens, e depois faz push para o ECR. Ali sua máquina faz trabalho computacional real — é a razão de aquela camada exigir Docker rodando.

(`kubectl port-forward`, usado para espiar o Kafka e o Connect, abre um túnel que passa pela sua máquina. Mas é ferramenta de inspeção, não parte do pipeline: o CDC continua rodando com o túnel fechado.)

---

# Arquivo por arquivo

## `versions.tf`

Declara **com que versões** de Terraform e de providers este código funciona, e configura o provider AWS.

```hcl
terraform {
  required_version = ">= 1.10"
  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "~> 6.0"
    }
  }
}
```

**`required_version = ">= 1.10"`** — versão mínima do binário `terraform`. Se alguém rodar com 1.5, o Terraform recusa antes de tocar em qualquer recurso.

**`source = "hashicorp/aws"`** — forma curta de `registry.terraform.io/hashicorp/aws`. O provider é o binário que traduz HCL em chamadas de API. Não é parte do Terraform: é baixado no `init` e fica em `.terraform/`.

**`version = "~> 6.0"`** — o operador `~>` chama-se *pessimistic constraint*. Ele permite subir o último número e trava o anterior:

| Constraint | Aceita                              | Recusa |
|---         |---                                  |---     |
| `~> 6.0`   | 6.1, 6.59, 6.99                     | 7.0    |
| `~> 6.0.0` | 6.0.1, 6.0.9                        | 6.1.0  |
| `>= 6.0`   | qualquer coisa acima, inclusive 8.0 | —      |

A razão: providers seguem *semantic versioning*. Mudança de major (6 → 7) pode remover argumentos e quebrar o código. Minor e patch são compatíveis.

**`.terraform.lock.hcl`** — gerado no `init`, registra a versão exata resolvida (aqui, 6.59.0) e os hashes criptográficos do binário. **Deve ir para o Git.** É ele que garante que sua máquina e a de outra pessoa usem exatamente o mesmo provider. Para atualizar: `terraform init -upgrade`.

```hcl
provider "aws" {
  region = var.region
  default_tags {
    tags = local.tags
  }
}
```

**`region`** — todos os recursos nascem aqui. Note que IAM e S3 são serviços globais, mas ainda assim precisam de uma região para o endpoint da API.

**`default_tags`** — aplica as tags a **todo** recurso que suporte tags, sem repetir em cada bloco. Serve para três coisas na prática: rastrear custo no Cost Explorer (filtrando por `Project`), encontrar recursos órfãos (`aws ec2 describe-instances --filters Name=tag:Project,Values=project-cdc`), e deixar claro para outra pessoa que aquilo é gerenciado por Terraform e não deve ser editado no console.

### Onde estão as credenciais?

Não estão no código, e não devem estar. O provider procura, nesta ordem:

1. Variáveis `AWS_ACCESS_KEY_ID` / `AWS_SECRET_ACCESS_KEY`
2. `~/.aws/credentials` (perfil `default`, ou o de `AWS_PROFILE`)
3. Role da instância EC2 / task ECS, se estiver rodando na AWS

Para conferir com quem você está autenticado: `aws sts get-caller-identity`.

### Onde fica o state

Não há bloco `backend` nenhum aqui. Na ausência dele, o Terraform usa o backend padrão — o **local** — e grava um arquivo `terraform.tfstate` na própria pasta da camada.

Vale entender o que é esse arquivo, porque quase todo problema sério de Terraform passa por ele.

O state é o **caderno de anotações** do Terraform. Quando você roda `apply`, ele anota: "criei o cluster `project-cdc-eks`, o RDS `db-abc123`, o bucket `project-cdc-delta-x7k2`", junto com todos os atributos de cada recurso. No `apply` seguinte, ele compara o caderno com o que você escreveu em HCL e com o que existe de fato na AWS, e decide o que criar, alterar ou apagar. No `destroy`, é o caderno que diz o que apagar.

Note que isso não tem nada a ver com **onde a infraestrutura roda**. EKS, RDS e S3 estão na AWS de qualquer forma. O backend só decide onde mora o caderno.

**A consequência de ser local:** o arquivo existe apenas na máquina que rodou o `apply`. Se você perdê-lo, o Terraform esquece que criou tudo. Ele não redescobre sozinho — você fica com cluster, banco e VPC vivos, cobrando na fatura, e sem forma direta de destruí-los (a saída é `terraform import`, recurso por recurso).

**Por que este projeto aceita esse risco:** ele é feito para subir e descer inteiro, da sua máquina, num ciclo curto. O `.gitignore` ignora `*.tfstate` — e deve ignorar mesmo, porque o state contém **a senha do RDS em texto claro**.

A alternativa é um *remote backend* (`backend "s3"`), que move o caderno para um bucket criptografado. Ele passa a ser obrigatório em dois cenários:

- **pipeline de CI** — o runner é descartado no fim do job e leva o state junto. Na execução seguinte o Terraform acha que nunca criou nada e tenta criar tudo de novo;
- **mais de uma pessoa** — cada uma teria um caderno diferente da mesma infra.

O custo é que o bucket precisa existir *antes* do `terraform init`, o que exige criá-lo fora deste código.

### Não está no código

**`profile`** — para alternar entre contas AWS: `profile = "cliente-x"`.

**`alias`** — para criar recursos em mais de uma região no mesmo stack. Ex.: réplica de bucket em outra região.

**`assume_role`** — para assumir uma role em outra conta antes de criar recursos. Padrão em ambientes com conta separada por ambiente.

---

## `shared.tf` e `terraform.tfvars`

Declaram e preenchem as variáveis usadas pelas **três** camadas. Existe um arquivo real de cada,
em `terraform/`, e as camadas os alcançam por **symlink**:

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

Um *symlink* é um arquivo que guarda apenas um caminho: ao lê-lo, o sistema operacional entrega o
conteúdo do arquivo apontado. No `ls -la` ele aparece com `l` nas permissões e uma seta `->`.

### Por que essa estrutura

Cada diretório Terraform é uma *root module* independente, com state próprio, e só enxerga
arquivos `.tf` do **próprio diretório**. Não existe herança entre pastas irmãs. O symlink resolve
isso sem duplicar conteúdo: as três camadas leem o mesmo arquivo, e alterar uma variável é
alterar um lugar só.

O arquivo de valores se chama `terraform.tfvars` porque esse nome é carregado **automaticamente**
pelo Terraform a partir do diretório de trabalho. É o que permite rodar `terraform plan` sem
passar `-var-file`.

### Se um link se perder

```bash
cd terraform
for d in 01-infra 02-images 03-platform; do
  ln -sf ../shared.tf        "$d/shared.tf"
  ln -sf ../terraform.tfvars "$d/terraform.tfvars"
done
```

---                             |---                                                |
| `region`                       | provider, endpoint do S3, comando de token do EKS |
| `name_prefix`                  | prefixo de todo nome de recurso                   |
| `kubernetes_version`           | versão do control plane                           |
| `cdc_namespace`                | namespace na associação de Pod Identity           |
| `delta_writer_service_account` | ServiceAccount na associação de Pod Identity      |
| `image_tag`                    | não usada aqui                                    |

As duas do meio são o **contrato** com a camada 03: ela precisa criar a ServiceAccount com exatamente esse nome, nesse namespace, ou o pod não recebe as credenciais do S3.

### Não está no código

**`sensitive = true`** — impede que o valor apareça no output do `plan` e do `apply`. Útil se alguma variável carregasse segredo. Aqui nenhuma carrega — a senha do RDS é gerada pela AWS.

**`validation`** — permite recusar valores inválidos com mensagem clara:

```hcl
variable "region" {
  type = string
  validation {
    condition     = can(regex("^[a-z]{2}-[a-z]+-[0-9]$", var.region))
    error_message = "Formato invalido. Ex.: us-east-1."
  }
}
```

Sem isso, um erro de digitação (`us-east1`) só é descoberto quando a chamada de API falha, com mensagem obscura.

---

## `variables.tf`

Variáveis específicas desta camada, todas com default. A ideia é que o `apply` funcione sem configuração, e você ajuste só o que precisar.

### `vpc_cidr` — default `10.0.0.0/16`

CIDR = *Classless Inter-Domain Routing*. É a notação `endereço/prefixo`, onde o número após a barra diz **quantos bits iniciais são fixos**.

```
10.0.0.0/16
└────┬───┘└┬┘
  endereço  16 bits fixos (10.0), 16 bits livres

Endereços possíveis: 2^16 = 65.536
Faixa: 10.0.0.0 até 10.0.255.255
```

Quanto **maior** o número, **menor** a rede:

| CIDR  | IPs    | Uso típico           |
|---    |---     |---                   |
| `/16` | 65.536 | uma VPC inteira      |
| `/24` | 256    | uma subnet           |
| `/28` | 16     | subnet mínima na AWS |
| `/32` | 1      | um IP específico     |

Usamos `10.0.0.0/16` porque `10.0.0.0/8` é faixa privada (RFC 1918) — não roteável na internet, livre para uso interno.

**Quando mudar:** se você for conectar esta VPC a outra rede (peering, VPN, Transit Gateway), os CIDRs **não podem se sobrepor**. Se a rede da empresa já usa `10.0.0.0/16`, escolha `10.20.0.0/16`.

**Falha:** CIDR muito pequeno. O VPC CNI do EKS dá **um IP da VPC para cada pod** — não é rede virtual sobreposta como em outros CNIs. Com `/16` você tem folga enorme, mas com `/22` numa subnet `/26` você fica sem IP e vê pods travados em `Pending` com `failed to assign an IP address`.

### `node_instance_type` — default `m5.large`

Nomenclatura EC2:

```
m5.large
│ │  └── tamanho (nano < micro < small < medium < large < xlarge < 2xlarge...)
│ └───── geração (5 = quinta)
└─────── família: m = balanceado, c = CPU, r = memória, t = burstable
```

`m5.large` = 2 vCPU, 8 GB RAM. Com 2 nodes: 16 GB no total.

Orçamento de memória do projeto:

```
Kafka (JVM)            1,5 GB
Kafka Connect (JVM)    1,5 GB
delta-writer (Python)  0,5 GB
data-generator (Go)    0,1 GB
kube-system            1,0 GB   (coredns, vpc-cni, kube-proxy, ebs-csi)
                       ───────
                       4,6 GB
```

Cabe folgado. A folga não é desperdício: as JVMs pedem memória em picos (garbage collection, snapshot inicial do Debezium) e o Kubernetes reserva parte da RAM do node para o próprio sistema.

### Por que não `t3.medium`

O projeto de exemplo usava `t3.medium`. Aqui não serve, por dois motivos independentes.

**1. Memória.** `t3.medium` tem **4 GB**, e o node reserva parte disso para o próprio sistema (kubelet, containerd, kube-reserved). Sobram ~3 GB utilizáveis por node.

```
Kafka (JVM)            1,5 GB
Kafka Connect (JVM)    1,5 GB
                       ───────
                       3,0 GB   já estourou um node inteiro
```

O projeto de MLOps rodava **uma** aplicação Python leve. Este roda **duas JVMs** lado a lado, cada uma com heap de 1 GB mais o que a JVM usa fora do heap. Não cabe.

O sintoma seria `OOMKilled` em loop, e a mensagem não diz "falta RAM" — diz apenas `Exit Code: 137`.

**2. CPU burstable.** A família `t` é *burstable*: você tem uma fração de CPU garantida (30% no `t3.medium`) e acumula créditos quando usa menos. Ao acabarem os créditos, o node é limitado à baseline.

Isso é ótimo para carga esporádica — um servidor MLflow que fica ocioso entre experimentos. É ruim para este projeto: Kafka e Connect consomem CPU **continuamente**, mesmo parados (garbage collection, heartbeats, polling do WAL). Os créditos se esgotam e tudo fica lento **sem erro nenhum aparecer**. O sintoma é "está estranhamente devagar", que é péssimo de diagnosticar enquanto se aprende a ferramenta.

`m5.large` dá 8 GB e CPU dedicada, sem crédito para acabar.

**Alternativa `t3.large`** — 8 GB, resolve a memória, ~15% mais barato. Mas continua burstable, então o problema 2 permanece. Vale se o custo apertar e você aceitar o risco de degradação silenciosa.

**Falha:** instância pequena demais. Com `t3.small` (2 GB), o Kafka sobe, o Connect sobe, e o segundo a pedir memória leva `OOMKilled`. O pod reinicia em loop (`CrashLoopBackOff`) e a mensagem não diz "falta RAM" — diz apenas `Exit Code: 137`.

### `node_count` — default `2`

Vira `min_size`, `max_size` e `desired_size` no node group. Iguais entre si = tamanho fixo, sem autoscaling.

Autoscaling exigiria instalar Cluster Autoscaler ou Karpenter no cluster — mais uma peça a operar, sem ganho num workload de carga constante.

**Falha com `node_count = 1`:** durante um upgrade ou substituição de node, não há para onde mover os pods. O cluster fica todo fora do ar. Dois é o mínimo razoável.

### `node_disk_size` — default `50`

Volume **raiz** de cada node. Não confundir com o volume do Kafka, que é um PVC separado.

O que ocupa esse disco:

```
Sistema (AL2023)                  ~3 GB
Imagens Docker                   ~10 GB   4 imagens, camadas compartilhadas
Logs de container                 ~2 GB
emptyDir de pods                 variável
```

O default da AMI é 20 GB. É apertado: quando o disco passa de 85%, o kubelet entra em `DiskPressure` e começa a **despejar pods** — inclusive pods sem relação com o problema.

**Atenção — armadilha do módulo:** o argumento `disk_size` do node group **é ignorado em silêncio**. O módulo usa launch template customizado por padrão (`use_custom_launch_template = true`), e nesse modo ele anula o `disk_size`. Você aplicaria, veria `Apply complete`, e teria nodes com 20 GB. Por isso o código usa `block_device_mappings`.

### `db_instance_class` — default `db.t4g.micro`

```
db.t4g.micro
│  │ │  └── tamanho
│  │ └───── g = Graviton (processador ARM da AWS, ~20% mais barato)
│  └─────── t4 = quarta geração burstable
└────────── db = RDS
```

2 vCPU, 1 GB RAM. Suficiente para ~3,5 operações por segundo do `data-generator`.

**Quando mudar:** se o snapshot inicial do Debezium ficar lento com tabelas grandes, ou se você aumentar muito a carga, vá para `db.t4g.small` (2 GB).

### `db_allocated_storage` — default `20`

20 GB é o **mínimo** do RDS para `gp3`. Não adianta pedir 10.

Um detalhe de desempenho: em `gp3` no RDS, volumes abaixo de 400 GB recebem 3.000 IOPS e 125 MB/s de baseline. Acima disso, é possível provisionar mais.

**Falha:** disco cheio no RDS **trava todas as escritas**, e o banco entra em `storage-full`. A causa mais provável aqui não é volume de dados — é WAL acumulado por replication slot abandonado. Por isso existe a variável abaixo.

### `db_engine_version` — default `"17"`

Usada em **dois lugares**, e é por isso que virou variável:

```hcl
engine_version = var.db_engine_version              # "17"
family         = "postgres${var.db_engine_version}" # "postgres17"
```

Se fossem valores fixos e você mudasse só um, o apply falharia com `InvalidParameterCombination` — a família do parameter group precisa casar com a versão do engine.

Informar só o major (`"17"`) faz o RDS escolher o minor mais recente disponível.

**Falha:** upgrade de major (17 → 18) não é uma troca simples. Exige `allow_major_version_upgrade = true` e uma nova família de parameter group. O Terraform vai querer recriar o parameter group; planeje.

### `db_name` — default `"main_movie"`

Nome da base criada dentro da instância. **Precisa bater** com o `DB_NAME` do `data-generator/.env`, que hoje é `main_movie`.

Diferença importante: `identifier` é o nome da *instância* na AWS (aparece no console); `db_name` é o nome da *base de dados* dentro do Postgres (o que vem depois da barra na connection string).

```
postgresql://postgres:senha@project-cdc-postgres.abc.us-east-1.rds.amazonaws.com:5432/main_movie
             └──┬───┘         └──────────────── identifier ────────────────────┘      └──┬────┘
             username                                                                 db_name
```

### `db_username` — default `"postgres"`

Usuário master. **A senha não está aqui** — é gerada pela AWS.

**Falha:** o RDS **reserva** alguns nomes e recusa a criação com eles: `admin`, `rdsadmin`, `rdsrepladmin`, entre outros. O erro é `MasterUsername admin cannot be used as it is a reserved word`.

### `db_max_slot_wal_keep_size_mb` — default `8192`

Esta é a variável mais importante do arquivo, e a que menos parece.

Um *replication slot* é um marcador que o Postgres guarda dizendo "o cliente `debezium` só leu até a posição X do WAL — **não apague nada a partir daí**". É isso que garante que o Debezium possa ficar fora do ar 10 minutos e voltar sem perder nenhuma mudança.

A contrapartida: se o Debezium ficar fora do ar por **horas ou dias**, o Postgres continua acumulando WAL. Ele nunca desiste sozinho. O disco enche, e o banco para de aceitar escrita.

Este é um dos jeitos clássicos de derrubar um Postgres em produção.

Com o teto de 8 GB num disco de 20 GB, ao ultrapassar o limite o Postgres **invalida o slot**. O que acontece então:

- o CDC quebra — o Debezium não encontra mais a posição onde parou;
- ele refaz o snapshot completo do Postgres ao voltar;
- **o banco continua de pé.**

É a troca certa: perder continuidade do CDC (recuperável) em vez de derrubar o banco (não recuperável sem intervenção).

**Regra:** mantenha bem abaixo de `db_allocated_storage`. Com 20 GB de disco, 8 GB deixa margem para dados, índices e arquivos temporários.

**Como monitorar:**

```sql
SELECT slot_name, active, wal_status,
       pg_size_pretty(pg_wal_lsn_diff(pg_current_wal_lsn(), restart_lsn)) AS atraso
FROM pg_replication_slots;
```

`active = false` com `atraso` crescendo é o alarme. `wal_status = 'lost'` significa que o slot já foi invalidado.

### `ecr_repositories` — default com 4 nomes

```hcl
default = ["kafka", "kafka-connect", "delta-writer", "data-generator"]
```

Uma lista percorrida com `for_each` cria os quatro repositórios. Adicionar um quinto é acrescentar uma string — sem novo bloco de recurso.

**Por que não há repositório `debezium`:** Debezium **não é um serviço separado**. É um *plugin* que roda dentro do Kafka Connect — um conjunto de arquivos `.jar` no classpath do processo Java.

```
Pod kafka-connect
└── processo Java (Kafka Connect)
    └── /kafka/connect/debezium-connector-postgres/
        ├── debezium-connector-postgres-3.x.jar
        ├── debezium-core-3.x.jar
        └── postgresql-42.x.jar
```

Não existe "pod do Debezium". Existe um pod do Kafka Connect com o plugin dentro. Uma imagem, não duas.

---

## `locals.tf`

`locals` são **valores calculados**. Diferença para `variable`:

|                                  | `variable`                    | `local`          |
|---                               |---                            |---               |
| Quem define                      | quem roda (`-var`, `.tfvars`) | o próprio código |
| Pode referenciar recursos        | não                           | sim              |
| Aparece em `terraform plan -var` | sim                           | não              |

Use `local` quando o valor é derivado de outra coisa e não faz sentido alguém sobrescrever.

```hcl
data "aws_availability_zones" "available" {
  state = "available"
}
```

Um `data source` **lê** algo que já existe na AWS, sem criar nada. Aqui, a lista de AZs da região.

**AZ** = *Availability Zone*, um ou mais datacenters fisicamente separados dentro de uma região. `us-east-1` tem 6.

Por que consultar em vez de escrever `["us-east-1a", "us-east-1b"]`: o código passa a funcionar em qualquer região sem edição. Trocar `region` para `sa-east-1` e aplicar simplesmente funciona.

**Detalhe pouco conhecido:** os nomes de AZ são **embaralhados por conta**. A `us-east-1a` da sua conta pode ser um datacenter físico diferente da `us-east-1a` de outra conta. A AWS faz isso para distribuir carga. Só importa quando duas contas precisam colocar recursos no mesmo datacenter físico — aí se usa `availability_zone_id` (`use1-az1`), que é estável.

```hcl
azs = slice(data.aws_availability_zones.available.names, 0, 2)
```

`slice(lista, início, fim)` — pega do índice 0 até o 2 (exclusivo), ou seja, os dois primeiros nomes.

**Por que 2 AZs:** o RDS **exige** que o subnet group tenha subnets em no mínimo duas AZs, mesmo quando a instância é single-AZ. É a única razão da segunda AZ existir neste projeto.

```hcl
node_subnet_ids = [module.vpc.private_subnets[0]]
```

O node group fica em **uma AZ só**, a primeira. Três motivos:

**1. Volumes EBS são zonais.** Um volume criado na `us-east-1a` só pode ser conectado a instâncias da `us-east-1a`. Se o seu node morre e o Auto Scaling Group sobe o substituto na `us-east-1b`, o pod do Kafka **não pode ser agendado em lugar nenhum**. Fica `Pending` para sempre, com o evento `volume node affinity conflict`. Você tem um cluster saudável, um node vazio, e um pod que nunca sobe.

**2. Custo de tráfego cross-AZ.** A AWS cobra ~US$ 0,01/GB em cada direção entre AZs. Num pipeline de streaming, onde Kafka, Connect e delta-writer conversam continuamente, isso vira linha visível na fatura.

**3. Latência.** Intra-AZ é menor que inter-AZ.

**O que se perde:** se a `us-east-1a` inteira cair, o cluster todo cai. Em produção seria inaceitável. Num ambiente de aprendizado, é irrelevante — e um multi-AZ mal feito é *pior* que um single-AZ honesto, porque dá falsa sensação de resiliência e ainda cobra mais.

### O que aconteceria ao usar as duas subnets

Vale destrinchar, porque a mudança parece inofensiva e não é:

```hcl
node_subnet_ids = [module.vpc.private_subnets[0], module.vpc.private_subnets[1]]
```

**Mecanicamente**, esse valor alimenta uma linha só, `subnet_ids` do node group em `eks.tf`. Por baixo o node group é um Auto Scaling Group, e um ASG com duas subnets aplica **balanceamento automático entre AZs**: com `node_count = 2`, o resultado é um node em cada zona. O control plane do EKS não muda em nada — ele já recebe as duas subnets em `eks.tf`.

**No apply**, depende do estado. Do zero, é trivial: o node group nasce espalhado. Com o cluster no ar, é destrutivo — a API do EKS não sabe alterar subnets de um node group existente (`UpdateNodegroupConfig` aceita labels, taints e scaling, não subnets), então o provider marca o campo como `ForceNew`:

```
# ...aws_eks_node_group.this[0] must be replaced
~ subnet_ids = [...] # forces replacement
```

Node group destruído e recriado: os 2 nodes somem de uma vez, todos os pods são despejados, e não há capacidade sobrando para reagendar durante a troca. É indisponibilidade total até os novos nodes registrarem.

**O problema que fica**, mesmo depois de tudo subir, é o volume do Kafka. A StorageClass usa `volume_binding_mode = "WaitForFirstConsumer"`, que evita o erro clássico: o EBS só é criado depois que o scheduler escolhe o node, então ele sempre nasce na AZ certa. A primeira subida funciona. O conflito aparece no **segundo agendamento** — o PV carrega `nodeAffinity` para a zona onde nasceu, e o PVC é retido (`when_scaled = "Retain"`). Se o node de `1a` morrer e o pod for reagendado para o node de `1b`:

```
0/2 nodes are available: 1 node(s) had volume node affinity conflict,
1 node(s) didn't match Pod's node affinity/selector.
```

Não é transitório. Com `replicas = 1` e sem `topologySpreadConstraints`, é uma moeda a cada reciclagem de node, e a saída é apagar o PVC (perdendo os dados) ou forçar um node de volta na zona do volume.

**E a resiliência esperada não vem**, porque tudo que importa continua ancorado numa AZ só:

| Componente         | Onde vive             | Se a AZ do NAT cair                        |
|---                 |---                    |---                                         |
| NAT Gateway        | `1a` (single)         | node de `1b` perde saída e não puxa imagem |
| Volume do Kafka    | onde nasceu           | dados indisponíveis se era `1a`            |
| Kafka              | `replicas = 1`        | não há réplica para assumir                |
| RDS Postgres       | `multi_az = false`    | a fonte do CDC sai do ar                   |
| delta-writer, Connect | stateless          | sobrevivem, sem nada para consumir         |

O saldo seria um node vivo em `1b`, sem rede de saída, sem broker e sem banco — depois de pagar tráfego cross-AZ o mês inteiro.

**O que se ganharia de fato** são duas coisas menores, mas reais: `InsufficientInstanceCapacity` é por AZ, então o node group passa a ter para onde crescer quando uma zona esgota; e o raio de uma falha de hardware individual diminui, desde que o pod afetado não tenha PVC.

**Se ainda assim quiser espalhar**, o mínimo para não quebrar o Kafka é prendê-lo a uma zona, deixando só os pods stateless usarem as duas. Basta somar um `match_expressions` ao `nodeAffinity` que a camada 03 já monta:

```hcl
match_expressions {
  key      = "topology.kubernetes.io/zone"
  operator = "In"
  values   = ["us-east-1a"]
}
```

**Quando mudar de verdade:** para produção, as duas subnets **mais** `one_nat_gateway_per_az = true`, `multi_az = true` no RDS e 3 brokers Kafka com `replicationFactor = 3`. Aí a resiliência vem da replicação do Kafka, não do disco, e a distribuição dos nodes passa a comprar alguma coisa.

---

## `network.tf`

### O módulo VPC

```hcl
module "vpc" {
  source  = "terraform-aws-modules/vpc/aws"
  version = "6.6.1"
}
```

Um **módulo** é código Terraform reutilizável. Este é oficial da comunidade e cria, a partir de ~15 linhas, cerca de 30 recursos: VPC, subnets, internet gateway, NAT, tabelas de rota, associações, EIPs.

**Versão travada** (`6.6.1`, não `~> 6.0`) porque módulos mudam nomes de argumentos entre versões com mais liberdade que providers. Um `init -upgrade` desavisado pode quebrar o código.

### Onde ler a documentação de um módulo

O `source` mapeia direto para uma URL do registry:

```
source  = "terraform-aws-modules/vpc/aws"
version = "6.6.1"

https://registry.terraform.io/modules/terraform-aws-modules/vpc/aws/6.6.1
                                      └────────┬────────┘ └┬┘ └┬┘ └──┬──┘
                                            namespace    nome prov. versão
```

Sempre inclua a versão na URL. A página padrão mostra a última publicada, que pode aceitar argumentos que a `6.6.1` não conhece. Na aba **Inputs** ficam todas as variáveis; na **Outputs**, tudo que o módulo devolve (`vpc_id`, `private_subnets`, `private_route_table_ids`).

**O melhor caminho, porém, é o código local.** O `init` já baixou o módulo:

```
.terraform/modules/vpc/variables.tf   todos os inputs, com defaults
.terraform/modules/vpc/outputs.tf     todos os outputs
.terraform/modules/vpc/main.tf        o que ele realmente cria
```

A página do registry é **gerada** desses arquivos (via `terraform-docs`), então nunca tem mais informação que o fonte — e o fonte responde as perguntas que a doc não responde. Exemplo real: para saber quantas route tables privadas existem com `single_nat_gateway = true`, não há nada na doc; está em `main.tf`, na expressão `nat_gateway_count`.

Para **funções da linguagem**, como `cidrsubnet`, a fonte é outra — elas não pertencem a módulo nem a provider:

```
https://developer.hashicorp.com/terraform/language/functions/cidrsubnet
                                                             └───┬────┘
                                                          nome da função
```

E para experimentar sem aplicar nada, existe o `terraform console`:

```bash
terraform console
> cidrsubnet("10.0.0.0/16", 8, 101)
"10.0.101.0/24"
> slice(["a","b","c"], 0, 2)
["a", "b"]
```

Ele avalia qualquer expressão HCL, inclusive `local.azs` e `module.vpc.vpc_id` quando já existe state. É a melhor ferramenta de estudo do Terraform.

### Subnets

Antes das subnets, uma distinção que organiza tudo o mais:

| Recurso    | Escopo       | Consequência                                    |
|---         |---           |---                                              |
| **VPC**    | **Regional** | existe em `us-east-1` inteira, todas as AZs     |
| **Subnet** | **Zonal**    | vive em **uma** AZ, escolhida na criação, para sempre |

A VPC é só um espaço de endereçamento (`10.0.0.0/16`) mais um roteador implícito — ela não fica em AZ nenhuma. Quem materializa presença física numa zona é a subnet.

Por isso `azs = local.azs` não configura a VPC: define **em quais AZs o módulo vai espalhar as subnets**. O módulo faz o pareamento por índice — o primeiro CIDR da lista vai para a primeira AZ, o segundo para a segunda.

```hcl
private_subnets = [cidrsubnet(var.vpc_cidr, 8, 1), cidrsubnet(var.vpc_cidr, 8, 2)]
public_subnets  = [cidrsubnet(var.vpc_cidr, 8, 101), cidrsubnet(var.vpc_cidr, 8, 102)]
```

`cidrsubnet(prefixo, bits_adicionais, número)` calcula sub-redes:

```
cidrsubnet("10.0.0.0/16", 8, 1)   -> 10.0.1.0/24
                          │  └── qual sub-rede (a de número 1)
                          └───── /16 + 8 = /24
```

Somar 8 bits à máscara dá 8 bits de seleção, ou seja **2⁸ = 256 sub-redes `/24` possíveis**, numeradas de 0 a 255. Como a fronteira caiu exatamente no octeto, o número da rede aparece literalmente no terceiro octeto do endereço — `101` vira `10.0.101.0/24`. Isso é coincidência conveniente desta máscara, não regra geral: com `cidrsubnet("10.0.0.0/16", 4, 1)` o resultado seria `10.16.0.0/20`.

A numeração `1, 2` para privadas e `101, 102` para públicas é convenção pura. Ela deixa a faixa de `10.0.3.0/24` até `10.0.100.0/24` livre, para acrescentar subnets privadas depois sem esbarrar nas públicas.

Resultado:

```
10.0.1.0/24     privada  us-east-1a   nodes + RDS
10.0.2.0/24     privada  us-east-1b   RDS
10.0.101.0/24   pública  us-east-1a   NAT Gateway
10.0.102.0/24   pública  us-east-1b   —
```

Por que usar a função em vez de escrever os valores: se você trocar `vpc_cidr` para `10.20.0.0/16`, as subnets se recalculam sozinhas. Com valores fixos, ficariam inconsistentes e o apply falharia com `CIDR is not within VPC CIDR`.

**Quantos IPs cabem numa subnet `/24`:** 256 no total, menos 5 que a AWS reserva (rede, gateway, DNS, futuro, broadcast) = **251 utilizáveis**.

Isso importa porque o VPC CNI do EKS dá **um IP da VPC por pod**. Conta de capacidade para `m5.large`: 3 ENIs × (10 IPs − 1) + 2 = **29 pods por node**. Com 2 nodes, 58 pods — bem abaixo de 251. Sem aperto.

**Pública vs privada** — a diferença é só a tabela de rota:

```
Subnet PÚBLICA           Subnet PRIVADA
0.0.0.0/0 -> IGW         0.0.0.0/0 -> NAT
```

Não é um atributo do recurso. É o destino do tráfego que sai.

### NAT Gateway

```hcl
enable_nat_gateway = true
single_nat_gateway = true
```

**NAT** = *Network Address Translation*. Ele traduz o IP privado de quem sai (`10.0.1.42`) pelo IP público dele próprio, faz a requisição, e devolve a resposta.

**É de mão única.** O NAT **não** dá IP público aos nodes e **não** permite que alguém da internet chegue neles. Ele só devolve resposta de conexão que o node iniciou.

```
Node (10.0.1.42) --> NAT (54.x.x.x) --> Internet --> resposta volta

Internet --X--> NAT     (não sabe para quem entregar; bloqueado)
```

O que realmente precisa de saída:

| Quem                 | Alcança | Para quê                                  |
|---                   |---      |---                                        |
| kubelet / containerd | ECR     | baixar as imagens da camada 02            |
| kubelet              | S3      | as camadas das imagens do ECR ficam em S3 |
| EBS CSI driver       | API EC2 | `CreateVolume`, `AttachVolume`            |
| delta-writer         | S3      | gravar as tabelas Delta                   |

Nenhum é "internet" de verdade — são serviços da própria AWS. Mas o caminho padrão até eles passa por fora da VPC.

**`single_nat_gateway = true`** — um NAT para as duas AZs, em vez de um por AZ. Metade do custo (~US$ 32/mês em vez de ~US$ 64). Se a AZ do NAT cair, as duas subnets privadas perdem saída — aceitável aqui, já que o node group também vive numa AZ só.

**Falha:** esquecer o NAT com nodes em subnet privada. O node sobe, entra no cluster, e todo pod fica em `ErrImagePull`. O erro fala de timeout ao contatar o ECR, não de rede — leva tempo até se perceber que falta rota de saída.

**Uma consequência silenciosa do `single_nat_gateway`:** ele muda também o número de **tabelas de rota privadas**. O módulo cria uma por NAT (`main.tf`, `nat_gateway_count`), então aqui existe **uma só**, compartilhada pelas duas subnets privadas. Isso reaparece logo abaixo, no endpoint de S3.

### DNS da VPC

```hcl
enable_dns_support   = true
enable_dns_hostnames = true
```

São duas coisas diferentes, e ambas são pré-requisito do EKS — o cluster não sobe sem elas.

**`enable_dns_support`** liga o resolvedor DNS da própria VPC, que fica sempre no segundo IP do bloco (aqui, `10.0.0.2`). Sem ele nada dentro da VPC resolve nome nenhum: nem o endpoint do RDS, nem `s3.amazonaws.com`, e o CoreDNS do cluster não tem para onde encaminhar consultas externas. Na prática nunca se desliga.

**`enable_dns_hostnames`** faz duas coisas: dá nome DNS interno a cada instância (`ip-10-0-1-42.ec2.internal`) e — o que importa de verdade — faz nomes públicos de serviços AWS resolverem para o **IP privado** quando consultados de dentro da VPC.

O efeito é concreto. O RDS entrega um endpoint como `project-cdc-postgres.abc123.us-east-1.rds.amazonaws.com`. Consultado de fora, resolveria para IP público. Consultado de dentro da VPC com esta flag, resolve para o IP privado da instância, e o tráfego do Debezium até o Postgres nunca sai da VPC.

O mesmo mecanismo sustenta o endpoint da próxima seção: **sem `enable_dns_hostnames`, o Gateway Endpoint de S3 não funciona**, porque o nome `s3.us-east-1.amazonaws.com` continuaria resolvendo para o IP público e o pacote iria pelo NAT.

### Gateway Endpoint de S3

```hcl
resource "aws_vpc_endpoint" "s3" {
  vpc_endpoint_type = "Gateway"
  route_table_ids   = module.vpc.private_route_table_ids
}
```

Um **VPC Endpoint** cria caminho privado da VPC até um serviço AWS, sem passar pela internet. Dois tipos:

|               | Gateway             | Interface                    |
|---            |---                  |---                           |
| Serviços      | só S3 e DynamoDB    | quase todos                  |
| Como funciona | rota na route table | ENI com IP privado na subnet |
| Custo         | **zero**            | ~US$ 7/mês cada              |

Este é Gateway, então é **grátis**. Duas razões para tê-lo mesmo com NAT:

**1. Custo de tráfego.** Sem ele, cada byte que o delta-writer grava no S3 atravessa o NAT a US$ 0,045/GB. Com ele, o tráfego é interno e não custa nada. Num pipeline de streaming contínuo, isso é a diferença entre uma linha visível na fatura e zero.

**2. Pull de imagem mais rápido.** As camadas das imagens do ECR ficam em S3.

**Como ele funciona por dentro.** Um Gateway Endpoint não é servidor nem ENI — não tem IP e não custa nada porque é apenas **uma entrada de rota**. Ao criá-lo, a AWS injeta nas route tables indicadas:

```
0.0.0.0/0    -> nat-xxxxx     (rota que já existia)
pl-63a5400   -> vpce-xxxxx    (injetada pelo endpoint)
```

`pl-63a5400` é uma **prefix list**, uma lista gerenciada pela AWS com todas as faixas de IP do S3 naquela região. Como ela é muito mais específica que `0.0.0.0/0`, vence no *longest prefix match* e o tráfego para o S3 passa a ir direto pela rede interna da AWS. Todo o resto continua saindo pelo NAT, sem alteração.

```hcl
route_table_ids = module.vpc.private_route_table_ids
```

Este argumento é o coração do recurso: **a rota só aparece nas route tables listadas aqui**. Como `single_nat_gateway = true` faz o módulo criar uma única route table privada, esse output tem **um elemento só**, e ele cobre as duas subnets privadas. As públicas ficam de fora de propósito — já têm rota direta pelo IGW e não pagam NAT.

**Limitações que valem saber:**

| Limitação                       | Efeito                                                        |
|---                              |---                                                            |
| Só funciona **de dentro da VPC**| cliente externo não usa esse caminho                          |
| Só a **mesma região**           | bucket em `sa-east-1` volta a sair pelo NAT                   |
| Só **S3 e DynamoDB**            | ECR exige endpoints do tipo Interface, que são pagos          |

Sobre o ECR: as chamadas de API (`ecr.api`, `ecr.dkr`) continuam passando pelo NAT, mas o download das camadas se beneficia deste endpoint, porque elas moram em S3.

O argumento opcional `policy` permitiria restringir quais buckets são alcançáveis pelo endpoint. Não é usado aqui — vale a policy padrão, permissiva, e o controle de acesso fica todo no IAM role `delta_writer`.

### Tags de subnet

```hcl
public_subnet_tags  = { "kubernetes.io/role/elb" = "1" }
private_subnet_tags = { "kubernetes.io/role/internal-elb" = "1" }
```

O AWS Load Balancer Controller **procura subnets por tag** quando precisa criar um ELB. Sem elas, criar um `Service` do tipo `LoadBalancer` falha com `could not find any suitable subnets`.

Essas tags não significam nada para a AWS — são um **canal de descoberta** que o Kubernetes lê. O problema que resolvem: um `Service type: LoadBalancer` não diz em quais subnets o balanceador deve nascer, então o controller consulta a API da EC2 e usa a tag como resposta. `role/elb` marca onde pode criar balanceador voltado para a internet; `role/internal-elb`, onde pode criar balanceador interno. O valor `"1"` é apenas marcador de presença — o controller verifica se a tag existe, não o conteúdo.

Note que quem aplica as tags é o **módulo**: `public_subnet_tags` e `private_subnet_tags` são inputs que ele repassa para as subnets que cria. Por isso a sintaxe é um mapa dentro da chamada do módulo, e não um `tags` em algum `resource`.

Este projeto não usa `LoadBalancer` — o acesso é por `kubectl port-forward`. As tags ficam porque não custam nada e evitam um debug irritante no dia em que você quiser expor algo.

### Não está no código

**Interface Endpoints** — para eliminar o NAT por completo, seriam necessários `ecr.api`, `ecr.dkr`, `ec2` e `eks-auth`, ~US$ 29/mês no total. Custo praticamente igual ao do NAT; a escolha é entre simplicidade e isolamento. Pegadinha clássica: só os dois endpoints de ECR **não bastam** — sem o Gateway de S3, o `docker pull` autentica e trava baixando a camada.

**VPC Flow Logs** — registram todo tráfego IP da VPC. Essenciais para auditoria e para depurar "por que este pacote não chega". Custam armazenamento.

**`map_public_ip_on_launch`** — dar IP público automático a instâncias em subnet pública. Não usado: nada nosso fica em subnet pública além do NAT.

---

## `eks.tf`

**EKS** = *Elastic Kubernetes Service*. A AWS opera o **control plane** (API server, etcd, scheduler) e você opera os **nodes**.

```
CONTROL PLANE (AWS gerencia, você paga US$ 0,10/h)
  api-server, etcd, scheduler, controller-manager
        |
        | comunicação
        v
DATA PLANE (você gerencia)
  seus nodes EC2, onde os pods realmente rodam
```

```hcl
name               = "${var.name_prefix}-eks"
kubernetes_version = var.kubernetes_version
```

A AWS suporta cada versão do Kubernetes por ~14 meses. Depois disso, força upgrade automático. Upgrades sobem uma minor por vez: de 1.32 para 1.34 são duas operações.

**Falha:** *version skew*. Os nodes não podem estar mais de 3 minors atrás do control plane. Se você subir o control plane e esquecer dos nodes, o kubelet começa a recusar operações.

```hcl
vpc_id     = module.vpc.vpc_id
subnet_ids = module.vpc.private_subnets
```

Estas subnets são onde o EKS cria as **ENIs do control plane** — as placas de rede pelas quais o API server alcança os pods (para `kubectl exec`, `kubectl logs`, webhooks). Note que são as duas subnets, enquanto o node group usa só uma.

### Endpoints

```hcl
endpoint_public_access  = true
endpoint_private_access = true
```

Os **dois** ligados, de propósito:

- **público** — o seu `kubectl` e o `terraform` da camada 03, rodando na sua máquina;
- **privado** — os próprios nodes. Com ele ligado, o DNS do endpoint resolve para IPs privados da VPC dentro do cluster, e os nodes falam com o control plane **sem sair para a internet**.

Sem o privado, todo tráfego kubelet → API server sairia pelo NAT: mais latência, mais custo, e dependência da internet para o cluster funcionar.

**Falha:** desligar o público achando que melhora a segurança. Aí `kubectl` e a camada 03 param de funcionar da sua máquina, e você precisa de VPN, bastion ou Session Manager.

### Permissões do criador

```hcl
enable_cluster_creator_admin_permissions = true
```

Cria uma *access entry* dando `system:masters` (admin total no Kubernetes) para a identidade IAM que rodou o `apply`.

Sem isso acontece o clássico: o cluster é criado com sucesso, e `kubectl get nodes` responde `error: You must be logged in to the server (Unauthorized)`. Você é dono do cluster na AWS, mas ninguém dentro do Kubernetes.

Historicamente isso era gerenciado por um ConfigMap chamado `aws-auth`, editado na mão — e editá-lo errado deixava o cluster inacessível de forma irreversível. As *access entries* substituíram isso por uma API própria.

### Criptografia e logs desligados

```hcl
encryption_config = null
create_cloudwatch_log_group = false
enabled_log_types           = []
```

**`encryption_config = null`** — desliga a criptografia de *secrets* do Kubernetes com KMS. Motivo prático de destroy: a chave KMS criada ficaria em *pending deletion* por 7 a 30 dias após o `destroy`, cobrando US$ 1/mês, e o nome não pode ser reusado nesse período. Em produção, ligue.

**Logs desligados** — os logs do control plane vão para o CloudWatch e custam por GB ingerido. Para depurar problema de autenticação ou de admission webhook, ligue `["api", "audit", "authenticator"]` temporariamente.

O `create_cloudwatch_log_group = false` também importa para o destroy: o log group sobrevive ao cluster e continua retendo (e cobrando) logs.

### Addons

```hcl
addons = {
  vpc-cni    = { before_compute = true, resolve_conflicts_on_create = "OVERWRITE" }
  kube-proxy = { before_compute = true, resolve_conflicts_on_create = "OVERWRITE" }
  coredns                = {}
  eks-pod-identity-agent = {}
}
```

Addons são componentes gerenciados pela AWS, com atualização e compatibilidade cuidadas por ela.

| Addon                    | Função                                                                   |
|---                       |---                                                                       |
| `vpc-cni`                | **CNI** = *Container Network Interface*. Dá a cada pod um IP real da VPC |
| `kube-proxy`             | Programa regras de rede no node para os `Service` funcionarem            |
| `coredns`                | DNS interno. Faz `kafka.cdc.svc.cluster.local` resolver                  |
| `eks-pod-identity-agent` | Injeta credenciais AWS nos pods conforme as associações de `iam.tf`      |

**`before_compute = true`** resolve um problema de ordem sutil: `vpc-cni` e `kube-proxy` precisam existir **antes** dos nodes entrarem no cluster. Um node sem CNI entra em estado `NotReady` e nenhum pod é agendado nele. Com a flag, o módulo instala o addon antes de criar o node group.

`coredns` **não** pode ter essa flag: ele é um Deployment que precisa de node para rodar. Instalado antes, ficaria `DEGRADED`.

**`resolve_conflicts_on_create = "OVERWRITE"`** — o EKS já instala versões padrão desses componentes ao criar o cluster. Ao adicioná-los como addon gerenciado, há conflito. `OVERWRITE` manda a versão do addon vencer. Sem isso: `Addon already exists`.

### Onde cada peça do Kubernetes é definida

Uma dúvida comum ao ler este código: você declara *node group*, mas nunca declara um `Node`; instala `kube-proxy`, mas nunca menciona o `kubelet`. Isso não é omissão — as peças vivem em camadas diferentes.

| Peça                     | Definida onde                        | Quem cria de fato                           |
|---                       |---                                   |---                                          |
| **node group**           | `eks.tf` → `eks_managed_node_groups` | você declara; a AWS cria o ASG e as EC2     |
| **node** (objeto do K8s) | em lugar nenhum                      | o kubelet se auto-registra ao dar boot      |
| **kubelet**              | em lugar nenhum                      | já vem na AMI escolhida por `ami_type`      |
| **kube-proxy**           | `eks.tf` → `addons`                  | a AWS, como DaemonSet em `kube-system`      |
| **namespace**            | `03-platform/namespace.tf`           | você, via `kubernetes_namespace_v1`         |
| **pod**                  | `03-platform/*.tf`, bloco `template` | o controller (StatefulSet, Deployment, Job) |

**O objeto `Node` não está escrito em nenhum arquivo.** Você declara um node group; a AWS sobe as instâncias EC2; e o kubelet de cada máquina liga para o API server dizendo "existo, tenho tantas vCPU e tanta memória, estes são meus labels". É esse registro que faz o objeto `Node` passar a existir no etcd. `kubectl get nodes` lê de lá.

Isso explica um detalhe da seção anterior: quando você define `labels = local.node_labels` no node group, o rótulo não é aplicado por um `kubectl label`. Ele entra na configuração do kubelet via user data, e o kubelet o apresenta no momento do registro.

**O `kubelet` também não aparece.** Ele é o agente que roda em cada node e efetivamente inicia containers, monta volumes e reporta saúde. Já vem instalado na AMI otimizada do EKS — é justamente isso que `ami_type = "AL2023_x86_64_STANDARD"` seleciona — e é configurado no boot pelo user data que o managed node group gera. Você nunca escreve nem edita esse arquivo; é a parte do "managed" em *managed node group*.

**Nenhum `Pod` é escrito neste projeto.** A camada 03 declara StatefulSet, Deployment e Job; o bloco `template` dentro de cada um *é* a especificação do pod. O controller lê o template e cria os pods, com nomes gerados. Ver a seção correspondente no README da 03.

O resumo mental: você descreve **intenção** (quero N máquinas com este perfil, quero este workload rodando), e o Kubernetes materializa os objetos concretos — `Node`, `Pod` — em runtime.

### Node group

```hcl
eks_managed_node_groups = {
  default = {
    ami_type       = "AL2023_x86_64_STANDARD"
    instance_types = [var.node_instance_type]
    subnet_ids     = local.node_subnet_ids
    labels         = local.node_labels
    min_size     = var.node_count
    max_size     = var.node_count
    desired_size = var.node_count
  }
}
```

*Managed node group* significa que a AWS cuida do Auto Scaling Group, do bootstrap e dos upgrades coordenados (com drain dos pods). A alternativa seria gerenciar EC2 na mão.

**`labels`** — aplica `workload = cdc` (de `locals.tf`) como label do Kubernetes em todo node deste grupo. Não confunda com as `default_tags` do provider AWS: tags vivem na EC2 e servem para custo e inventário; labels vivem no objeto `Node` do Kubernetes e servem para o **scheduler**. A camada 03 usa esse label em `nodeAffinity` para restringir onde o Kafka pode ser agendado. O valor é exportado no output `node_labels` para não repetir a string entre as camadas.

Vale lembrar que todos os nodes daqui são **workers**. O control plane do EKS é gerenciado pela AWS, roda na conta dela, e não aparece em `kubectl get nodes` — não existe master node seu para rotular ou evitar.

**`ami_type`** — `AL2023` é Amazon Linux 2023, sucessor do AL2 (que saiu de suporte). `x86_64` é a arquitetura Intel/AMD. Se você usasse `m6g.large` (Graviton/ARM), precisaria de `AL2023_ARM_64_STANDARD` **e** de imagens Docker compiladas para ARM.

**`min = max = desired`** — tamanho fixo, sem autoscaling.

```hcl
block_device_mappings = {
  root = {
    device_name = "/dev/xvda"
    ebs = {
      volume_size           = var.node_disk_size
      volume_type           = "gp3"
      encrypted             = true
      delete_on_termination = true
    }
  }
}
```

**`/dev/xvda`** é o nome do dispositivo raiz nas AMIs Amazon Linux. Errar esse nome cria um volume **adicional** não montado — você paga e não usa.

**`delete_on_termination = true`** é essencial para o destroy: sem ele, cada node terminado deixa um volume de 50 GB órfão.

Como explicado em `variables.tf`, isto substitui `disk_size`, que seria ignorado em silêncio.

### Não está no código

**`capacity_type = "SPOT"`** — instâncias com até 70% de desconto, que a AWS pode retomar com 2 minutos de aviso. Ótimo para workload tolerante a interrupção. **Ruim para Kafka**: cada interrupção é o ciclo de 5-8 minutos de recuperação do StatefulSet.

**`taints` e `labels`** — para dedicar nodes a workloads específicos. Ex.: um node só para Kafka, com taint que impede outros pods de entrarem.

**Cluster Autoscaler / Karpenter** — ajustam o número de nodes conforme a demanda. Sem sentido em carga constante.

**`node_repair`** — recurso mais recente do EKS que substitui automaticamente nodes com falha detectada. Vale considerar depois.

---

## `rds.tf`

**RDS** = *Relational Database Service*. Postgres gerenciado: a AWS cuida de patch, backup e failover; você não tem acesso ao sistema operacional nem a `superuser`.

### Subnet group

```hcl
resource "aws_db_subnet_group" "postgres" {
  subnet_ids = module.vpc.private_subnets
}
```

Diz ao RDS em quais subnets ele pode colocar a instância. **Exige no mínimo duas AZs**, mesmo com `multi_az = false`. É a razão de a VPC ter duas AZs.

**Falha:** passar só uma subnet resulta em `DBSubnetGroupDoesNotCoverEnoughAZs`.

### Security group

```hcl
resource "aws_security_group" "rds" {
  name_prefix = "${var.name_prefix}-rds-"
  lifecycle { create_before_destroy = true }
}
```

**`name_prefix` em vez de `name`** — a AWS gera um sufixo aleatório (`project-cdc-rds-20260812a1b2c3`). Isso existe por causa do `create_before_destroy`: ao alterar o SG, o Terraform cria o novo **antes** de apagar o velho. Com nome fixo, os dois coexistiriam com o mesmo nome e a criação falharia.

**Por que `create_before_destroy`:** sem ele, alterar o SG exigiria apagá-lo primeiro — mas ele está em uso pelo RDS, e a AWS recusa. Deadlock.

```hcl
resource "aws_vpc_security_group_ingress_rule" "rds_from_nodes" {
  referenced_security_group_id = module.eks.node_security_group_id
  from_port                    = 5432
  to_port                      = 5432
  ip_protocol                  = "tcp"
}
```

Esta é a regra que **de fato** permite a conexão. Estar na mesma VPC não basta — security groups negam tudo por padrão.

**`referenced_security_group_id` em vez de `cidr_ipv4`** — a origem é "qualquer coisa que tenha o security group dos nodes", não uma faixa de IP. A regra continua correta quando os nodes são substituídos e trocam de IP. Com CIDR, você precisaria atualizar a cada mudança de rede.

**Não há regra de egress.** Security groups são *stateful*: a resposta de uma conexão permitida na entrada sai automaticamente. E o RDS não inicia conexões.

**Falha:** esquecer esta regra. O Debezium fica em `connection timeout` — não `connection refused`. Timeout significa que o pacote foi descartado silenciosamente pelo firewall; refused significaria que chegou e nada escutava. A diferença é o primeiro diagnóstico.

### Parameter group

```hcl
resource "aws_db_parameter_group" "postgres" {
  family = "postgres${var.db_engine_version}"
}
```

Como você não tem acesso ao `postgresql.conf` num banco gerenciado, o parameter group é o substituto.

**`family`** precisa casar com a versão do engine: `postgres17` para Postgres 17.

```hcl
parameter {
  name         = "rds.logical_replication"
  value        = "1"
  apply_method = "pending-reboot"
}
```

**Este é o parâmetro que faz o CDC existir.** Ele coloca o Postgres em `wal_level = logical`, que faz o WAL conter informação suficiente para reconstruir as linhas alteradas — não apenas os blocos físicos.

Sem ele, o Debezium falha ao iniciar com `must be superuser or replication role to start walsender` ou `logical decoding requires wal_level >= logical`.

**`apply_method`** tem dois valores:

| Valor            | Quando aplica                      |
|---               |---                                 |
| `immediate`      | na hora, sem reiniciar             |
| `pending-reboot` | só no próximo restart da instância |

Nem todo parâmetro aceita `immediate` — os que o Postgres lê apenas na inicialização (categoria *postmaster*) exigem `pending-reboot`. `rds.logical_replication` é um deles.

**Detalhe importante:** como a instância **nasce** com este parameter group, o valor já vale desde o início. Não há reboot na criação. Mas se você mudar o valor depois, precisa reiniciar a instância manualmente — e até lá o console mostra `pending-reboot` e o CDC não funciona.

```hcl
parameter {
  name         = "max_slot_wal_keep_size"
  value        = tostring(var.db_max_slot_wal_keep_size_mb)
  apply_method = "immediate"
}
```

A trava de segurança detalhada em `variables.tf`. `tostring()` é necessário porque o argumento `value` é string e a variável é `number`.

### A instância

```hcl
identifier = "${var.name_prefix}-postgres"
engine         = "postgres"
engine_version = var.db_engine_version
instance_class = var.db_instance_class
```

```hcl
storage_type      = "gp3"
storage_encrypted = true
```

`gp3` é SSD de propósito geral. `storage_encrypted` usa a chave padrão do RDS, sem custo. **Não pode ser ativado depois** — exige recriar a instância a partir de snapshot. Ligue sempre.

```hcl
manage_master_user_password = true
```

Com esta flag, **você nunca escolhe nem vê a senha**. A AWS gera uma, guarda no Secrets Manager e devolve só o ARN. A camada 03 lê o segredo e injeta num `Secret` do Kubernetes.

O ganho: a senha nunca passa pelo `.tf`, nunca vai para o Git, e não fica em texto claro no state.

**ARN** = *Amazon Resource Name*, o identificador único de qualquer recurso AWS:

```
arn:aws:secretsmanager:us-east-1:123456789012:secret:rds!db-abc-def
└┬┘ └┬┘ └──────┬──────┘ └───┬────┘ └────┬────┘ └────────┬────────┘
 |   |      serviço      região      conta            recurso
 |   partição
 prefixo fixo
```

```hcl
publicly_accessible = false
multi_az            = false
```

**`publicly_accessible = false`** — sem IP público. O banco só é alcançável de dentro da VPC. É por isso que o `data-generator` roda como pod no cluster, e não na sua máquina.

Para acessar da sua máquina durante o desenvolvimento:

```bash
kubectl run pg --rm -it --image=postgres:17 -- \
  psql -h <db_host> -U postgres -d main_movie
```

**`multi_az = false`** — sem réplica em standby. Multi-AZ dobra o custo e dá failover automático. Desnecessário aqui, e coerente com o node group em AZ única.

```hcl
backup_retention_period  = 1
skip_final_snapshot      = true
delete_automated_backups = true
deletion_protection      = false
apply_immediately        = true
```

**`backup_retention_period = 1`** — não é sobre backup. O RDS **exige backup automático habilitado** para replicação lógica funcionar. Com `0`, o CDC não funciona. Um dia é o mínimo que satisfaz o requisito.

**`skip_final_snapshot = true`** — sem isso, o `destroy` exige `final_snapshot_identifier` e falha. E o snapshot criado sobreviveria ao destroy, cobrando.

**`delete_automated_backups = true`** — backups automáticos **sobrevivem à instância** por padrão. Sem esta flag, você destrói o RDS e continua pagando por backups de um banco que não existe mais.

**`deletion_protection = false`** — com `true`, a AWS recusa apagar a instância e o destroy falha até você desligar a proteção no console. Em produção, `true`.

**`apply_immediately = true`** — mudanças valem na hora, em vez de esperar a janela de manutenção. Em produção, `false`, porque algumas mudanças causam downtime.

### O passo que não é Terraform

O Debezium precisa de um usuário com permissão de replicação e de uma *publication*. No RDS, nem o usuário master tem isso por padrão. É SQL, não HCL:

```sql
GRANT rds_replication TO postgres;

CREATE PUBLICATION dbz_publication FOR TABLE users, movies, rentals;

ALTER TABLE users    REPLICA IDENTITY FULL;
ALTER TABLE movies   REPLICA IDENTITY FULL;
ALTER TABLE rentals  REPLICA IDENTITY FULL;
```

`REPLICA IDENTITY FULL` faz o WAL registrar **todas** as colunas da linha antiga em `UPDATE` e `DELETE`. Sem isso, o Debezium só recebe a chave primária no campo `before`, e você perde a capacidade de saber o que mudou. O custo é WAL maior.

O lugar natural para isso é o `cmd/setup` do `data-generator`, que já cria as tabelas.

### Não está no código

**`max_allocated_storage`** — autoscaling de disco. O RDS cresce sozinho até o teto. Rede de segurança útil contra o cenário de WAL acumulado.

**`performance_insights_enabled`** — dashboard de queries lentas. Sete dias de retenção são gratuitos.

**`monitoring_interval`** — métricas de SO do host a cada N segundos. Custa CloudWatch.

**`ca_cert_identifier`** — o certificado que o RDS apresenta em conexões TLS. Eles expiram e a AWS força rotação periódica. Vale saber que existe quando chegar o e-mail de aviso.

---

## `s3.tf`

**S3** = *Simple Storage Service*. Armazenamento de **objetos**, não de blocos. Você grava e lê arquivos inteiros por chave; não existe "alterar o byte 400".

É onde as tabelas Delta vão ficar.

```hcl
resource "aws_s3_bucket" "delta" {
  bucket_prefix = "${var.name_prefix}-delta-"
  force_destroy = true
}
```

**`bucket_prefix` em vez de `bucket`** — nomes de bucket são **globais**, compartilhados entre todas as contas AWS do mundo. `project-cdc-delta` provavelmente já existe. Com prefix, a AWS acrescenta um sufixo aleatório e garante unicidade.

Resultado: `project-cdc-delta-20260812143022000100000001`. Por isso o nome real é exportado em `outputs.tf` — a camada 03 não tem como adivinhar.

**`force_destroy = true`** — o S3 recusa apagar bucket com objetos dentro (`BucketNotEmpty`). Esta flag manda o Terraform esvaziar antes. **Sem ela, o destroy do stack falha** assim que o delta-writer gravar o primeiro arquivo.

```hcl
resource "aws_s3_bucket_public_access_block" "delta" {
  block_public_acls       = true
  block_public_policy     = true
  ignore_public_acls      = true
  restrict_public_buckets = true
}
```

Quatro travas independentes contra exposição acidental:

| Flag                      | Bloqueia                                |
|---                        |---                                      |
| `block_public_acls`       | criar ACL pública nova                  |
| `ignore_public_acls`      | ignora ACLs públicas que já existam     |
| `block_public_policy`     | criar bucket policy pública nova        |
| `restrict_public_buckets` | neutraliza policies públicas existentes |

As duas primeiras são sobre ACLs (mecanismo antigo), as duas últimas sobre policies (mecanismo atual). Cada par tem uma versão "impede criar" e uma "desativa o que existe". Ligue as quatro sempre.

Vazamento de dados por bucket S3 público é provavelmente o incidente de segurança em nuvem mais comum da história.

```hcl
resource "aws_s3_bucket_versioning" "delta" {
  versioning_configuration { status = "Suspended" }
}
```

Versionamento **desligado de propósito**. O Delta Lake já versiona por conta própria, via `_delta_log`: cada commit é um arquivo JSON descrevendo quais Parquets valem naquela versão. Isso é o que dá *time travel*.

Versionar objetos no S3 por cima disso multiplica o custo de armazenamento sem ganho de recuperação — e as versões antigas ficam invisíveis na listagem normal.

**Quando ligar:** se o bucket guardar outra coisa além de Delta.

```hcl
resource "aws_s3_bucket_lifecycle_configuration" "delta" {
  rule {
    id     = "abort-incomplete-multipart"
    status = "Enabled"
    filter {}
    abort_incomplete_multipart_upload { days_after_initiation = 7 }
  }
}
```

*Multipart upload* é como arquivos grandes são enviados: o cliente quebra em partes e envia em paralelo. Se o processo morre no meio — pod reiniciado, `OOMKilled` — as partes já enviadas **ficam no bucket**, cobradas, e **não aparecem** numa listagem normal de objetos.

É lixo invisível que só cresce. A regra aborta uploads incompletos após 7 dias.

O `filter {}` vazio aplica a regra ao bucket inteiro. Ele é obrigatório: sem ele, o provider erra.

### Não está no código

**Criptografia** — o S3 aplica SSE-S3 (AES-256) por padrão em todo bucket novo desde 2023. Para usar KMS com chave própria, seria `aws_s3_bucket_server_side_encryption_configuration`.

**Bucket policy** — o acesso aqui é concedido pelo lado da identidade (a role IAM do delta-writer). A alternativa é conceder pelo lado do recurso, com uma policy no bucket. Necessário para acesso entre contas.

**Intelligent-Tiering** — move objetos não acessados para camadas mais baratas automaticamente. Faz sentido quando a tabela Delta cresce e os dados antigos raramente são lidos.

---

## `ecr.tf`

**ECR** = *Elastic Container Registry*. O Docker Hub privado da AWS.

```hcl
resource "aws_ecr_repository" "this" {
  for_each = toset(var.ecr_repositories)
  name     = "${var.name_prefix}/${each.value}"
}
```

**`for_each`** cria uma instância do recurso por elemento. **`toset()`** converte a lista em conjunto, o que importa: com `for_each` sobre lista, os recursos seriam indexados por posição (`[0]`, `[1]`), e remover o primeiro item renomearia todos os seguintes — o Terraform destruiria e recriaria tudo. Com set, o índice é o **valor**:

```
aws_ecr_repository.this["kafka"]
aws_ecr_repository.this["kafka-connect"]
aws_ecr_repository.this["delta-writer"]
aws_ecr_repository.this["data-generator"]
```

Remover um item da lista afeta só ele.

### Por que o nome `this`

O segundo rótulo de um `resource` é um identificador **interno do Terraform**. Não vai para a AWS, não aparece no console, não influencia nada além do endereço do recurso no código e no state. Você pode escrever o que quiser.

`this` é convenção, e a razão é que o endereço completo já carrega o tipo:

```
aws_ecr_repository.this             # o tipo já diz "repository"
aws_ecr_repository.cdc_repository   # "repository" duas vezes
```

O nome existe para **desambiguar entre recursos do mesmo tipo no mesmo módulo**. Quando existe um só, qualquer nome descritivo acaba repetindo o tipo. Daí `this`: "o recurso principal deste arquivo". É a mesma convenção dos módulos oficiais do registry, onde o endereço externo (`module.vpc`) já diz tudo e o nome interno não acrescentaria informação.

O nome deve ser descritivo quando há mais de um recurso do mesmo tipo, ou quando ele carrega uma **intenção** que o tipo não expressa. Os dois casos aparecem neste projeto:

```
aws_iam_role.ebs_csi                        # dois roles -> nome obrigatório
aws_iam_role.delta_writer
aws_ecr_lifecycle_policy.expire_untagged    # o tipo não diz o que a regra faz
```

**Renomear não é edição de texto.** O nome faz parte do endereço no state. Trocar `this` por outra coisa e aplicar faz o Terraform enxergar um recurso que sumiu e outro que apareceu — ele planeja **destruir e recriar** os 4 repositórios, com as imagens dentro. Para renomear preservando o state existe o bloco `moved`:

```hcl
moved {
  from = aws_ecr_repository.this
  to   = aws_ecr_repository.images
}
```

Ele instrui o Terraform a apenas atualizar o endereço no state. O bloco pode ser removido do código depois que o apply rodar uma vez. Ainda seria preciso atualizar as referências em `outputs.tf` e o `for_each` da lifecycle policy.

**A barra no nome** (`project-cdc/kafka`) cria um namespace. É apenas convenção de nomenclatura; o ECR não tem hierarquia de verdade. A URL final fica:

```
123456789012.dkr.ecr.us-east-1.amazonaws.com/project-cdc/kafka:v1
└─────┬──────┘     └──┬───┘ └───┬───┘        └──────┬──────┘ └┬┘
    conta          serviço   região             repositório  tag
```

**`force_delete = true`** — o ECR recusa apagar repositório com imagens (`RepositoryNotEmptyException`). Sem esta flag, o destroy falha depois que a camada 02 publicar qualquer coisa.

```hcl
image_scanning_configuration { scan_on_push = true }
```

Escaneia CVEs conhecidas a cada push. O scan básico é gratuito. Ver resultados:

```bash
aws ecr describe-image-scan-findings \
  --repository-name project-cdc/kafka --image-id imageTag=v1
```

```hcl
resource "aws_ecr_lifecycle_policy" "expire_untagged" {
  for_each   = aws_ecr_repository.this
  repository = each.value.name
}
```

Note o `for_each` sobre **o recurso**, não sobre a variável. Isso cria dependência implícita: cada policy espera seu repositório existir.

A policy é JSON (formato da API do ECR) gerado por `jsonencode()` — escrever JSON como estrutura HCL evita erro de sintaxe e permite interpolar variáveis.

**O que ela resolve:** cada `docker push` com a mesma tag deixa a imagem anterior como *untagged*. Ela não some, não aparece na listagem normal, e continua cobrando armazenamento. Durante o desenvolvimento, com dezenas de rebuilds, isso acumula em silêncio. A regra expira imagens sem tag após 7 dias.

### Não está no código

**`image_tag_mutability = "IMMUTABLE"`** — impede sobrescrever uma tag existente. Em produção é importante: garante que `v1` seja sempre o mesmo binário. Aqui atrapalharia, já que você vai reconstruir a mesma tag várias vezes enquanto ajusta as imagens.

**`encryption_configuration`** — o ECR criptografa com AES-256 por padrão. Só mude para usar KMS própria.

**Pull-through cache** — faz o ECR espelhar automaticamente imagens de registries públicos (Docker Hub, Quay) na primeira vez que forem pedidas. Elimina o passo manual de espelhar `kafka` e `kafka-connect` na camada 02. Vale considerar.

---

## `iam.tf`

**IAM** = *Identity and Access Management*. Três conceitos:

| Conceito         | O que é                                                                   |
|---               |---                                                                        |
| **Policy**       | documento JSON com permissões: "pode fazer `s3:PutObject` em tal recurso" |
| **Role**         | identidade assumível temporariamente, sem senha nem chave fixa            |
| **Trust policy** | quem tem direito de assumir a role                                        |

Toda role tem **duas** policies: a de confiança (quem pode assumir) e a de permissão (o que pode fazer depois de assumir). São coisas separadas e é fácil confundi-las.

### Pod Identity

```hcl
data "aws_iam_policy_document" "pod_identity_trust" {
  statement {
    principals {
      type        = "Service"
      identifiers = ["pods.eks.amazonaws.com"]
    }
    actions = ["sts:AssumeRole", "sts:TagSession"]
  }
}
```

Esta é a trust policy compartilhada pelas duas roles. Ela diz: "o serviço de Pod Identity do EKS pode assumir esta role".

**`sts:TagSession`** é obrigatório e frequentemente esquecido. O EKS anexa tags à sessão (nome do cluster, namespace, ServiceAccount) para que se possa escrever policies condicionais depois. Sem esta action, a associação falha com `AccessDenied` — e a mensagem não deixa claro que o problema é a ausência do `TagSession`.

**Como funciona na prática:**

```
1. Você declara: (cluster, namespace, ServiceAccount) -> role IAM
2. Um pod é criado com essa ServiceAccount
3. O eks-pod-identity-agent injeta variáveis de ambiente no pod
4. O SDK da AWS dentro do pod as detecta e busca credenciais temporárias
5. Credenciais rotacionam sozinhas, expiram, e nunca tocam o disco
```

Nenhuma chave de acesso em `Secret`, em variável de ambiente, ou no código.

**Pod Identity vs IRSA** — IRSA (*IAM Roles for Service Accounts*) é o mecanismo anterior, baseado em um provedor OIDC por cluster. Funciona, mas exige um provedor OIDC por cluster e a trust policy referencia a URL desse provedor, o que amarra a role a um cluster específico. Pod Identity é mais novo, mais simples, e as roles são reutilizáveis entre clusters.

### Role do EBS CSI driver

```hcl
resource "aws_iam_role_policy_attachment" "ebs_csi" {
  policy_arn = "arn:aws:iam::aws:policy/service-role/AmazonEBSCSIDriverPolicy"
}
```

Uma *AWS managed policy* — mantida pela AWS, com as permissões exatas que o driver precisa (`CreateVolume`, `AttachVolume`, `DetachVolume`, `DeleteVolume`, `CreateSnapshot`...). Reconhecível pela conta `aws` no ARN em vez de um número.

Preferível a escrever a policy à mão: quando o driver ganha um recurso novo, a AWS atualiza a policy.

```hcl
resource "aws_eks_pod_identity_association" "ebs_csi" {
  namespace       = "kube-system"
  service_account = "ebs-csi-controller-sa"
}
```

`ebs-csi-controller-sa` em `kube-system` é o nome **fixo** que o addon usa. Não é escolha nossa — errar significa driver sem permissão.

**Falha sem esta role:** você cria um PVC, ele fica `Pending` para sempre, e o StatefulSet do Kafka nunca sobe. Diagnóstico:

```bash
kubectl describe pvc data-kafka-0
kubectl logs -n kube-system deploy/ebs-csi-controller
```

O erro aparece como `UnauthorizedOperation: You are not authorized to perform: ec2:CreateVolume`.

### Role do delta-writer

```hcl
statement {
  actions   = ["s3:GetObject", "s3:PutObject", "s3:DeleteObject", "s3:AbortMultipartUpload"]
  resources = ["${aws_s3_bucket.delta.arn}/*"]
}

statement {
  actions   = ["s3:ListBucket", "s3:GetBucketLocation", "s3:ListBucketMultipartUploads"]
  resources = [aws_s3_bucket.delta.arn]
}
```

**Por que dois statements?** Porque no S3 as permissões operam sobre dois tipos de recurso diferentes:

```
arn:aws:s3:::meu-bucket        <- o bucket. Ações de nível bucket.
arn:aws:s3:::meu-bucket/*      <- os objetos. Ações de nível objeto.
```

Colocar `s3:ListBucket` no ARN com `/*` **não funciona** — silenciosamente não dá permissão nenhuma. É um dos erros mais comuns em policies de S3.

Cada permissão tem uma razão concreta:

| Ação                         | Por quê                                                              |
|---                           |---                                                                   |
| `PutObject`                  | gravar os arquivos Parquet e os commits JSON                         |
| `GetObject`                  | ler `_delta_log` para descobrir o estado atual da tabela             |
| `DeleteObject`               | remover arquivos obsoletos após compactação                          |
| `AbortMultipartUpload`       | limpar upload grande que falhou                                      |
| `ListBucket`                 | o Delta lista `_delta_log` a cada commit para saber a próxima versão |
| `GetBucketLocation`          | o SDK resolve a região do bucket                                     |
| `ListBucketMultipartUploads` | listar uploads pendentes                                             |

**Escopo restrito a este bucket**, não `s3:*` nem `AmazonS3FullAccess`. Princípio do menor privilégio: se o delta-writer for comprometido, o dano fica contido.

```hcl
resource "aws_eks_pod_identity_association" "delta_writer" {
  namespace       = var.cdc_namespace
  service_account = var.delta_writer_service_account
}
```

**A ServiceAccount ainda não existe** — ela é criada pela camada 03. Não há problema: a associação é apenas um mapeamento de nomes, e a AWS não valida a existência.

Mas o contrário importa: se a camada 03 criar a SA com outro nome, o pod sobe normalmente e falha só na primeira escrita, com `AccessDenied`. Por isso os nomes são exportados em `outputs.tf` — a camada 03 deve lê-los, não repeti-los.

**Ordem que importa:** se a associação for criada **depois** do pod, o pod precisa ser reiniciado. As variáveis de ambiente são injetadas na criação do pod; um pod já rodando não as recebe retroativamente.

```hcl
force_detach_policies = true
```

Permite destruir a role mesmo que alguém tenha anexado policies fora do Terraform. Sem isso, o destroy falharia com `DeleteConflict: Cannot delete entity, must detach all policies first`.

### Não está no código

**`permissions_boundary`** — teto máximo de permissões de uma role, mesmo que suas policies concedam mais. Comum em ambientes corporativos.

**Condições em policies** — restringir por origem:

```hcl
condition {
  test     = "StringEquals"
  variable = "aws:SourceVpce"
  values   = [aws_vpc_endpoint.s3.id]
}
```

Isso faria a permissão valer **apenas** se o acesso viesse pelo VPC Endpoint. Credencial vazada não funcionaria de fora da VPC.

---

## `outputs.tf`

Outputs são o **canal de comunicação entre as camadas**. As camadas 02 e 03 leem estes valores:

```hcl
data "terraform_remote_state" "infra" {
  backend = "local"
  config = {
    path = "../01-infra/terraform.tfstate"
  }
}

locals {
  cluster_endpoint = data.terraform_remote_state.infra.outputs.cluster_endpoint
}
```

O nome `terraform_remote_state` engana: o "remote" aqui significa *de outro state*, não *num servidor remoto*. Com `backend = "local"`, ele simplesmente abre o arquivo de state da camada vizinha.

Ele lê **apenas os outputs** — nunca o state inteiro. O que não estiver declarado neste `outputs.tf` não existe para as camadas 02 e 03. É por isso que este arquivo é tão detalhado: ele é a interface pública da camada.

Isso explica por que o state não é só backup: ele é **infraestrutura de comunicação**. Perdê-lo quebra as camadas seguintes, além de deixar recursos órfãos.

| Output                                          | Quem consome | Para quê                           |
|---                                              |---           |---                                 |
| `region`                                        | 02, 03       | configurar provider e token do EKS |
| `vpc_id`, `private_subnet_ids`                  | —            | referência                         |
| `cluster_name`                                  | 03           | `aws eks get-token`                |
| `cluster_endpoint`                              | 03           | host do provider `kubernetes`      |
| `cluster_ca_data`                               | 03           | validar o TLS do cluster           |
| `node_security_group_id`                        | —            | referência para regras futuras     |
| `node_labels`                                   | 03           | `nodeAffinity` do Kafka            |
| `db_host`, `db_port`, `db_name`, `db_username`  | 03           | connection string do Debezium      |
| `db_master_secret_arn`                          | 03           | ler a senha no Secrets Manager     |
| `delta_bucket`, `delta_bucket_arn`              | 03           | caminho das tabelas Delta          |
| `ecr_repository_urls`                           | 02, 03       | onde publicar e de onde puxar      |
| `ecr_registry`                                  | 02           | login no Docker                    |
| `cdc_namespace`, `delta_writer_service_account` | 03           | contrato do Pod Identity           |
| `delta_writer_role_arn`                         | —            | verificação                        |

Três merecem explicação:

```hcl
output "ecr_repository_urls" {
  value = { for k, r in aws_ecr_repository.this : k => r.repository_url }
}
```

Uma *for expression* que transforma o mapa de recursos num mapa simples:

```hcl
{
  "kafka"          = "123.dkr.ecr.us-east-1.amazonaws.com/project-cdc/kafka"
  "kafka-connect"  = "123.dkr.ecr.us-east-1.amazonaws.com/project-cdc/kafka-connect"
  "delta-writer"   = "..."
  "data-generator" = "..."
}
```

A camada 02 acessa por chave: `local.infra.ecr_repository_urls["kafka"]`.

```hcl
output "ecr_registry" {
  value = split("/", values(aws_ecr_repository.this)[0].repository_url)[0]
}
```

Extrai só o host, cortando na primeira barra. O provider `docker` precisa dele separado para autenticar no registry.

```hcl
output "db_master_secret_arn" {
  value = aws_db_instance.postgres.master_user_secret[0].secret_arn
}
```

O `[0]` existe porque `master_user_secret` é uma lista (por compatibilidade do schema do provider), embora só tenha um elemento.

Note que o output é o **ARN**, não a senha. A camada 03 lê o segredo em tempo de execução.

### Não está no código

**`sensitive = true`** — impede o valor de aparecer no terminal. Não criptografa nada no state; só reduz vazamento em logs de CI.

**`precondition`** — valida uma condição antes de produzir o output, falhando cedo em vez de propagar valor inválido para a camada seguinte.

---

# Glossário

| Sigla        | Significado                    | O que é                                 |
|---           |---                             |---                                      |
| **ARN**      | Amazon Resource Name           | identificador único de um recurso AWS   |
| **AZ**       | Availability Zone              | datacenter isolado dentro de uma região |
| **CIDR**     | Classless Inter-Domain Routing | notação `10.0.0.0/16` de faixa de IPs   |
| **CNI**      | Container Network Interface    | plugin que dá rede aos pods             |
| **CSI**      | Container Storage Interface    | plugin que dá armazenamento aos pods    |
| **EBS**      | Elastic Block Store            | disco de rede, formatável, tipo SSD     |
| **ECR**      | Elastic Container Registry     | registro privado de imagens Docker      |
| **EIP**      | Elastic IP                     | IP público fixo                         |
| **EKS**      | Elastic Kubernetes Service     | Kubernetes gerenciado                   |
| **ENI**      | Elastic Network Interface      | placa de rede virtual                   |
| **IAM**      | Identity and Access Management | permissões da AWS                       |
| **IGW**      | Internet Gateway               | saída para a internet de subnet pública |
| **KMS**      | Key Management Service         | gestão de chaves de criptografia        |
| **LSN**      | Log Sequence Number            | endereço de uma posição no WAL          |
| **NAT**      | Network Address Translation    | saída de mão única para subnet privada  |
| **PV / PVC** | Persistent Volume / Claim      | o disco / o pedido pelo disco           |
| **RDS**      | Relational Database Service    | banco relacional gerenciado             |
| **SG**       | Security Group                 | firewall com estado, por recurso        |
| **STS**      | Security Token Service         | emite credenciais temporárias           |
| **VPC**      | Virtual Private Cloud          | rede privada isolada                    |
| **WAL**      | Write-Ahead Log                | log sequencial de mudanças do Postgres  |
| **KRaft**    | Kafka Raft                     | modo do Kafka sem ZooKeeper             |

---

# Falhas conhecidas

| Sintoma                            | Causa                             | Correção                                                |
|---                                 |---                                |---                                                      |
| `Unauthorized` no `kubectl`        | falta access entry                | `enable_cluster_creator_admin_permissions = true`       |
| Pods `ErrImagePull`                | sem rota de saída                 | NAT ou VPC endpoints                                    |
| PVC eternamente `Pending`          | EBS CSI sem permissão             | conferir `aws_eks_pod_identity_association.ebs_csi`     |
| `volume node affinity conflict`    | volume numa AZ, node em outra     | node group em AZ única                                  |
| Debezium: `wal_level` insuficiente | parameter group não aplicado      | conferir `pending-reboot` no console                    |
| Debezium: `connection timeout`     | falta regra no SG                 | `aws_vpc_security_group_ingress_rule`                   |
| RDS `storage-full`                 | WAL acumulado por slot inativo    | `max_slot_wal_keep_size`                                |
| Addon `DEGRADED` no apply          | criado antes dos nodes            | `depends_on = [module.eks]`                             |
| `DependencyViolation` na VPC       | ENIs ainda existem                | esperar 5 min e repetir o destroy                       |
| `BucketNotEmpty`                   | falta `force_destroy`             | já configurado                                          |
| Nodes com 20 GB                    | `disk_size` ignorado              | `block_device_mappings`                                 |
| Pods `Pending`, sem IP             | subnet pequena                    | subnet maior                                            |
| Volumes EBS órfãos                 | PVC não deletado pelo StatefulSet | `persistent_volume_claim_retention_policy` na camada 03 |

---

# Custo estimado

Região `us-east-1`, mês cheio (730 h):

| Recurso               | Cálculo               | US$/mês  |
|---                    |---                    |---       |
| EKS control plane     | US$ 0,10/h            | 73       |
| 2× m5.large           | 2 × US$ 0,096/h       | 140      |
| NAT Gateway           | US$ 0,045/h + tráfego | 33       |
| RDS db.t4g.micro      | US$ 0,016/h           | 12       |
| RDS storage 20 GB gp3 | US$ 0,115/GB          | 2        |
| EBS nodes 2× 50 GB    | US$ 0,08/GB           | 8        |
| EBS Kafka 20 GB       | US$ 0,08/GB           | 2        |
| S3, ECR               | volume baixo          | ~1       |
| **Total**             |                       | **~271** |

**Destrua quando não estiver usando.** Um mês esquecido custa mais que o projeto inteiro vale como aprendizado.

Para reduzir sem perder o essencial:

- `node_count = 1` e `node_instance_type = "t3.large"` → ~US$ 90/mês
- O control plane do EKS (US$ 73) é fixo e inevitável enquanto o cluster existir

O ciclo saudável é `apply` no começo da sessão de estudo e `destroy` no fim. Todo o stack sobe em ~20 minutos.
