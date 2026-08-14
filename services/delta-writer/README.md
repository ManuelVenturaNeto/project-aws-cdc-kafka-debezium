# delta-writer

O último elo do pipeline. Ele lê do Kafka as mudanças que aconteceram no Postgres e grava essas mudanças no S3, em formato Delta.

```
Postgres  ──>  Debezium  ──>  Kafka  ──>  DELTA-WRITER  ──>  S3
 (a fonte)     (observa)     (fila)       (voce esta aqui)   (destino)
```

Este documento explica o código **linha por linha, na ordem em que ele roda**. Assume que você sabe Python básico (variável, função, `if`, `for`) e nada além disso.

---

# Parte 1 — Vocabulário

Antes do código, as siglas. Elas aparecem o tempo todo e sem elas nada faz sentido.

| Sigla     | Significa                     | O que é na prática                                                                                                              |
|---        |---                            |---                                                                                                                              |
| **CDC**   | *Change Data Capture*         | Captura de mudanças. Em vez de perguntar "como está a tabela agora?", você recebe um aviso a cada `INSERT`, `UPDATE` e `DELETE` |
| **WAL**   | *Write-Ahead Log*             | O diário do Postgres. Antes de alterar uma linha, ele anota a alteração num arquivo. É desse diário que o Debezium lê           |
| **LSN**   | *Log Sequence Number*         | A posição de um evento dentro do WAL. Um número que só cresce. Serve para ordenar dois eventos da mesma linha                   |
| **S3**    | *Simple Storage Service*      | O armazenamento de arquivos da AWS. Guarda objetos identificados por um caminho                                                 |
| **URI**   | *Uniform Resource Identifier* | Um endereço. `s3://meu-bucket/cdc` aponta para uma pasta dentro de um bucket                                                    |
| **JSON**  | *JavaScript Object Notation*  | Formato de texto para dados. `{"id": 1, "nome": "ana"}`. É como o Debezium escreve no Kafka                                     |
| **Delta** | Delta Lake                    | Formato de tabela em cima de arquivos Parquet, com um log de transações. Permite versionar e consultar                          |

E dois termos do Kafka:

| Termo      | O que é                                                                                      |
|---         |---                                                                                           |
| **tópico** | Uma fila com nome. Aqui existe um tópico por tabela: `cdc.public.users`, `cdc.public.movies` |
| **offset** | A posição da última mensagem que você leu num tópico. É o marcador de página                 |

---

# Parte 2 — O problema que o código resolve

O Debezium entrega no Kafka um evento por mudança. Um `UPDATE` na tabela `users` vira isto:

```json
{
  "op": "u",
  "before": {"id": 1, "nome": "ana"},
  "after":  {"id": 1, "nome": "ana maria"},
  "source": {"table": "users", "lsn": 24000128},
  "ts_ms": 1736899200000
}
```

Repare que o evento descreve a **mudança**, não a linha. Ele diz "era assim, virou assim".

Uma tabela Delta, por outro lado, guarda **linhas**. Então o trabalho deste serviço é:

1. ler o evento;
2. decidir qual é a linha (o `after`? o `before`?);
3. anexar informação sobre a mudança (foi delete? quando aconteceu?);
4. juntar várias linhas num lote;
5. gravar o lote no S3;
6. avisar ao Kafka que aquelas mensagens foram processadas.

Cada arquivo do projeto cuida de uma dessas etapas.

---

# Parte 3 — Os arquivos

```
delta-writer/
├── main.py                     liga as pecas e sai do caminho
├── pyproject.toml              quais bibliotecas o projeto usa
├── uv.lock                     as versoes exatas dessas bibliotecas
├── Dockerfile                  como montar a imagem do container
└── src/
    ├── kafka_source.py         conecta no Kafka e traduz mensagem -> linha
    ├── pipeline.py             o laco: acumula, decide quando gravar
    ├── delta_sink.py           grava no S3
    ├── shutdown.py             encerramento limpo
    ├── models/
    │   ├── settings.py         formato da configuracao
    │   ├── change_event.py     formato do evento do Debezium
    │   └── delta_row.py        formato da linha que vai para o Delta
    └── validators/
        ├── settings.py         regras que o tipo nao expressa
        └── change_event.py     limpeza da mensagem crua
```

A divisão segue uma ideia: **`models/` descreve formatos de dado, o resto descreve etapas do processo.**

### Por que `main.py` fica fora de `src/`

`main.py` é a porta de entrada — é o arquivo que o `Dockerfile` manda executar. Deixá-lo na raiz separa visualmente "o que roda" de "o que é usado".

### Como o Python acha o código dentro de `src/`

Quando você roda `python main.py`, o Python coloca a pasta do `main.py` na lista de lugares onde procura módulos. Como `src/` está dentro dessa pasta e tem um arquivo `__init__.py`, ele vira um **pacote**, e `from src.models.settings import Settings` funciona.

O `__init__.py` pode estar vazio. Ele existe só para dizer "esta pasta é um pacote Python".

---

# Parte 4 — O passo a passo

A partir daqui é a ordem real de execução.

## Passo 0 — O container inicia

O `Dockerfile` termina com:

```dockerfile
ENTRYPOINT ["python", "main.py"]
```

`ENTRYPOINT` é o comando que roda quando o container sobe. Então tudo começa em `main.py`.

## Passo 1 — Python decide se executa

```python
if __name__ == "__main__":
    main()
```

`__name__` é uma variável que o Python cria sozinho em todo arquivo. O valor depende de **como o arquivo foi carregado**:

| Como foi carregado             | Valor de `__name__` |
|---                             |---                  |
| `python main.py`               | `"__main__"`        |
| `import main` de outro arquivo | `"main"`            |

Então essa linha significa: "só chame `main()` se este arquivo foi executado diretamente". Se alguém importar `main.py` para testar uma função, o laço infinito **não** dispara.

Sem esse `if`, importar o arquivo travaria o processo.

## Passo 2 — Configurar o log

```python
logging.basicConfig(format="%(asctime)s %(levelname)s %(message)s")
```

`logging` é a biblioteca padrão do Python para mensagens de diagnóstico. Usar `logging` em vez de `print` dá três coisas: horário automático, nível de severidade, e a possibilidade de silenciar mensagens sem apagar código.

O `format` monta cada linha com três pedaços:

| Marcador        | Vira                       |
|---              |---                         |
| `%(asctime)s`   | `2026-08-14 03:44:17,828`  |
| `%(levelname)s` | `INFO`, `WARNING`, `ERROR` |
| `%(message)s`   | o texto que você escreveu  |

