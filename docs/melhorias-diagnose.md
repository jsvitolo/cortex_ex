# Melhorias: diagnóstico de produção no cortex_ex

Proposta de evolução do `diagnose` e do controle de acesso do cortex_ex. O objetivo é que o cortex_ex diagnostique problemas de
produção melhor que o otp_debug_mcp, mantendo a linha do
projeto: permissões definidas pelo admin, checadas no servidor, e auditoria
centralizada no banco da aplicação.

## Ponto de partida

O `diagnose` atual (cerca de 1.000 linhas em `lib/cortex_ex/diagnostics.ex`,
nos módulos de `lib/cortex_ex/diagnostics/` e em
`lib/cortex_ex/mcp/tools/diagnose.ex`) responde "tem algo óbvio errado neste
node agora, e o que a aplicação sentiu no mesmo período?". Ele só lê o node e
verifica:

- mailboxes longas ou crescendo e processos com muita memória, com o arquivo e
  a linha em que o processo estava;
- tabelas de átomos, processos e ports perto do limite;
- pressão nos schedulers pelo run queue (sem a fila dos dirty CPU);
- reinícios de supervisores, tabelas ETS grandes, processos esperando outros e
  chamadas em ciclo, fragmentação dos alocadores e processos muito ocupados
  (melhoria 2, na branch `feat/diagnose-checks`).

Quando há achados, `conclusions` os coloca lado a lado com requests, erros,
telemetria, logs e filas do Oban do último minuto (melhoria 1, já feita).

O otp_debug_mcp tem 21 verificações e conclusões que juntam os achados, chegando
à linha do código e a quem manda as mensagens. A comparação:

| | otp_debug_mcp | cortex_ex |
|---|---|---|
| Profundidade na BEAM | 21 verificações, conclusões | 11 tipos de achado |
| Conclusões | juntam achados da BEAM | cruzam achados da BEAM com a aplicação |
| Contexto da aplicação | nenhum | requests, erros, logs, telemetria, Ecto, Oban, LiveView, PubSub |
| Quem decide o acesso | a própria pessoa que investiga, num diálogo no cliente | o admin, por pessoa, checado no servidor |
| "Só leitura" | variável de ambiente global | permissão por pessoa (`member`, `can_write`, `admin`) |
| Auditoria | arquivo JSONL na máquina de quem investiga | tabela `cortex_ex_audit_log` no banco da aplicação |
| Aplicação com HTTP travado | ainda conecta pela distribuição Erlang | fica sem acesso |

A estratégia não é copiar as 21 verificações. É usar o que só o cortex_ex tem:
ele roda dentro da aplicação, e tem permissões e auditoria centralizadas.

## Melhorias

Em ordem de prioridade. Cada uma diz qual permissão exige e o que vai para a
auditoria.

### 1. Conclusões que ligam o sintoma na BEAM à causa na aplicação

**Status.** Implementada no PR #3, em `lib/cortex_ex/diagnostics/conclusions.ex`
e documentada em `docs/diagnose.html`. O que foi feito difere da proposta
original abaixo em alguns pontos:

- A relação é marcada como `temporal_overlap`: o resultado diz que coincidência
  no tempo não prova causa, em vez de afirmar uma causa.
- Os requests são agrupados por método + controller + ação, e não pelo path,
  que pode ter tokens ou IDs de clientes. Não entram URLs, parâmetros, SQL nem
  textos dos logs.
- A janela é fixa: os últimos 60 s comparados com os 60 s anteriores. O
  resultado não diz "desde quando" o problema começou.
- Também entram logs de warning ou acima dos PIDs dos achados.
- Fontes que falham ou estouram o tempo limite (100 ms por fonte, 150 ms no total)
  aparecem em `unavailable_sources`.

O que ainda falta:

- A correlação usa só os achados que sobram depois do `limit`.
- O `summary` cita só o primeiro achado e um exemplo de cada fonte.
- Saber "desde quando" depende do gravador (melhoria 6).

**Problema.** O `diagnose` mostra cada achado separado e para na BEAM: "a
mailbox do processo X está crescendo". Quem investiga ainda precisa descobrir
qual funcionalidade do produto está sofrendo e desde quando.

**Proposta.** Um módulo `CortexEx.Diagnostics.Conclusions` que recebe os achados
do `diagnose` e cruza com os dados que o cortex_ex já guarda, na mesma janela de
tempo:

- `CortexEx.RequestTracker` (últimos 2.000 requests, com `duration_ms` e
  `timestamp`): rotas cujo tempo de resposta subiu;
- `CortexEx.ErrorTracker` (últimos 1.000 erros, com frequência por tipo): erros
  que começaram ou aumentaram;
- `CortexEx.TelemetryTracker`: queries Ecto lentas (`get_slow_queries/1`) e
  requests lentos (`get_slow_requests/1`);
- filas do Oban, quando ele estiver presente.

Cada conclusão descreve o problema uma vez, com os números e as fontes. Exemplo:

