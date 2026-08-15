# Otimizações e limites do pipeline

Este documento responde a uma pergunta só: **quando vale a pena evoluir cada peça, e o que quebra primeiro se você não evoluir.**

Ele não propõe mudanças para agora. A arquitetura atual está correta para a carga atual — o objetivo aqui é você reconhecer o momento em que ela deixa de estar, e saber o que fazer em cada faixa.

---

## Parte 1 — O ponto de partida

### A carga que o projeto gera hoje

Os geradores contínuos rodam com estes intervalos (`03-platform/variables.tf`):

| Gerador   | Intervalo | Operações por segundo |
|---        |---        |---                    |
| `insert`  | 500 ms    | 2,0                   |
| `update`  | 1 s       | 1,0                   |
| `delete`  | 2 s       | 0,5                   |
| **total** |           | **~3,5 eventos/s**    |

Com uma réplica de cada. Multiplique pelo número de réplicas para escalar a simulação.

### Os limites que já estão configurados

| Componente               | Configuração                      | Onde                              |
|---                       |---                                |---                                |
| RDS Postgres             | `db.t4g.micro`, 20 GB gp3         | `01-infra/variables.tf`           |
| Retenção de WAL por slot | 8 GB                              | `db_max_slot_wal_keep_size_mb`    |
| Kafka                    | 1 broker, volume 20 Gi            | `kafka_storage_size`              |
| Retenção do Kafka        | 5 GB por partição, 168 h          | `kafka_retention_bytes`           |
| Conector Debezium        | `tasks.max = 1`                   | `03-platform/data.tf`             |
| delta-writer             | 1 réplica, lote 500 linhas / 30 s | `delta_writer_batch_*`            |
| Nodes                    | 2 × `m5.large`, **uma AZ**        | `node_instance_type`, `locals.tf` |

### Tamanhos medidos

Estes números vieram de medição no próprio projeto, não de estimativa:

| Item                                                   | Tamanho                                                     |
|---                                                     |---                                                          |
| Linha na tabela Delta (Parquet, comprimido)            | **34 bytes**                                                |
| Arquivo Parquet de um lote de 500 linhas               | **17 KB**                                                   |
| Mensagem JSON no Kafka (`before` + `after` + `source`) | ~1 KB                                                       |
| WAL por evento no Postgres                             | ~350 B; ~700 B em update/delete com `REPLICA IDENTITY FULL` |

A diferença entre 1 KB no Kafka e 34 bytes no Delta não é erro: o Kafka carrega JSON com o estado antigo e o novo; o Parquet é colunar e comprimido.

---

## Parte 2 — Meça antes de otimizar

Existem **dois números** que dizem onde está o gargalo. Aprenda a ler os dois antes de mudar qualquer coisa.

### O atraso do consumidor

```bash
kubectl -n cdc exec kafka-0 -- /opt/kafka/bin/kafka-consumer-groups.sh \
  --bootstrap-server localhost:9092 --describe --group delta-writer
```

A coluna `LAG` é quantas mensagens o delta-writer ainda não leu.

### O atraso do replication slot

```sql
SELECT slot_name, active,
       pg_size_pretty(pg_wal_lsn_diff(pg_current_wal_lsn(), restart_lsn)) AS atraso
FROM pg_replication_slots;
```

É quanto WAL o Postgres está segurando por causa do Debezium.

### Como interpretar

| `LAG` do consumidor | Atraso do slot | Onde está o gargalo                                |
|---                  |---             |---                                                 |
| estável             | estável        | nenhum — a carga cabe                              |
| **crescendo**       | estável        | **delta-writer** — a escrita não acompanha         |
| estável             | **crescendo**  | **Debezium ou Postgres** — a captura não acompanha |
| crescendo           | crescendo      | os dois, ou o Kafka no meio                        |

Essa tabela evita o erro mais caro de dimensionamento: trocar o motor de processamento quando o problema está no banco.

---

## Parte 3 — Faixas de volumetria

Os números abaixo são **ordens de grandeza**, não limites exatos. Dependem do tamanho da linha, da proporção entre insert e update, e do `REPLICA IDENTITY`.

### Faixa 1 — até ~50 eventos/s

**A arquitetura atual aguenta sem mudança nenhuma.**