Resultado: `2026-08-14 03:44:17,828 INFO gravadas 500 linhas em s3://...`

No topo do arquivo existe:

```python
log = logging.getLogger("delta-writer")
```

Isso cria (ou recupera) um logger com nome. Todo módulo do projeto pede o mesmo nome, então todos escrevem no mesmo lugar.

## Passo 3 — Ler a configuração

```python
settings = Settings()
```

Uma linha, e ela faz mais do que parece. O arquivo `src/models/settings.py`:

```python
class Settings(BaseSettings):
    kafka_bootstrap_servers: str
    kafka_group_id: str
    kafka_topic_pattern: str
    delta_s3_uri: str
    aws_region: str
    batch_max_records: int = Field(gt=0)
    batch_max_seconds: float = Field(gt=0)

    kafka_auto_offset_reset: OffsetReset = OffsetReset.EARLIEST
    log_level: LogLevel = LogLevel.INFO
```

### O que `BaseSettings` faz

`BaseSettings` vem da biblioteca `pydantic-settings`. Herdar dela dá um comportamento específico: **ao instanciar a classe, ela lê as variáveis de ambiente sozinha**.

O mapeamento é por convenção — nome do campo em maiúsculas:

| Campo                     | Variável de ambiente lida |
|---                        |---                        |
| `kafka_bootstrap_servers` | `KAFKA_BOOTSTRAP_SERVERS` |
| `delta_s3_uri`            | `DELTA_S3_URI`            |
| `batch_max_records`       | `BATCH_MAX_RECORDS`       |

E essas variáveis chegam do Kubernetes. No `terraform/03-platform/delta-writer.tf`:

```hcl
env {
  name  = "KAFKA_BOOTSTRAP_SERVERS"
  value = local.kafka_bootstrap
}
```

O Kubernetes escreve isso no ambiente do processo antes de iniciá-lo. Não existe arquivo `.env` — o valor já está lá quando o Python sobe.

### O que as anotações de tipo fazem aqui

Em Python normal, `nome: str` é apenas documentação — o interpretador ignora. Com pydantic é diferente: ele **lê essas anotações e usa para converter e validar**.

Variável de ambiente é sempre texto. `BATCH_MAX_RECORDS` chega como a string `"500"`. Como o campo está anotado `int`, o pydantic converte para o número `500`. Se chegasse `"quinhentos"`, ele recusaria com erro.

| Anotação | Recebe do ambiente | Vira           |
|---       |---                 |---             |
| `str`    | `"kafka:9092"`     | `"kafka:9092"` |
| `int`    | `"500"`            | `500`          |
| `float`  | `"30"`             | `30.0`         |

### `Field(gt=0)`

```python
batch_max_records: int = Field(gt=0)
```

`gt` é *greater than*, maior que. Isso diz: além de ser um `int`, tem que ser maior que zero.

Faz diferença: `BATCH_MAX_RECORDS=0` significaria "feche o lote quando tiver zero linhas", e o serviço tentaria gravar arquivos vazios para sempre. Melhor recusar na subida.

### Campos com e sem valor padrão

```python
kafka_bootstrap_servers: str                                  # obrigatorio
kafka_auto_offset_reset: OffsetReset = OffsetReset.EARLIEST   # opcional
```

Sem `=`, o campo é obrigatório: faltando a variável, o processo não sobe. Com `=`, o valor depois do sinal é usado quando a variável não existe.

Os cinco primeiros são obrigatórios porque não há palpite razoável — ninguém adivinha o endereço do seu Kafka. Os dois últimos raramente mudam.

### `StrEnum`

```python
class LogLevel(StrEnum):
    DEBUG = "DEBUG"
    INFO = "INFO"
    WARNING = "WARNING"
    ERROR = "ERROR"
    CRITICAL = "CRITICAL"
```

Um **enum** (de *enumeration*) é um tipo com um conjunto fechado de valores. `StrEnum` é a variação em que cada valor também é uma string comum, então `LogLevel.INFO` funciona em qualquer lugar que espere `"INFO"`.

Por que não usar `str` direto? Porque `str` aceita qualquer coisa. Com o enum, `LOG_LEVEL=INFOO` (com typo) é recusado na subida, com uma mensagem dizendo quais valores existem. Sem o enum, o typo passaria e você descobriria o problema depois, sem log nenhum.

O mesmo vale para `OffsetReset`, que só aceita `earliest`, `latest` e `error` — os três valores que o Kafka entende.

### Se faltar variável

O pydantic não para na primeira. Ele **acumula todos os problemas** e reporta juntos:

```
kafka_bootstrap_servers
  Field required
kafka_group_id
  Field required
delta_s3_uri
  Field required
```

O processo termina com código de saída 1, e o Kubernetes reinicia o pod. Como o problema é de configuração, ele vai falhar de novo — e o `CrashLoopBackOff` no `kubectl get pods` é o sinal de que alguém precisa olhar o Deployment.

## Passo 4 — Validar o que o tipo não expressa

```python
ensure_valid(settings)
```

Em `src/validators/settings.py`:

```python
def ensure_valid(settings: Settings) -> None:
    """Interrompe a subida se algum valor nao servir."""
    if not settings.delta_s3_uri.startswith("s3://"):
        raise ValueError(
            f"DELTA_S3_URI deve comecar com s3://, recebido: {settings.delta_s3_uri!r}"
        )
```

O tipo `str` garante que `delta_s3_uri` é texto, mas não que é um endereço do S3. `"batata"` é um `str` perfeitamente válido. Essa regra é o que o tipo não alcança.

Três detalhes de sintaxe:

**`-> None`** — a anotação depois da seta é o tipo de retorno. `None` significa que a função não devolve nada útil: ela ou deixa passar, ou explode.

**`raise ValueError(...)`** — `raise` levanta uma exceção. A execução para imediatamente e sobe até alguém tratar. Como ninguém trata, o processo morre mostrando a mensagem.

**`f"...{valor!r}"`** — a `f` antes das aspas cria uma *f-string*, onde `{}` é substituído pelo valor da variável. O `!r` pede a representação de depuração: com ele você vê `'batata'` com aspas, e consegue distinguir uma string vazia de um espaço em branco.

### Por que validar aqui e não dentro do model

Porque a chamada fica visível. Lendo o `main`, você vê `Settings()` e `ensure_valid()` em sequência e sabe exatamente o que roda e quando. Validação escondida dentro do model exigiria abrir outro arquivo para descobrir que ela existe.