> A mailbox de `MyApp.PriceCache` cresce 2.000 mensagens por segundo. Desde
> 14:02, o p95 de `POST /checkout` foi de 80 ms para 4 s, há 312 erros
> `DBConnection.ConnectionError` e a query `prices` passou de 900 ms.
> Fontes: diagnose, requests, errors, slow_queries.

O resultado do `diagnose` passa a ter `conclusions` antes de `findings`.

**Permissão.** `:read`. Usa só dados que o cortex_ex já coleta.

**Auditoria.** Sem mudança.

**Pronto quando.** Com um processo lento e requests e erros simulados no teste,
o `diagnose` devolve uma conclusão que cita os três; sem requests ou erros
relacionados, devolve só o achado da BEAM.

### 2. Mais verificações, todas sem alterar o node

**Status.** Implementada na branch `feat/diagnose-checks`, em
`lib/cortex_ex/diagnostics/` (`supervisors.ex`, `calls.ex`, `ets.ex`,
`allocators.ex`) e no `busy_process` de `diagnostics.ex`. Diferenças em relação
à proposta abaixo:

- **Reinícios de supervisores:** sem o motivo da última saída, que não fica
  guardado no supervisor. O achado manda procurar em `get_errors` e `get_logs`.
  Só processos iniciados por `:supervisor` recebem chamadas: um filho declarado
  como `:supervisor` que não é um supervisor de verdade poderia cair com uma
  chamada que não conhece.
- **Processos esperando outros:** o destino vem do monitor que a chamada cria,
  e não do stacktrace, que não traz o processo chamado. Quem monitora mais de
  um processo fica de fora. Além de `waited_on`, há `call_deadlock` para
  chamadas em ciclo.
- **Uso de CPU:** reductions medem trabalho, não tempo de CPU. `busy_process` é
  um indício e só aparece no modo padrão.

**Problema.** Problemas comuns de produção não aparecem no `diagnose` atual.

**Proposta.** Novas verificações dentro do `diagnose`:

- **Reinícios de supervisores:** crash loops e supervisores perto da intensidade
  máxima de reinícios, com o motivo da última saída.
- **Memória por categoria e fragmentação:** `:erlang.memory/0` detalhado e
  `:erlang.system_info({:allocator, ...})` para mostrar memória reservada e não
  usada.
- **Uso de CPU por processo:** os processos com mais reductions entre as duas
  amostras que o `diagnose` já tira.
- **ETS crescendo:** tabelas grandes ou crescendo entre as amostras (a ferramenta
  `ets_tables` já lê os dados).
- **Processos esperando outros:** processos parados em `GenServer.call`, a partir
  do stacktrace, e o processo mais esperado.

Nenhuma delas força GC, liga tracing ou executa código no node.

**Permissão.** `:read`.

**Auditoria.** Sem mudança.

**Pronto quando.** Cada verificação tem um teste que provoca o problema e outro
que confirma que um node saudável não gera achado.

### 3. Leituras sensíveis com permissão própria

**Status.** Implementada na branch `feat/read-data-permission`. Diferenças em
relação à proposta abaixo:

- **14 ferramentas, não 4.** Além de `genserver_state`, `ets_lookup`,
  `live_view_assigns` e `get_config`, também devolvem dados: `app_config`,
  `get_request_detail`, `replay_request`, `slow_queries`, `telemetry_metrics`,
  `failed_jobs`, `get_logs`, `get_errors`, `get_error_detail` e
  `sync_errors_to_memory`.
- **`can_write` inclui o acesso a dados.** Quem tem `project_eval` consegue ler
  qualquer coisa; separar os dois daria uma falsa sensação de controle.
- **Membros existentes começam sem acesso a dados** (`can_read_data` falso), e
  um admin libera na tela de admin. A coluna vem na versão 2 da migration.
- **Ocultação** vale para `genserver_state`, `ets_lookup`, `live_view_assigns`,
  `get_config` e `app_config`. Logs, erros, requests e queries são texto livre,
  e a proteção deles é só a permissão.

**Problema.** `genserver_state`, `ets_lookup`, `live_view_assigns` e
`get_config` são `:read`, mas devolvem dados: podem conter dados de clientes e
segredos. Hoje, quem pode rodar o `diagnose` também pode ler o estado de
qualquer processo.

**Proposta.**

- Novo nível de acesso `:read_data` para ferramentas que devolvem dados, e não
  só metadados. `:read` fica para metadados (o `diagnose` nunca lê o conteúdo de
  mensagens).
- Nova flag por pessoa, `can_read_data`, editável na tela de admin.
- Ocultar nas respostas campos com nomes como `password`, `token`, `secret` e
  `key`, configurável por `config :cortex_ex, redact: [...]`.

**Permissão.** Nova: `:read_data`.

**Auditoria.** Mudanças de `can_read_data` ficam registradas como
`permission_changed`, como `can_write` hoje.

**Pronto quando.** Um `member` sem `can_read_data` não vê essas ferramentas em
`tools/list` e recebe `denied` em `tools/call`.

### 4. Verificações que alteram o node, com permissão separada e motivo