| Consumo diário          |              |
|---                      |---           |
| Eventos                 | ~4,3 milhões |
| WAL gerado              | ~3 GB        |
| Kafka                   | ~4 GB        |
| Delta (comprimido)      | ~150 MB      |
| Volume do Kafka (20 Gi) | dura ~5 dias |

O que fazer: nada. Talvez subir `BATCH_MAX_SECONDS` de 30 s para 300 s, o que gera arquivos 10x maiores sem custo nenhum.

### Faixa 2 — 50 a 500 eventos/s

**Ajuste de parâmetros. Ainda sem mudar arquitetura.**

| Consumo diário a 500/s |             |
|---                     |---          |
| Eventos                | ~43 milhões |
| WAL gerado             | ~30 GB      |
| Kafka                  | ~43 GB      |
| Delta                  | ~1,5 GB     |

O que quebra: **o armazenamento**. O RDS tem 20 GB no total, e o volume do Kafka tem 20 Gi — a retenção de 5 GB por partição vira ~2 horas de buffer.

O que fazer, nesta ordem:

1. subir `db_allocated_storage` para 100–200 GB (também aumenta o IOPS do gp3);
2. subir `db_instance_class` para `db.t4g.small` ou `db.t4g.medium` — ou sair da família *burstable*, que é o ponto seguinte;
3. subir `kafka_storage_size` e `kafka_retention_bytes`;
4. subir `delta_writer_batch_records` de 500 para 5.000 — menos idas ao S3 por linha, mais vazão sem tocar em infraestrutura;
5. começar a rodar o `delta-otimizer`.

### Faixa 3 — 500 a 5.000 eventos/s

**Aqui a arquitetura muda. É o ponto de virada.**

| Consumo diário a 3.500/s |                   |
|---                       |---                |
| Eventos                  | ~300 milhões      |
| WAL gerado               | **~210 GB**       |
| Kafka                    | **~300 GB**       |
| Delta                    | ~10 GB            |
| Volume do Kafka (20 Gi)  | dura **1,6 hora** |

O que quebra, em ordem:

| #   | Elo                         | Sintoma                                  |
|---  |---                          |---                                       |
| 1   | `db.t4g.micro`              | créditos de CPU acabam; escrita despenca |
| 2   | Disco do RDS (20 GB)        | WAL enche o disco em horas               |
| 3   | Decodificação lógica        | teto de throughput — ver Parte 4         |
| 4   | Kafka: 1 broker, 1 partição | disco enche; sem paralelismo possível    |
| 5   | delta-writer: 1 réplica     | não acompanha                            |

O que fazer: tudo da Parte 4, na ordem indicada.

### Faixa 4 — acima de 5.000 eventos/s

Redesenho. Múltiplos slots, múltiplos brokers, engine distribuída, e provavelmente separar o banco transacional do banco de origem do CDC (réplica dedicada).

---

## Parte 4 — Otimização por elo, na ordem correta

A ordem importa mais que as mudanças. Otimizar o elo errado não produz efeito nenhum.

### 1. Postgres — quase sempre o primeiro a quebrar

**Classe da instância.** `db.t4g.micro` é *burstable*: entrega bem em rajada e mal em carga sustentada. Ele acumula créditos de CPU quando ocioso e os gasta quando trabalha; esgotados, a instância é estrangulada para ~10% de uma vCPU.

O sintoma tem aviso prévio: a métrica `CPUCreditBalance` no CloudWatch cai por horas antes do estrangulamento.

Para carga constante, saia da família `t` e vá para `m` ou `r`. Não é otimização de desempenho de pico — é sair de um modelo de cobrança que pressupõe ociosidade.

**Armazenamento.** No gp3, o tamanho define o teto de IOPS além do baseline. E 20 GB é pouco não pelos dados, mas pelo **WAL**: ele compete pelo mesmo disco.

**`REPLICA IDENTITY FULL` — a ressalva mais cara.**

O `setup` aplica isso nas três tabelas:

```sql
ALTER TABLE users REPLICA IDENTITY FULL;
```

Sem isso, o `before` de um UPDATE ou DELETE traria **só a chave primária**. É o que permite ao delta-writer montar a linha completa de um delete — lembre do `row_state()`, que num delete lê `event.before`.

O custo: o Postgres passa a gravar **a linha antiga inteira no WAL** a cada update e delete, praticamente dobrando o volume de WAL.