## Passo 5 — Ajustar o nível do log

```python
logging.getLogger().setLevel(settings.log_level)
```

`logging.getLogger()` sem argumento devolve o logger **raiz**, o pai de todos. Ajustar o nível nele afeta o projeto inteiro.

Nível funciona como um filtro por severidade — tudo abaixo do escolhido é descartado:

| Nível      | Uso                                |
|---         |---                                 |
| `DEBUG`    | detalhe de investigação            |
| `INFO`     | o que aconteceu no fluxo normal    |
| `WARNING`  | algo estranho, mas o serviço segue |
| `ERROR`    | algo falhou                        |
| `CRITICAL` | o serviço não consegue continuar   |

Com `INFO`, mensagens `DEBUG` somem. Isso permite deixar log detalhado escrito no código e ligá-lo só quando precisar, mudando uma variável de ambiente em vez de mexer no código.

Repare que essa linha vem **depois** de ler a configuração — ela precisa saber qual nível você pediu.

## Passo 6 — Preparar o encerramento limpo

```python
shutdown.listen()
```

Em `src/shutdown.py`:

```python
_requested = False


def listen() -> None:
    signal.signal(signal.SIGTERM, _request)
    signal.signal(signal.SIGINT, _request)


def requested() -> bool:
    return _requested


def _request(signum: int, frame: FrameType | None) -> None:
    global _requested
    log.info("sinal %s recebido; encerrando apos gravar o lote pendente", signum)
    _requested = True
```

### O que é um sinal

Um **sinal** é um aviso que o sistema operacional entrega a um processo.

| Sinal     | Quem manda                   | Significado          |
|---        |---                           |---                   |
| `SIGTERM` | Kubernetes, ao remover o pod | "termine, por favor" |
| `SIGINT`  | você, apertando Ctrl+C       | o mesmo, no terminal |

Por padrão, os dois **matam o processo na hora**. E aí está o problema: se o serviço morre com 400 linhas lidas do Kafka mas ainda não gravadas, essas linhas se perdem — do ponto de vista do Kafka elas já foram entregues.

### Como o código evita isso

`signal.signal(SIGTERM, _request)` diz ao sistema: "quando chegar esse sinal, chame a função `_request` em vez de me matar".

Repare que `_request` é passado **sem parênteses**. Com `_request()` você estaria chamando a função e entregando o resultado dela. Sem parênteses você entrega a função em si, para ser chamada depois. Isso se chama *callback*.

O `_request` não encerra nada. Ele só marca `_requested = True`. Quem decide parar é o laço principal, que verifica essa marca a cada volta — e só sai depois de gravar o que estava pendente.

O Kubernetes espera 60 segundos (o `termination_grace_period_seconds` no Terraform) antes de matar à força. É a janela para o lote terminar.

### `global`

```python
def _request(signum, frame) -> None:
    global _requested
    _requested = True
```

Dentro de uma função, atribuir a uma variável cria uma variável **nova, local**, que some quando a função acaba. `global _requested` diz: "não crie uma nova, altere a que está lá fora".

Sem essa linha, `_requested` mudaria só dentro de `_request` e o laço nunca perceberia.

### O underscore no começo do nome

`_requested` e `_request` começam com `_`. É uma convenção do Python: significa "isto é interno, não use de fora". O interpretador não impede nada — é combinado entre programadores.

Por isso existe a função `requested()`: quem está de fora lê o estado por ela, sem tocar na variável.

### `FrameType | None`

```python
def _request(signum: int, frame: FrameType | None) -> None:
```

Essa assinatura é exigida pelo Python: todo tratador de sinal recebe dois argumentos. O primeiro é o número do sinal; o segundo é o ponto do código onde o programa estava.

A barra `|` significa **ou**. `FrameType | None` é "um frame ou nada" — o Python pode passar `None`. O código não usa esse parâmetro, mas ele precisa estar na assinatura.

## Passo 7 — Preparar o acesso à AWS

```python
aws_session = boto3.Session(region_name=settings.aws_region)
```

`boto3` é a biblioteca oficial da AWS para Python. Uma `Session` guarda quem você é e em que região você opera.

Repare que **não há senha no código**. A busca por credenciais é automática, nesta ordem:

1. variáveis de ambiente `AWS_ACCESS_KEY_ID` e `AWS_SECRET_ACCESS_KEY`;
2. arquivo `~/.aws/credentials`;
3. credenciais da própria máquina/pod, entregues pela AWS.

Dentro do EKS vale a opção 3, via **Pod Identity**: a AWS entrega ao pod credenciais temporárias amarradas a uma role IAM. Elas expiram e são renovadas — e isso volta a importar no passo da gravação.

## Passo 8 — Conectar no Kafka

```python
consumer = kafka_source.open_consumer(settings)
```

Em `src/kafka_source.py`:

```python
def open_consumer(settings: Settings) -> Consumer:
    consumer = Consumer(
        {
            "bootstrap.servers": settings.kafka_bootstrap_servers,
            "group.id": settings.kafka_group_id,
            "auto.offset.reset": str(settings.kafka_auto_offset_reset),
            "enable.auto.commit": False,
        }
    )
    consumer.subscribe([settings.kafka_topic_pattern])
    ...
    return consumer
```

As quatro propriedades merecem uma explicação cada.

### `bootstrap.servers`

O endereço de entrada do cluster Kafka. Aqui, `kafka.cdc.svc.cluster.local:9092`.

O nome *bootstrap* é literal: esse endereço serve só para o **primeiro contato**. O cliente conecta, pergunta "quem são os brokers e quais tópicos existem?", recebe o mapa completo e passa a falar direto com quem interessa. Você não precisa listar todos os brokers — um que responda basta.

### `group.id`

O nome do **grupo de consumidores**.

O Kafka usa esse nome para duas coisas. Primeiro, guardar seu offset: o Kafka lembra "o grupo `delta-writer` já leu até a mensagem 8.412 da partição 0". Se o pod reiniciar, ele retoma daí em vez de reprocessar tudo.

Segundo, dividir trabalho: se você subir três pods com o mesmo `group.id`, o Kafka distribui as partições entre eles, e cada mensagem vai para **um só**. Se usassem grupos diferentes, cada um receberia **todas** as mensagens — e você teria três cópias no S3.

### `auto.offset.reset`

O que fazer quando **não existe offset salvo** — na primeira execução, ou depois que o offset antigo expirou.

