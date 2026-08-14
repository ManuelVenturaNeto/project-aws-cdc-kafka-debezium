# delta-otimizer

O delta-writer grava rápido e pequeno. Este serviço vem depois e junta esses arquivos pequenos em arquivos grandes.

```
delta-writer                        delta-otimizer
grava a cada 30s                    roda de tempos em tempos
arquivos de ~17 KB                  arquivos de ate 128 MB
otimiza LATENCIA                    otimiza LEITURA
```

Ele não altera nenhum dado. Lê linhas de vários arquivos e reescreve as mesmas linhas em menos arquivos.

---

## Vocabulário

| Termo                   | Significa                      | O que é                                                                           |
|---                      |---                             |---                                                                                |
| **compactação**         | —                              | juntar vários arquivos pequenos num grande, sem mudar o conteúdo                  |
| **small files problem** | problema dos arquivos pequenos | quando uma tabela tem tantos arquivos que abrir todos custa mais que ler os dados |
| **OPTIMIZE**            | —                              | o nome do comando de compactação no Delta Lake                                    |
| **VACUUM**              | —                              | o comando que apaga arquivos que não fazem mais parte da tabela                   |
| **time travel**         | viagem no tempo                | ler a tabela como ela estava numa versão anterior                                 |
| **URI**                 | *Uniform Resource Identifier*  | endereço. `s3://bucket/cdc`                                                       |
| **MB / GB**             | megabyte / gigabyte            | 1 MB = 1.048.576 bytes neste código (`1024 * 1024`)                               |

---

## Por que ele existe

Uma tabela Delta é imutável: cada gravação cria arquivos novos, nunca edita os antigos. Como o delta-writer grava a cada 30 segundos, a tabela acumula um arquivo pequeno por lote.

A conta, medida no delta-writer com 500 linhas por lote:

| Período | Arquivos acumulados |
|---      |---                  |
| 1 hora  | 120                 |
| 1 dia   | 2.880               |
| 1 mês   | 86.400              |

Quem for consultar precisa abrir todos. No S3, cada arquivo é uma requisição de rede. Com dezenas de milhares de arquivos, a consulta passa mais tempo abrindo arquivos do que lendo dados.

O alvo de **128 MB** vem do Spark: é o padrão de `spark.sql.files.maxPartitionBytes`, a fatia que ele dá para cada tarefa. Arquivos muito menores desperdiçam tarefas; muito maiores prejudicam o paralelismo.

---

## O processo

```
1. le a configuracao do ambiente
2. valida o que o tipo nao expressa
3. lista as tabelas Delta sob o prefixo do S3
4. para cada tabela:
     4a. compacta  (junta arquivos pequenos)
     4b. limpa     (apaga os que ficaram orfaos)
```

### Passo 3 — Descobrir as tabelas

O S3 não tem pastas de verdade — ele tem chaves com barras no nome. Listar com `Delimiter="/"` faz a API agrupar tudo que compartilha o mesmo prefixo, e isso simula uma listagem de pastas.

```python
pages = client.get_paginator("list_objects_v2").paginate(
    Bucket=bucket, Prefix=prefix, Delimiter="/"
)
```

O **paginator** existe porque a API do S3 devolve no máximo 1000 resultados por chamada. Ele faz as chamadas seguintes sozinho.

Cada prefixo encontrado passa por `DeltaTable.is_deltatable(uri)`, que confirma a existência de um `_delta_log` dentro. Assim, qualquer pasta que não seja tabela é ignorada em vez de causar erro.

### Passo 4a — Compactar

```python
compaction = table.optimize.compact(target_size=settings.target_file_size_bytes)
```

O Delta lê os arquivos pequenos, reescreve o conteúdo em arquivos maiores e registra a troca num commit novo. As linhas não mudam — nem ordem, nem valor.

Medido localmente com 100 arquivos:

```
antes:   ativos=100  no disco=100
compact: removidos=100 adicionados=1
depois:  ativos=  1  no disco=101
```

Repare no `no disco=101`. Isso leva ao próximo passo.

### Passo 4b — Limpar

A compactação **não apaga** os arquivos antigos. Ela apenas registra no `_delta_log` que eles não pertencem mais à versão atual. Existem dois números diferentes:

| Contagem              | O que é                                    |
|---                    |---                                         |
| **arquivos ativos**   | o que uma consulta de hoje lê              |
| **arquivos no disco** | tudo que existe, incluindo versões antigas |

Os órfãos ficam porque sustentam o *time travel* e porque uma consulta que começou antes da compactação ainda está lendo aqueles arquivos. Apagá-los na hora quebraria essa consulta.

Quem apaga é o vacuum:

```python
table.vacuum(retention_hours=settings.vacuum_retention_hours, dry_run=False)
```

---

## Configuração

Todas vêm do ambiente do container.

| Variável                 | Obrigatória | Padrão | O que faz                                            |
|---                       |---          |---     |---                                                   |
| `DELTA_S3_URI`           | sim         | —      | onde as tabelas estão. O mesmo valor do delta-writer |
| `AWS_REGION`             | sim         | —      | região do bucket                                     |
| `TARGET_FILE_SIZE_MB`    | não         | `128`  | tamanho alvo dos arquivos compactados                |
| `VACUUM_RETENTION_HOURS` | não         | `168`  | por quantas horas os órfãos são preservados          |
| `LOG_LEVEL`              | não         | `INFO` | nível de detalhe do log                              |