A 3,5 eventos/s isso é irrelevante. A 3.500/s são ~100 GB por dia só de duplicação.

A otimização, quando doer: aplicar `REPLICA IDENTITY FULL` **apenas nas tabelas cujo delete precisa das colunas**. Nas demais, `DEFAULT` (só a PK) basta — a linha do delete no Delta viria com a chave e nulos, o que muitas vezes é suficiente para marcar `__deleted`.

### 2. Debezium — o teto arquitetural

**A decodificação lógica do Postgres é single-thread por replication slot.** Não é uma limitação do Debezium nem uma configuração a ajustar: o slot entrega mudanças em sequência, por definição.

Por isso `tasks.max = 1` não é uma escolha conservadora — é o único valor válido. O conector Postgres não paraleliza.

O teto fica na ordem de **alguns milhares de mudanças por segundo**, e cai com linhas grandes ou `REPLICA IDENTITY FULL`.

#### Escalar por tabela: um conector por tabela

A saída é horizontal, e o eixo é a **tabela**:

```
hoje:                          escalado:

1 publication                  3 publications
1 slot                         3 slots
1 conector (3 tabelas)         3 conectores (1 tabela cada)
```

Cada conector ganha sua própria `publication`, seu próprio `slot.name` e seu próprio `topic.prefix`. Como cada slot é decodificado independentemente, três slots decodificam em paralelo.

Na prática, isso significa três `kubernetes_job_v1` de registro em vez de um, cada um com um JSON próprio:

```hcl
"publication.name" = "dbz_publication_users"
"slot.name"        = "debezium_slot_users"
"table.include.list" = "public.users"
```

**Três ressalvas importantes:**

**a) O teto passa a ser o número de tabelas.** Com três tabelas, no máximo 3x. Se uma tabela sozinha gera 80% do tráfego, você ganha pouco — o slot dela continua sendo o gargalo.

**b) Cada slot retém WAL independentemente.** Este é o risco real. O Postgres só libera o WAL que **todos** os slots já consumiram. Um slot lento ou inativo segura WAL para todo mundo.

Com um slot, você monitora um número. Com três, o pior deles determina o comportamento — e um conector que caia e não volte invalida a proteção do `max_slot_wal_keep_size` para o conjunto.

**c) Cada conector é uma tarefa de decodificação a mais no banco.** Três slots significam três processos `walsender` lendo o WAL simultaneamente. Isso consome CPU do Postgres — o elo que já era o primeiro a quebrar.

Ou seja: escalar o Debezium por tabela **transfere pressão para o banco**. Só faz sentido depois de resolver o elo 1.

### 3. Kafka — partições são a unidade de paralelismo

Este é o elo que a maioria esquece, e é o que **destrava todos os outros**.

> O paralelismo de qualquer consumidor — delta-writer, Spark, Flink — é limitado pelo número de partições do tópico.

Se `cdc.public.users` tem uma partição, exatamente **um** consumidor a lê. Você pode subir 50 executores de Spark: 49 ficam ociosos.

**Por que dá para particionar sem quebrar a ordem.** O Debezium usa a **chave primária como chave da mensagem**. O Kafka roteia a mesma chave sempre para a mesma partição. Logo, todas as mudanças da linha `id = 7` caem na mesma partição e mantêm a ordem entre si.

Ordem global entre linhas diferentes se perde — e não importa, porque cada linha é independente. Essa é a propriedade que torna CDC particionável.

O que fazer:

| Ajuste                  | De   | Para             |
|---                      |---   |---               |
| Partições por tópico    | 1    | 12 a 24          |
| Brokers                 | 1    | 3                |
| Fator de replicação     | 1    | 3                |
| `kafka_retention_bytes` | 5 GB | conforme a Faixa |

⚠️ **Aumentar partições é operação só de ida.** O Kafka não reduz o número de partições de um tópico existente. E ao aumentar, as chaves são redistribuídas — mensagens antigas ficam onde estavam, novas vão para outro lugar, e a ordem por chave se quebra **na transição**. Faça isso com o pipeline parado, ou recriando os tópicos.

**Fator de replicação 1 é a ressalva silenciosa.** Hoje `KAFKA_OFFSETS_TOPIC_REPLICATION_FACTOR = 1`: se o broker cair, você perde o que estava nele. É aceitável num projeto de estudo com um broker; deixa de ser assim que houver mais de um.