| Valor      | Comportamento                                     |
|---         |---                                                |
| `earliest` | começa do início do tópico, lê tudo o que existe  |
| `latest`   | começa do fim, só o que chegar de agora em diante |
| `error`    | recusa e falha                                    |

O projeto usa `earliest` porque a intenção é não perder nada: se o serviço subiu depois do Debezium, os eventos que já estavam na fila devem ser gravados.

**Ponto que confunde:** essa propriedade só vale quando não há offset. Com offset salvo, o Kafka retoma de lá e ignora essa configuração — mudar para `earliest` não faz um consumidor existente reprocessar o histórico.

### `enable.auto.commit`

Se o Kafka deve confirmar os offsets sozinho, de tempos em tempos.

Está em `False`, e é a decisão mais importante do arquivo.

Com auto-commit ligado, o Kafka confirma a cada 5 segundos, **independentemente de você ter gravado no S3 ou não**. Um pod que morresse entre a confirmação e a gravação perderia essas linhas para sempre: o Kafka acharia que foram processadas e nunca mais as entregaria.

Com `False`, a confirmação é manual, e o código a faz **depois** da gravação. Volto a isso no passo 11.

### `str(...)` na conversão do enum

```python
"auto.offset.reset": str(settings.kafka_auto_offset_reset),
```

`kafka_auto_offset_reset` é um `OffsetReset`, não uma string comum. A biblioteca do Kafka é escrita em C e espera texto puro. `str()` extrai o valor — `OffsetReset.EARLIEST` vira `"earliest"`.

### `subscribe` com uma lista

```python
consumer.subscribe([settings.kafka_topic_pattern])
```

Os colchetes criam uma **lista**, mesmo com um item só, porque `subscribe` aceita vários tópicos.

O valor é `^cdc\..*`, que não é um nome de tópico — é uma **expressão regular**. Quando a string começa com `^`, a biblioteca entende como padrão e assina todo tópico que casar.

Traduzindo o padrão:

| Trecho | Significa                                                       |
|---     |---                                                              |
| `^`    | começo do nome                                                  |
| `cdc`  | as letras c, d, c                                               |
| `\.`   | um ponto literal (a barra tira o significado especial do ponto) |
| `.*`   | qualquer coisa, de qualquer tamanho                             |

Então casa com `cdc.public.users`, `cdc.public.movies`, `cdc.public.rentals`.

A vantagem é não precisar listar tabelas: se alguém adicionar uma tabela ao Debezium, o novo tópico é assinado automaticamente, sem alterar este código nem o Deployment.

## Passo 9 — O laço principal

```python
pipeline.run(settings, consumer, aws_session)
```

Em `src/pipeline.py`:

```python
def run(settings: Settings, consumer: Consumer, aws_session: Session) -> None:
    pending: PendingRows = {}
    batch_started_at = time.monotonic()

    while not shutdown.requested():
        message = consumer.poll(POLL_TIMEOUT_SECONDS)

        if message is not None:
            if count_rows(pending) == 0:
                batch_started_at = time.monotonic()
            collect(message, pending)

        if is_closed(pending, batch_started_at, settings):
            flush(pending, consumer, settings, aws_session)

    if count_rows(pending) > 0:
        flush(pending, consumer, settings, aws_session)
```

### A estrutura que guarda as linhas

```python
PendingRows = dict[str, list[Columns]]
pending: PendingRows = {}
```

A primeira linha cria um **apelido de tipo**. Ela não cria classe nem estrutura: só dá um nome curto a um tipo comprido, para não repetir `dict[str, list[dict[str, JsonValue]]]` em cinco assinaturas.

Lendo de fora para dentro:

| Camada           | O que é                                             |
|---               |---                                                  |
| `dict[str, ...]` | dicionário cuja chave é o nome do tópico            |
| `list[...]`      | uma lista de linhas por tópico                      |
| `Columns`        | uma linha, que por sua vez é `dict[str, JsonValue]` |

Na prática:

```python
{
  "cdc.public.users":  [{"id": 1, ...}, {"id": 2, ...}],
  "cdc.public.movies": [{"id": 7, ...}],
}
```

Por que separar por tópico? Porque cada tópico vira **uma tabela Delta diferente** no S3. Na hora de gravar, o código percorre esse dicionário e faz uma gravação por tabela.

### `time.monotonic()`

```python
batch_started_at = time.monotonic()
```

Devolve um número de segundos que **só cresce**, nunca volta atrás.

Por que não usar a hora do relógio? Porque o relógio pode ser ajustado — por sincronização de horário, por horário de verão. Se ele recuasse 1 segundo no meio da medição, uma conta de "quanto tempo passou" daria negativo, e o lote nunca fecharia por idade.

O valor absoluto não significa nada (pode ser "segundos desde que a máquina ligou"). Só a **diferença entre duas leituras** tem sentido, e é só isso que o código faz.

### `while not shutdown.requested()`

`while` repete enquanto a condição for verdadeira. `not` inverte.

Então: "repita enquanto **não** foi pedido para encerrar". Assim que o `SIGTERM` do passo 6 marcar a variável, a condição fica falsa e o laço termina — sem matar nada no meio.

### `consumer.poll(POLL_TIMEOUT_SECONDS)`

```python
POLL_TIMEOUT_SECONDS = 1.0
message = consumer.poll(POLL_TIMEOUT_SECONDS)
```

*Poll* é "consultar". Pergunta ao Kafka: "tem mensagem para mim?"

O argumento é quanto tempo esperar antes de desistir. `1.0` significa: se não chegar nada em 1 segundo, devolva `None` e siga.

Isso é essencial. Se esperasse para sempre, num período sem tráfego o código ficaria parado ali dentro — sem verificar a idade do lote e sem perceber o pedido de encerramento. Com 1 segundo, ele reavalia tudo uma vez por segundo, mesmo em silêncio total.

Do outro lado, um valor muito pequeno faria o laço girar à toa, gastando CPU. Um segundo é o equilíbrio.

### `if message is not None`

`poll` devolve duas coisas possíveis: uma mensagem, ou `None` (não veio nada).

`is not None` é a forma correta de testar. Note que **não** dá para escrever `if message:` aqui — um objeto de mensagem pode ser considerado "falso" em contextos estranhos, e `is None` compara identidade, que é exato.

### Marcar quando o lote começou

```python
if count_rows(pending) == 0:
    batch_started_at = time.monotonic()
collect(message, pending)
```

Antes de guardar a linha, o código checa: o lote estava vazio? Se sim, este é o começo de um lote novo, e o cronômetro reinicia agora.