---

## Limitações

Estas são reais e você deve conhecê-las antes de rodar em produção.

### 1. Dois escritores na mesma tabela, sem trava

Esta é a mais séria.

O delta-writer e este serviço usam `AWS_S3_ALLOW_UNSAFE_RENAME = "true"`. Essa opção existe porque o S3 não tem renomear atômico, e ela é segura **com um escritor só**.

O `_delta_log` é uma sequência numerada (`...0041.json`, `...0042.json`). Sem trava, os dois processos podem tentar escrever a versão `0042` ao mesmo tempo, e um sobrescreve o commit do outro — **perdendo dados já gravados**.

Três formas de resolver:

| Opção                     | Como                                                  | Custo                            |
|---                        |---                                                    |---                               |
| Trava no DynamoDB         | os dois pedem a trava antes de commitar               | uma tabela DynamoDB              |
| Serializar                | escalar o delta-writer para 0 antes, voltar depois    | janela sem ingestão              |
| Escrita condicional do S3 | o S3 já suporta `If-None-Match`, o que dá atomicidade | depende da versão do `deltalake` |

**Enquanto nenhuma estiver implementada, não rode este serviço com o delta-writer ativo.**

### 2. O vacuum não libera espaço imediatamente

Com o padrão de 168 horas, o vacuum não apaga nada nos primeiros 7 dias. Medido:

```
vacuum com retencao padrao (168h): apagou 0 arquivos
   no disco ainda: 101
```

Ou seja: **compactar aumenta seu custo no S3 antes de reduzir.** Você passa a pagar pelos arquivos antigos e pelos novos, até a retenção vencer.

Isso é proposital, não um defeito. A retenção é a janela de segurança para leituras em andamento e para time travel.

### 3. Reescreve a tabela inteira toda vez

Não há particionamento. A cada execução, a compactação considera todos os arquivos da tabela — inclusive os que já foram compactados ontem.

Com a tabela pequena, tudo bem. Conforme ela cresce, cada execução fica mais cara, e você acaba reescrevendo dados antigos que nunca mais mudam.

A correção é particionar por data (veja Boas práticas).

### 4. `target_size` é alvo, não garantia

O nome promete mais do que entrega. Se a tabela inteira tem 3 MB, o resultado é um arquivo de 3 MB — não há como fabricar 128 MB de dados que não existem.

O parâmetro é um **teto**: ele impede que arquivos passem desse tamanho, e orienta o agrupamento. Não é um piso.

### 5. Roda uma vez e termina

Este serviço não tem laço. Ele processa todas as tabelas e sai. Quem decide a frequência é quem o executa — no Kubernetes, um `CronJob`.

### 6. A compactação usa memória

Para reescrever arquivos, o Delta precisa lê-los. Um `target_size` de 1 GB exige que o processo consiga segurar bem mais que isso. Comece em 128 MB e suba com cuidado, observando o limite de memória do pod.

---

## Boas práticas

### Particionar por data

A melhoria de maior impacto. No delta-writer:

```python
write_deltalake(..., partition_by=["data"])
```

Isso organiza a tabela em pastas por dia. Dois ganhos:

- a compactação trabalha só na partição de hoje, em vez da tabela inteira;
- uma consulta que pede "ontem" lê só aquela pasta — chama-se *partition pruning*.

### Escolher a frequência pelo volume, não pelo relógio

Rodar de hora em hora numa tabela parada só gera commits vazios. A regra prática: rode quando o número de arquivos pequenos justificar. Como referência, a cada 100–200 arquivos acumulados.

Com o delta-writer no padrão (lote a cada 30 s), isso dá cerca de **uma execução por hora**.

### Nunca reduzir a retenção abaixo de 7 dias

O código recusa valores menores, e a recusa é proposital. Um vacuum agressivo pode apagar arquivos que uma consulta longa ainda está lendo, e ela falha com "arquivo não encontrado" no meio.

Se você precisa liberar espaço com urgência, prefira reduzir a frequência da compactação a encurtar a retenção.

### Observar o número de arquivos

O sinal de que a estratégia está funcionando é o número de arquivos ativos ficar estável ao longo do tempo. Se ele cresce mesmo com o otimizador rodando, ou a frequência está baixa demais, ou a compactação está falhando em silêncio.

O log de cada execução mostra os dois números:

```
s3://.../cdc_public_users: 120 arquivos viraram 1
s3://.../cdc_public_users: 120 arquivos ativos antes, 1 agora; vacuum apagou 0 orfaos
```

---

## Rodar

```bash
cd services/delta-otimizer

uv sync
uv run python main.py
```

Sem as variáveis de ambiente, o pydantic lista o que falta e o processo sai com código 1.

Construir a imagem:

```bash
docker build -t delta-otimizer .
```

Em produção, um `CronJob` na camada `terraform/03-platform` executa este container. Ele ainda não existe — é a peça que falta para fechar o ciclo.