### 4. delta-writer — e o impasse dos dois escritores

**Primeiro, sem trocar nada:** subir `BATCH_MAX_RECORDS` de 500 para 5.000. Cada gravação no S3 custa uma ida à rede, independentemente do tamanho. Lotes 10x maiores dão ~10x mais vazão, e ainda produzem arquivos 10x maiores — atacando dois problemas com um parâmetro.

**Depois, o impasse.** A reação natural é subir réplicas. Não funcione:

```python
"AWS_S3_ALLOW_UNSAFE_RENAME": "true"
```

O S3 não tem *rename* atômico. Sem trava externa, dois processos podem escrever a mesma versão no `_delta_log` (`...0042.json`) e um sobrescrever o commit do outro — **perdendo dados já gravados**.

É o mesmo motivo pelo qual o `delta-otimizer` não pode rodar com o writer ativo.

Três formas de resolver:

| Opção                     | Como funciona                                         | Custo                            |
|---                        |---                                                    |---                               |
| Trava no DynamoDB         | os escritores pedem a trava antes de commitar         | uma tabela DynamoDB              |
| Escrita condicional do S3 | o S3 suporta `If-None-Match`, o que dá atomicidade    | depende da versão do `deltalake` |
| Engine distribuída        | o driver coordena; os executores só escrevem arquivos | Spark ou Flink                   |

A terceira é a que vale a partir da Faixa 3 — ver Parte 5.

### 5. S3 e Delta — o problema que se resolve sozinho

A 500 linhas por lote, cada arquivo tem **17 KB**. Para chegar aos 128 MB que o Spark considera ideal, seriam necessárias **3,9 milhões de linhas por lote**.

| Taxa           | Tempo para acumular 128 MB |
|---             |---                         |
| 10 linhas/s    | 108 horas                  |
| 100 linhas/s   | 10,8 horas                 |
| 1.000 linhas/s | 1,1 hora                   |

Duas conclusões:

**a) O small files problem é um problema de carga baixa.** Com volume alto, os arquivos crescem sozinhos. A 3.500/s com lote de 30 s, cada arquivo teria 105 mil linhas — ~3,5 MB. Ainda abaixo do ideal, mas 200x melhor.

**b) Latência e tamanho de arquivo são objetivos incompatíveis na mesma escrita.** Não existe configuração que resolva os dois. Por isso a solução é em duas camadas: streaming grava pequeno e rápido, compactação reescreve grande e devagar.

**Particionar por data** é a melhoria de maior impacto quando a tabela crescer:

```python
write_deltalake(..., partition_by=["data"])
```

Dois ganhos: a compactação trabalha só na partição do dia, em vez da tabela inteira; e uma consulta que pede "ontem" lê só aquela pasta — *partition pruning*.

⚠️ **Compactar aumenta o custo antes de reduzir.** Com a retenção padrão de 168 h, o `vacuum` não apaga nada nos primeiros 7 dias — você paga pelos arquivos antigos e pelos novos. Medido: após compactar 100 arquivos em 1, o disco tinha 101.

### 6. Cluster EKS

**Nodes.** 2 × `m5.large` = 4 vCPU e 16 GB no total, dos quais boa parte já está comprometida com Kafka, Connect e pods de sistema. Kafka multi-broker ou Spark exigem nodes maiores.

**Uma única AZ.** O `locals.tf` fixa o node group numa subnet só:

```hcl
node_subnet_ids = [module.vpc.private_subnets[0]]
```

Isso foi deliberado: evita cobrança de tráfego entre AZs e resolve o problema do volume EBS preso a uma zona. O custo é que a queda daquela AZ derruba tudo, e que capacidade esgotada naquela zona impede o node group de crescer.

Ao espalhar por AZs, lembre que o **EBS é preso à zona**: o pod do Kafka só pode ser reagendado para nodes da AZ onde o volume nasceu. O sintoma de conflito é `node(s) had volume node affinity conflict`.

---

## Parte 5 — Spark Streaming e Flink

### O que cada um substitui