Isso corrige um erro sutil. Se o cronômetro contasse a partir da **última gravação**, então depois de 10 minutos parado a primeira linha a chegar já estaria "velha" e seria gravada sozinha — um arquivo com uma linha. Contando a partir da primeira linha do lote, ela espera seus 30 segundos por companhia.

### `count_rows`

```python
def count_rows(pending: PendingRows) -> int:
    return sum(len(rows) for rows in pending.values())
```

Conta as linhas somando os tamanhos de todas as listas.

`pending.values()` devolve só os valores do dicionário (as listas), ignorando as chaves. `len(rows)` é o tamanho de cada lista. `sum(...)` soma.

O trecho `len(rows) for rows in pending.values()` é uma **expressão geradora**: uma forma compacta de escrever este `for`:

```python
total = 0
for rows in pending.values():
    total = total + len(rows)
```

**Por que contar em vez de manter um contador?** Um contador seria mais rápido, mas viraria uma segunda fonte de verdade: se alguém adicionasse uma linha e esquecesse de incrementar, os dois discordariam e o bug seria difícil de achar. Contar na hora é sempre exato, e o custo é irrelevante — são poucos tópicos.

## Passo 10 — Traduzir a mensagem

```python
def collect(message: Message, pending: PendingRows) -> None:
    row = kafka_source.read_row(message)

    if not row:
        return

    topic = message.topic()
    if topic not in pending:
        pending[topic] = []
    pending[topic].append(row)
```

`if topic not in pending: pending[topic] = []` cria a lista vazia na primeira vez que aquele tópico aparece. Sem isso, `pending[topic].append(...)` daria erro por chave inexistente.

`if not row: return` descarta o que não virou linha. `not` num dicionário é verdadeiro quando ele está vazio — e é assim que `read_row` sinaliza "nada aqui".

O `return` sozinho, sem valor, encerra a função ali.

### `read_row`, etapa por etapa

```python
def read_row(message: Message) -> Columns:
    error = message.error()
    if error is not None:
        if error.code() != KafkaError._PARTITION_EOF:
            log.error("erro do kafka: %s", error)
        return NOTHING_TO_WRITE
```

**Primeiro filtro: a mensagem é um erro?**

O `poll` do Kafka devolve erros pelo mesmo canal das mensagens. `message.error()` devolve `None` quando é mensagem de verdade.

Nem todo erro é problema. `_PARTITION_EOF` significa "você chegou ao fim desta partição" — normal, esperado, acontece o tempo todo em fila vazia. Por isso ele é ignorado em silêncio, e só o resto vira log.

O `_` no começo de `_PARTITION_EOF` marca constante interna da biblioteca. Está sendo usada mesmo assim porque é a forma que a biblioteca oferece.

```python
    value = message.value()
    if not value:
        return NOTHING_TO_WRITE
```

**Segundo filtro: tem conteúdo?**

`message.value()` devolve os **bytes** da mensagem. Bytes, não texto: o Kafka transporta dados brutos e não sabe se aquilo é JSON, foto ou vídeo.

Uma mensagem de valor nulo é o **tombstone** (lápide). O Kafka usa isso para marcar "esta chave morreu" na compactação de log. Não tem conteúdo, então não há o que gravar.

```python
    try:
        event = ChangeEvent.model_validate(unwrap_schema_envelope(json.loads(value)))
    except (ValidationError, json.JSONDecodeError) as error:
        log.warning("mensagem descartada em %s: %s", message.topic(), error)
        return NOTHING_TO_WRITE
```

**Terceiro passo: virar objeto.**

Essa linha faz três coisas, de dentro para fora:

| Ordem | Chamada                           | Transforma                                 |
|---    |---                                |---                                         |
| 1     | `json.loads(value)`               | bytes → dicionário Python                  |
| 2     | `unwrap_schema_envelope(...)`     | remove um invólucro, se houver             |
| 3     | `ChangeEvent.model_validate(...)` | dicionário → objeto `ChangeEvent` validado |

O `try` / `except` é a rede de proteção. Se o JSON estiver corrompido, ou o evento não tiver o formato esperado, a exceção é capturada, vira um aviso no log, e o serviço **continua**. Uma mensagem estranha não derruba o pipeline.

`except (A, B)` com parênteses captura os dois tipos de exceção com o mesmo tratamento.

### O invólucro de schema

Em `src/validators/change_event.py`:

```python
def unwrap_schema_envelope(message: dict[str, JsonValue]) -> dict[str, JsonValue]:
    if "schema" not in message or "payload" not in message:
        return message

    payload = message["payload"]

    if not isinstance(payload, dict):
        return message

    return payload
```

O Debezium tem uma opção que embrulha cada evento com a descrição do formato:

```json
{"schema": {...descricao dos campos...}, "payload": {...o evento...}}
```

Este projeto desliga essa opção — no Terraform, `value.converter.schemas.enable = "false"` — então o evento chega cru. A função existe para o caso de alguém religar a opção, ou de existir mensagem antiga na fila.

`isinstance(payload, dict)` confirma que o `payload` é mesmo um dicionário antes de devolvê-lo. É defesa contra JSON malformado: se `payload` for um número, devolver isso quebraria o próximo passo.

### O model do evento

Em `src/models/change_event.py`:

```python
class ChangeEvent(BaseModel):
    model_config = ConfigDict(extra="ignore", populate_by_name=True)

    operation: Operation = Field(alias="op")
    before: Columns | None = None
    after: Columns | None = None
    source: ChangeSource = Field(default_factory=ChangeSource)
    occurred_at_ms: int | None = Field(default=None, alias="ts_ms")
```

**`BaseModel` e não `BaseSettings`.** A diferença é a origem do dado: `BaseSettings` lê o ambiente sozinho; `BaseModel` recebe o que você entrega. Aqui o dado vem da mensagem do Kafka.

**`alias`** resolve um conflito real. O Debezium escreve `op`, `ts_ms`, `lsn` — abreviações que economizam bytes na rede. Esses não são bons nomes de variável.

```python
operation: Operation = Field(alias="op")
```

Isso diz: "no JSON o campo se chama `op`; no código ele se chama `operation`". O formato de rede fica intacto e o código fica legível.

**`extra="ignore"`** manda descartar campos que o model não declara. O Debezium envia mais coisas (`transaction`, e vários campos dentro de `source`). Sem isso, o pydantic recusaria a mensagem inteira por causa de um campo desconhecido. Com isso, o model pega o que precisa e ignora o resto — e um upgrade do Debezium que adicione campos não quebra nada.