**Implementação parcial.** O admin pode conceder `can_intrusive`. As ferramentas
`trace_calls` e `profile` exigem um PID local e um motivo registrado na auditoria.
O `diagnose` com `deep: true` inclui uma nova amostragem desse PID após as
verificações normais. Cada inspeção dura até 3 segundos e o tracing retorna
até 100 chamadas. GC forçado, microstate accounting e rastreamento de mensagens
continuam fora desta versão.

**Problema.** As verificações mais fortes do otp_debug_mcp alteram o node:
forçar GC (vazamento de binários), ligar microstate accounting (uso real de
CPU) e tracing (quem manda mensagens para um processo). No otp_debug_mcp, quem
autoriza é a própria pessoa que investiga.

**Proposta.**

- Novo nível de acesso `:intrusive`, com a flag por pessoa `can_intrusive`, dada
  pelo admin.
- O `diagnose` ganha a opção `deep: true`, que roda essas verificações. Ela
  exige o argumento `reason`, com o motivo.
- Cada verificação tem limite de tempo (tracing por poucos segundos, com limite
  de mensagens) e desliga sozinha.

**Permissão.** Nova: `:intrusive`.

**Auditoria.** O `reason` e a lista do que foi ligado no node vão para
`metadata` da entrada de auditoria.

**Pronto quando.** `deep: true` sem `can_intrusive` é negado e registrado como
`denied`; sem `reason`, devolve erro.

### 5. Acesso temporário de emergência

**Problema.** Dar `can_write` ou `can_intrusive` de forma permanente amplia o
risco. Num incidente, o SRE de plantão precisa desse acesso por algumas horas.

**Proposta.** Na tela de admin, um admin dá uma permissão a uma pessoa por um
prazo (por exemplo, 4 horas), com o motivo ou o número do incidente. O acesso
expira sozinho; `Users.get_permissions/1` passa a considerar a validade.

**Permissão.** Só `admin` concede.

**Auditoria.** Concessão e expiração são registradas como `admin_action`, com o
prazo e o motivo.

**Pronto quando.** Depois do prazo, a ferramenta some de `tools/list` e a
chamada é negada, sem ação manual.

### 6. Gravador sempre ligado dentro da aplicação

**Problema.** O `diagnose` vê só o momento da chamada. O `record` do
otp_debug_mcp só grava a partir de quando alguém o inicia, e normalmente isso é
depois que o problema começou.

**Proposta.** Um processo opcional, `CortexEx.Recorder`, que tira uma amostra
leve a cada 10–30 s (memória por categoria, contagem de processos, ports e
átomos, run queue, maiores mailboxes) e guarda a última hora em memória. O
`diagnose` compara o momento atual com esse histórico: "a memória de binários
era 200 MB às 13:00 e agora é 1,4 GB".

Isso também ajuda quando o HTTP trava: a história até o travamento fica
guardada para quando o endpoint voltar.

**Permissão.** Leitura do histórico: `:read`.

**Auditoria.** Sem mudança. O custo do gravador deve ficar abaixo de 1% de um
scheduler, e o README deve dizer isso.

**Pronto quando.** Desligado por padrão (`config :cortex_ex, recorder: true`
liga); com ele ligado, o `diagnose` mostra a evolução dos números.

### 7. A auditoria como linha do tempo do incidente

**Problema.** A auditoria guarda quem chamou, a ferramenta, os argumentos e o
status, mas não o que foi visto. Depois do incidente, é difícil reconstruir o
que se sabia em cada momento.

**Proposta.**

- Guardar em `metadata` um resumo do resultado do `diagnose`: `status`, tipos de
  achado e conclusões (sem dados sensíveis).
- Um argumento opcional `incident` em todas as ferramentas, gravado na
  auditoria.
- Na tela de admin, um filtro por incidente que mostra a sequência de chamadas.

**Permissão.** Ver a auditoria: `admin`.

**Auditoria.** É a própria melhoria.

**Pronto quando.** Filtrando por um incidente, a tela de admin mostra quem
chamou o quê, quando, e o que o `diagnose` encontrou em cada chamada.

### 8. Diagnóstico do cluster

**Problema.** O `diagnose` só olha o node que recebeu o request.

**Proposta.** Opção `nodes: :all` que roda o `diagnose` em todos os nodes via
`:erpc`, compara os resultados e aponta o node fora do padrão.

**Permissão.** `:read`; a chamada usa a identidade de quem chamou.

**Auditoria.** A lista de nodes lidos vai para `metadata`.

**Pronto quando.** Em um cluster de teste com um node sobrecarregado, o
resultado aponta esse node.

## Ordem sugerida

1. **Melhorias 4 e 5:** com as melhorias 1, 2 e 3 feitas, é onde a linha de
   permissões e auditoria vira diferencial.
2. **Melhorias 6, 7 e 8:** histórico, rastreabilidade e cluster.

## Estabilização do `diagnose`

- Testes cobrem a pontuação relativa ao limite de alerta, a amostra aleatória
  acima de 10.000 processos e o tratamento de erros ao gerar o JSON.
- Cada nó reutiliza a coleta da BEAM por três segundos em cada modo. As
  correlações com a aplicação são recalculadas a cada chamada.
- O `.tool-versions` fixa Elixir 1.19.2 e Erlang/OTP 28.1.1 para o asdf.