| Engine                         | Substitui                     | Fica no lugar de |
|---                             |---                            |---               |
| **Spark Streaming**            | delta-writer                  | Kafka → Delta    |
| **Flink** (opção A)            | delta-writer                  | Kafka → Delta    |
| **Flink CDC** (opção B)        | Kafka Connect + Debezium      | Postgres → Kafka |
| **Flink CDC + sink** (opção C) | Connect, Kafka e delta-writer | Postgres → Delta |

### O que o Spark Streaming resolve

**1. Escrita paralela na mesma tabela.** O driver coordena o commit no `_delta_log`; os executores só produzem arquivos. Resolve o impasse dos dois escritores sem trava externa.

**2. Exactly-once de verdade.** Checkpoint do Structured Streaming somado a escrita idempotente do Delta (`txnAppId` + `txnVersion`). O offset do Kafka é guardado **dentro da transação Delta** — é assim que se atravessa dois sistemas com garantia forte, o que não é possível com commit manual em Python.

**3. `MERGE`, que elimina a deduplicação na leitura.** Hoje toda consulta precisa daquele `ROW_NUMBER() OVER (PARTITION BY id ORDER BY __source_log_sequence_number DESC)`. Com `MERGE INTO` você mantém uma segunda tabela com o estado atual, e quem consulta faz `SELECT *`.

Este é o ganho mais subestimado: ele tira a complexidade de **todos** os consumidores e concentra num lugar só.

**4. `optimizeWrite` e `autoCompact`**, que reduzem — não eliminam — a necessidade do `delta-otimizer`.

### O que o Flink resolve, e que o Spark não

**Flink CDC embute o Debezium como biblioteca**, não como plugin de um Kafka Connect. Isso elimina do stack:

- o pod `kafka-connect` e sua JVM;
- a imagem `services/kafka-connect`;
- o Job `debezium-register` e o `PUT` na API REST;
- o Secret com a configuração do conector.

A captura vira **código versionado** em vez de configuração JSON enviada por HTTP para um serviço em execução — e some aquele passo de registro que precisa acontecer na ordem certa, depois do Connect estar de pé e da publication existir.

É a parte mais frágil do stack atual.

### Flink ou Spark

|                         | Flink                               | Spark Streaming               |
|---                      |---                                  |---                            |
| Modelo                  | streaming real, registro a registro | micro-lotes                   |
| Latência mínima         | milissegundos                       | segundos                      |
| CDC direto do Postgres  | ✅ Flink CDC                         | ❌ precisa do Debezium externo |
| Conector Delta          | existe, menos maduro                | o de referência               |
| `MERGE` em Delta        | limitado                            | completo                      |
| Comunidade em data lake | menor                               | dominante                     |

**Flink ganha na ingestão. Spark ganha no Delta.**

Note que a vantagem de latência do Flink **se dilui neste caso específico**: como você precisa agrupar em lotes de qualquer forma (por causa do tamanho de arquivo), processar registro a registro não se converte em dado disponível mais cedo.

### A ressalva contra a opção C

Ir de `Postgres → Flink → Delta`, sem Kafka, parece elegante: quatro peças viram uma. É uma troca ruim.

| O que o Kafka dá                   | Sem ele                               |
|---                                 |---                                    |
| Buffer se o destino falhar         | o atraso volta para o WAL do Postgres |
| Replay do histórico                | reprocessar exige novo snapshot       |
| Vários consumidores do mesmo fluxo | cada novo destino relê o banco        |

O primeiro é o decisivo. Hoje, se o delta-writer parar, as mensagens ficam no Kafka — e a retenção acabar significa perder dados, o que é ruim. Sem Kafka, quem segura é o replication slot, e ao passar de `max_slot_wal_keep_size` o Postgres **invalida o slot**: o CDC morre e exige snapshot completo.

Você trocaria um buffer cuja falha é recuperável por um cuja falha é destrutiva.

### Quando trocar o delta-writer por uma engine

Três gatilhos, e basta um:

| Gatilho                                   | Por quê                                       |
|---                                        |---                                            |
| O `LAG` do consumidor cresce sem parar    | precisa de múltiplos escritores coordenados   |
| Duplicatas viram problema de negócio      | exactly-once não se alcança com commit manual |
| Você quer tabela de estado, não histórico | `MERGE` distribuído exige o motor             |

Somado ao volume: acima da Faixa 3, ou quando a tabela passar de centenas de GB.

### O erro clássico

Trocar o motor de processamento antes de olhar onde o gargalo está.