**`populate_by_name=True`** permite construir o objeto pelos dois nomes: `ChangeEvent(op="c")` e `ChangeEvent(operation="c")`. Sem isso, só o alias funcionaria, o que atrapalha em teste.

**`default_factory=ChangeSource`** cria um `ChangeSource` vazio quando o evento não traz `source`.

Por que `default_factory` e não `= ChangeSource()`? Repare que `default_factory` recebe a **classe sem parênteses** — a função em si, chamada a cada objeto novo, dando um exemplar diferente para cada. É o mesmo mecanismo de callback do tratador de sinal.

O motivo é a armadilha clássica do Python: um valor padrão escrito direto é criado **uma vez só**, quando a classe é definida, e compartilhado por todos os objetos. Se um deles alterasse esse valor, todos os outros veriam a mudança.

Vale a ressalva: **o pydantic protege você disso** — ele copia o valor padrão a cada objeto, então aqui `= ChangeSource()` também funcionaria. `default_factory` continua sendo a escolha certa por dois motivos: expressa a intenção sem depender dessa gentileza da biblioteca, e é o hábito que salva fora do pydantic, onde a armadilha é real:

```python
def adicionar(item, lista=[]):    # NAO faca isso
    lista.append(item)
    return lista

adicionar(1)    # [1]
adicionar(2)    # [1, 2]  <- a mesma lista de antes
```

**`| None` nos campos.** `before: Columns | None = None` significa "um dicionário de colunas, ou nada". Isso descreve a realidade: num `INSERT` não existe `before`; num `DELETE` não existe `after`.

Note a diferença entre as duas metades: a primeira `None` é o **tipo** (pode ser nada); a segunda é o **valor padrão** (se não vier, é nada).

**`Columns`**

```python
Columns = dict[str, JsonValue]
```

Outro apelido de tipo: "um dicionário de nome de coluna para valor".

`JsonValue` é um tipo do pydantic que significa "qualquer coisa que exista em JSON": texto, número, booleano, nulo, lista ou dicionário dessas coisas. É usado porque as colunas mudam de tabela para tabela — `users` tem `nome`, `movies` tem `titulo` — e não dá para declarar antes.

A alternativa seria `Any`, que significa "qualquer coisa, inclusive o que não é JSON". `JsonValue` é mais honesto e ainda permite ao pydantic validar.

### As operações

```python
class Operation(StrEnum):
    CREATE = "c"
    UPDATE = "u"
    DELETE = "d"
    SNAPSHOT_READ = "r"
    TRUNCATE = "t"
```

As letras são o que o Debezium escreve no campo `op`.

| Letra | Nome     | Quando acontece                                                             |
|---    |---       |---                                                                          |
| `c`   | create   | um `INSERT` no Postgres                                                     |
| `u`   | update   | um `UPDATE`                                                                 |
| `d`   | delete   | um `DELETE`                                                                 |
| `r`   | read     | leitura do snapshot inicial, quando o conector começa e lê a tabela inteira |
| `t`   | truncate | um `TRUNCATE TABLE`                                                         |

`r` merece atenção: não é uma mudança, é a foto do estado que já existia quando o Debezium entrou em cena.

Como o campo está anotado `operation: Operation`, uma letra desconhecida é **rejeitada** pelo pydantic — a mensagem cai no `except` e vira aviso, em vez de virar uma linha com operação sem sentido.

### Qual é a linha?

Em `src/models/delta_row.py`:

```python
def row_state(event: ChangeEvent) -> Columns:
    """Estado util da linha. Num delete ele esta em `before`, nao em `after`."""
    if event.operation is Operation.DELETE:
        return event.before or {}

    return event.after or {}
```

Aqui está a decisão central da tradução.

Num `INSERT` ou `UPDATE`, a linha que interessa é o **depois**. Num `DELETE`, o `after` é nulo — a linha deixou de existir —, então o único estado disponível é o **antes**. É por isso que a linha de um delete ainda carrega os valores das colunas: eles vêm de `before`.

**`is` e não `==`.** Para enums, `is` compara se são exatamente o mesmo objeto. Como cada membro do enum existe uma vez só na memória, `is` é a forma correta e mais rápida.

**`or {}`** trata o caso de o campo ser nulo. Em Python, `a or b` devolve `a` se `a` for "verdadeiro", senão `b`. Como `None` é falso, `event.before or {}` devolve um dicionário vazio quando `before` não veio.

Isso é o que permite a função prometer devolver `Columns` sempre, sem `| None` no retorno. O chamador não precisa checar nulo — checa se está vazio.

```python
def has_row_state(event: ChangeEvent) -> bool:
    """Um truncate, ou um delete sem `before`, nao tem linha para gravar."""
    return bool(row_state(event))
```

`bool(...)` converte para verdadeiro/falso. Dicionário vazio vira `False`, dicionário com algo vira `True`.

Dois casos caem aqui: um `TRUNCATE`, que não fala de linha nenhuma; e um `DELETE` sem `before`, que acontece quando a tabela não está configurada com `REPLICA IDENTITY FULL` no Postgres.

### Montar a linha final

```python
def build_delta_row(event: ChangeEvent) -> DeltaRow:
    return DeltaRow(
        columns=row_state(event),
        operation=event.operation,
        deleted=event.operation is Operation.DELETE,
        occurred_at_ms=event.occurred_at_ms,
        source_log_sequence_number=event.source.log_sequence_number,
        source_table=event.source.table,
    )
```

`DeltaRow` separa duas coisas que estavam misturadas: as **colunas da tabela original** e os **metadados da mudança**.

```python
class DeltaRow(BaseModel):
    columns: Columns
    operation: Operation
    deleted: bool
    occurred_at_ms: int | None
    source_log_sequence_number: int | None
    source_table: str | None
```

### Achatar para gravação

```python
def flatten(row: DeltaRow) -> Columns:
    return {
        **row.columns,
        MetadataColumn.OPERATION: str(row.operation),
        MetadataColumn.DELETED: row.deleted,
        ...
    }
```

*Flatten* é achatar. A tabela Delta não tem estrutura aninhada: ela quer um dicionário plano, uma chave por coluna.

**`**row.columns`** — os dois asteriscos "desempacotam" o dicionário dentro do novo. Se `row.columns` é `{"id": 1, "nome": "ana"}`, o resultado começa com essas duas chaves e depois recebe as de metadado.

As colunas de metadado:

| Coluna                         | Vem de            | Serve para                            |
|---                             |---                |---                                    |
| `__operation`                  | `op` do Debezium  | saber se foi insert, update ou delete |
| `__deleted`                    | operação é delete | filtrar linhas removidas na consulta  |
| `__occurred_at_ms`             | `ts_ms`           | quando a mudança aconteceu na origem  |
| `__source_log_sequence_number` | `lsn`             | ordenar duas mudanças da mesma linha  |
| `__source_table`               | `source.table`    | de qual tabela veio                   |

**Por que o prefixo `__`?** Para não colidir. Se a tabela de origem já tivesse uma coluna chamada `operation`, o metadado a sobrescreveria e o dado real se perderia. Duplo underscore é improvável em nome de coluna de negócio.

Os nomes vivem num `StrEnum` (`MetadataColumn`) pelo mesmo motivo dos outros: escrever `"__operaton"` com typo em um lugar criaria uma coluna nova na tabela sem nenhum erro. Com o enum, o typo não compila.

**`str(row.operation)`** converte o enum para texto puro antes de gravar. Sem isso, o pyarrow tentaria gravar um objeto de enum e não saberia o que fazer.

### Por que `__deleted` em vez de apagar a linha

A tabela Delta **acumula** o histórico: cada mudança vira uma linha nova. Um `DELETE` no Postgres não apaga nada no S3 — ele acrescenta uma linha marcada `__deleted = true`.

Isso é o desejado num data lake. Você consegue perguntar "como estava a tabela ontem?", e responde olhando as linhas até aquela data. Para ver só o estado atual, você filtra pela última versão de cada `id` e descarta as marcadas como deletadas.

## Passo 11 — Decidir quando gravar

```python
def is_closed(pending: PendingRows, batch_started_at: float, settings: Settings) -> bool:
    """Um lote fecha por volume ou por idade, o que vier antes."""
    total = count_rows(pending)

    if total == 0:
        return False

    if total >= settings.batch_max_records:
        return True

    return time.monotonic() - batch_started_at >= settings.batch_max_seconds
```

Três verificações, em ordem:

1. **Lote vazio nunca fecha.** Sem isso, num período sem tráfego o código tentaria gravar arquivos vazios a cada 30 segundos.
2. **Cheio?** Chegou a `batch_max_records` (500 por padrão) — grava.
3. **Velho?** Passou de `batch_max_seconds` (30 por padrão) desde a primeira linha — grava mesmo com poucas linhas.

### Por que as duas regras existem

**Só por volume** significaria que, numa carga fraca, 3 linhas ficariam esperando indefinidamente pelas outras 497. O dado nunca chegaria ao S3.

**Só por tempo** significaria que, numa carga alta, o lote poderia crescer a ponto de estourar a memória do pod antes dos 30 segundos.

Juntas, elas dão um teto de latência e um teto de tamanho.

### O problema que o lote resolve

Gravar linha por linha produziria milhares de arquivos minúsculos no S3. Isso é ruim por três motivos: cada gravação é uma chamada de rede (lento e cobrado por requisição); cada arquivo Parquet tem cabeçalho próprio (desperdício); e ler a tabela depois exigiria abrir milhares de arquivos.

É o clássico *small files problem*. O lote é a resposta.

## Passo 12 — Gravar e confirmar

```python
def flush(pending, consumer, settings, aws_session) -> None:
    """Grava no S3 e so entao confirma os offsets, o que da garantia at-least-once."""
    for topic, rows in pending.items():
        delta_sink.write_rows(topic, rows, settings, aws_session)

    pending.clear()
    consumer.commit(asynchronous=False)
```

*Flush* é "descarregar" — esvaziar o que estava acumulado.

`pending.items()` percorre chave e valor juntos: para cada tópico, sua lista de linhas. Uma gravação por tabela.

`pending.clear()` esvazia o dicionário para o próximo lote começar do zero.

### A ordem importa mais que tudo

**Grava no S3 primeiro. Confirma o offset depois.**

Considere um pod que morre no meio. Há duas ordens possíveis:

| Ordem            | Se o pod morre no meio | Resultado                                         |
|---               |---                     |---                                                |
| grava → confirma | gravou, não confirmou  | o Kafka reentrega; as linhas são gravadas de novo |
| confirma → grava | confirmou, não gravou  | o Kafka acha que entregou; **as linhas somem**    |

A primeira ordem produz **duplicatas**. A segunda produz **perda silenciosa** — pior, porque ninguém percebe.

Isso tem nome: **at-least-once** (ao menos uma vez). Toda mensagem é processada pelo menos uma vez, possivelmente mais.

A alternativa perfeita, *exactly-once*, exigiria que gravação e confirmação acontecessem juntas ou nenhuma das duas — uma transação abrangendo Kafka e S3, que esses dois sistemas não oferecem entre si.

Como as linhas duplicadas trazem `__source_log_sequence_number`, quem consulta consegue identificá-las e ficar com uma só.

### `commit(asynchronous=False)`

`asynchronous=False` faz a chamada **esperar** a confirmação do Kafka antes de seguir.

Com `True`, a função voltaria na hora e a confirmação seria enviada em segundo plano — e o pod poderia encerrar antes de ela chegar, reabrindo a janela que a ordem cuidadosa acabou de fechar.

## Passo 13 — A gravação no S3

Em `src/delta_sink.py`:

```python
def write_rows(topic: str, rows: list[Columns], settings: Settings, aws_session: Session) -> None:
    uri = f"{settings.delta_s3_uri.rstrip('/')}/{table_name(topic)}"

    write_deltalake(
        uri,
        pyarrow.Table.from_pylist(rows),
        mode="append",
        schema_mode="merge",
        storage_options=storage_options(aws_session, settings.aws_region),
    )
    log.info("gravadas %d linhas em %s", len(rows), uri)
```

### O endereço

`rstrip('/')` remove barras do fim. Se `DELTA_S3_URI` vier como `s3://bucket/cdc/`, sem isso o resultado teria barra dupla: `s3://bucket/cdc//cdc_public_users`.

### O nome da tabela

```python
def table_name(topic: str) -> str:
    """cdc.public.users vira cdc_public_users."""
    characters = [character if character.isalnum() else "_" for character in topic]
    return "".join(characters).strip("_")
```

Nome de tabela não aceita ponto. A função troca tudo que não é letra nem dígito por underscore.

A primeira linha é uma **compreensão de lista**, uma forma compacta de construir listas. Equivale a:

```python
characters = []
for character in topic:
    if character.isalnum():
        characters.append(character)
    else:
        characters.append("_")
```