Na Faixa 3, o Spark resolve **um de cinco** elos, e o quarto na fila. Colocá-lo sem antes aumentar partições não acelera nada — o paralelismo continua limitado pelo Kafka. E não faz absolutamente nada pelo Postgres nem pela decodificação lógica, que quebram antes.

---

## Parte 6 — Ordem de execução

Se um dia for escalar, esta é a sequência. Cada item pressupõe os anteriores.

| #   | O quê                                        | Por quê primeiro                              |
|---  |---                                           |---                                            |
| 1   | Instrumentar: `LAG` e atraso do slot         | sem medir, todo o resto é palpite             |
| 2   | `db_instance_class` e `db_allocated_storage` | primeiro a quebrar, e nada compensa por ele   |
| 3   | Revisar `REPLICA IDENTITY FULL` por tabela   | corta até metade do WAL                       |
| 4   | Partições dos tópicos: 1 → 12+               | **destrava o paralelismo de todo o resto**    |
| 5   | Kafka: 3 brokers, replicação 3, volume maior | sem isso o buffer não cobre falha             |
| 6   | `delta_writer_batch_records`: 500 → 5.000    | ganho grande, custo zero                      |
| 7   | `delta-otimizer` como CronJob                | antes que o número de arquivos vire problema  |
| 8   | Um conector Debezium por tabela              | só depois do item 2 — pressiona o banco       |
| 9   | Spark ou Flink no lugar do delta-writer      | só se o `LAG` continuar crescendo             |
| 10  | Nodes maiores, múltiplas AZs                 | dimensionar para o que os itens acima pedirem |

Repare que a decisão de engine é a **penúltima**.

---

## Parte 7 — Ressalvas que não são sobre volume

Coisas que já são verdade hoje e que valem conhecer independentemente de escala.

### Dois escritores na mesma tabela Delta

`AWS_S3_ALLOW_UNSAFE_RENAME = "true"` é seguro **com um escritor só**. Vale para o delta-writer com mais de uma réplica **e** para o `delta-otimizer` rodando junto com ele. Enquanto não houver trava, os dois não podem escrever ao mesmo tempo.

### At-least-once significa duplicatas

O delta-writer grava no S3 e só então confirma o offset. Se o processo cair entre as duas coisas, as mesmas linhas são regravadas. É deliberado — duplicar é aceitável, perder não seria.

Quem consulta precisa saber disso. O `__source_log_sequence_number` é o que permite identificar e descartar as repetições.

### O bucket muda de nome a cada recriação

```hcl
bucket_prefix = "${var.name_prefix}-delta-"
```

`bucket_prefix` gera sufixo aleatório. Depois de um `make destroy` seguido de `make apply`, o bucket tem **nome novo** — e qualquer coisa que aponte para o endereço antigo (tabelas do Athena, dashboards, jobs externos) quebra em silêncio.

### As tabelas do Athena não estão no Terraform

Criadas por DDL no console, elas sobrevivem ao `make destroy` e ficam apontando para um bucket que não existe mais. Metade do stack é código, metade é clique.

A correção é `aws_glue_catalog_database` e `aws_glue_catalog_table` na camada 03, com o `LOCATION` saindo do output do bucket — aí o nome novo é seguido automaticamente e o destroy limpa tudo.

### `KAFKA_LOG_DIRS` não pode ser a raiz do volume

O CSI formata o EBS em ext4, que cria um `lost+found` na raiz. O Kafka exige que tudo dentro de `log.dirs` tenha a forma `topico-particao`, encontra esse diretório e aborta com `fatal fault`.

Por isso o valor é `/var/lib/kafka/data/logs`, e não `/var/lib/kafka/data`. Vale para qualquer volume em bloco formatado — EBS, GCE PD, Azure Disk.

### Não leia os Parquet direto

```sql
SELECT * FROM read_parquet('s3://.../cdc_public_users/*.parquet');   -- NAO
```

Funciona hoje e trai depois. Só o `_delta_log` sabe quais arquivos pertencem à versão atual. Após uma compactação, os arquivos antigos continuam no bucket por 7 dias — ler o diretório cru devolveria cada linha **duas vezes**.

Use `delta_scan()` no DuckDB, `DeltaTable` no Python, ou `table_type = 'DELTA'` no Athena.