`isalnum()` responde se o caractere é letra ou dígito.

`"".join(characters)` cola a lista numa string só, sem separador. `.strip("_")` remove underscores das pontas.

### O formato colunar

```python
pyarrow.Table.from_pylist(rows)
```

`rows` é uma lista de dicionários — organizada **por linha**:

```python
[{"id": 1, "nome": "ana"}, {"id": 2, "nome": "bob"}]
```

O `pyarrow` converte para organização **por coluna**:

```
id:   [1, 2]
nome: ["ana", "bob"]
```

Parquet, o formato dos arquivos dentro de uma tabela Delta, é colunar. A vantagem: valores da mesma coluna têm o mesmo tipo e costumam se parecer, o que comprime muito melhor. E uma consulta que só pede `nome` lê apenas aquele bloco, sem tocar no resto.

### `mode="append"`

Acrescenta ao que já existe, em vez de substituir (`overwrite`) ou falhar se a tabela existir (`error`).

Faz sentido porque cada lote é um pedaço novo do histórico. Nada do que já foi gravado deve ser tocado.

### `schema_mode="merge"`

O *schema* é a lista de colunas e seus tipos.

Se alguém rodar `ALTER TABLE users ADD COLUMN telefone` no Postgres, os eventos passam a ter uma coluna a mais. Sem `merge`, a gravação seria recusada por divergência de schema, e o pipeline pararia. Com `merge`, a coluna é adicionada à tabela Delta; as linhas antigas ficam com nulo ali.

### As credenciais

```python
def storage_options(aws_session: Session, aws_region: str) -> dict[str, str]:
    """Credenciais resolvidas a cada gravacao porque o Pod Identity as renova."""
    credentials = aws_session.get_credentials().get_frozen_credentials()

    options = {
        "AWS_REGION": aws_region,
        "AWS_ACCESS_KEY_ID": credentials.access_key,
        "AWS_SECRET_ACCESS_KEY": credentials.secret_key,
        "AWS_S3_ALLOW_UNSAFE_RENAME": "true",
    }

    if credentials.token:
        options["AWS_SESSION_TOKEN"] = credentials.token

    return options
```

**Por que a cada gravação?** A biblioteca `deltalake` é escrita em Rust e não sabe conversar com o `boto3` — é preciso entregar as credenciais explicitamente. E o Pod Identity entrega credenciais **temporárias**, que expiram em algumas horas. Resolver uma vez na subida daria `ExpiredToken` no meio da madrugada. Resolvendo a cada lote, o `boto3` devolve sempre as válidas.

**`get_frozen_credentials()`** tira uma foto imutável das credenciais naquele instante. Sem isso, o `boto3` poderia renová-las no meio da leitura e você montaria um dicionário com a chave de um conjunto e o segredo de outro.

**`if credentials.token`** — credenciais temporárias vêm em três partes: chave, segredo e um *token de sessão*. Credenciais permanentes têm só as duas primeiras. O `if` cobre os dois casos.

**`AWS_S3_ALLOW_UNSAFE_RENAME`** merece explicação. Para gravar de forma atômica, o Delta escreve num arquivo temporário e depois o renomeia. Num sistema de arquivos comum, renomear é instantâneo e atômico. O S3 **não tem renomear** — ele copia e apaga, e dois escritores simultâneos poderiam se atropelar.

A proteção normal seria uma trava externa (uma tabela no DynamoDB). Este projeto não tem, então a biblioteca exige que você declare que sabe do risco. É seguro aqui porque só existe **um pod** gravando — `replicas = 1` no Deployment. Se um dia forem dois, essa linha vira um problema real.

## Passo 14 — Encerrar

Quando o `SIGTERM` chega, o laço termina e o código volta ao `main`:

```python
try:
    pipeline.run(settings, consumer, aws_session)
finally:
    consumer.close()

log.info("encerrado")
```

`try` / `finally` garante que `consumer.close()` roda **de qualquer jeito** — saída normal, erro, ou exceção. Sem isso, uma falha deixaria a conexão pendurada e o Kafka levaria alguns segundos a mais para perceber que o membro do grupo saiu.

Antes de sair, o laço faz uma última gravação:

```python
if count_rows(pending) > 0:
    flush(pending, consumer, settings, aws_session)
```

É o que impede a perda das linhas já lidas e ainda não gravadas.

---

# Parte 5 — Tipagem, resumida

Python não obriga tipos, mas eles servem a três propósitos aqui: o editor avisa erros antes de rodar, o pydantic os usa para converter e validar, e quem lê entende o que a função espera sem abrir a implementação.

| Escrito               | Significa                                 |
|---                    |---                                        |
| `nome: str`           | texto                                     |
| `total: int`          | número inteiro                            |
| `segundos: float`     | número com decimais                       |
| `deleted: bool`       | verdadeiro ou falso                       |
| `-> None`             | a função não devolve valor                |
| `-> bool`             | a função devolve verdadeiro ou falso      |
| `int \| None`         | inteiro **ou** nada                       |
| `dict[str, int]`      | dicionário de texto para inteiro          |
| `list[Columns]`       | lista de `Columns`                        |
| `Columns = dict[...]` | apelido: nome curto para um tipo comprido |

Uma distinção que aparece muito neste código:

- **`| None` em campo de model** é legítimo. `before: Columns | None` descreve o JSON honestamente: num insert esse campo realmente não existe.
- **`| None` em retorno de função** é assinatura fraca: obriga todo chamador a checar antes de usar. Por isso `row_state` devolve `Columns` (vazio quando não há), e a pergunta "tem linha?" ficou em `has_row_state`.

---

# Parte 6 — Rodar e testar

```bash
cd docker/delta-writer

uv sync          # cria .venv e instala as bibliotecas do uv.lock
uv run python -c "from src.models.settings import Settings; print(Settings.model_fields.keys())"
```

`uv` é o gerenciador de pacotes. `pyproject.toml` diz **quais** bibliotecas o projeto usa; `uv.lock` fixa as **versões exatas**, para que a sua máquina e o container instalem exatamente o mesmo.

Construir a imagem:

```bash
docker build -t delta-writer .
docker run --rm delta-writer
```

Sem variáveis de ambiente, o pydantic lista todas as que faltam e o processo sai com código 1 — o mesmo que aconteceria no cluster com um Deployment incompleto.

Em produção, quem sobe este container é a camada `terraform/03-platform`, e os logs saem em:

```bash
kubectl -n cdc logs -f deploy/delta-writer
```
