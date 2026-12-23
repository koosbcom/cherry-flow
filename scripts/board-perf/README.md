# Medição do painel no Mac (CF-509)

A origem da branch de desempenho é `7d6508fa1cdd161b3a7c2c8ca6c3d073daba7cca`. A [referência A/A coletada no Mac](reference.json) registra as latências, a CPU e o RSS das duas builds. As duas compilações usam esse código de origem e o diff de sondas de `f3177e4`. O commit `8de4a7f` acrescenta uma pausa de arranque ativada somente durante a gravação do perfil. Em uma comparação posterior, use o SHA da otimização para a segunda build.

## Dispensa do CF-514

Sergio dispensou a medição, a coleta D1 e a meta de 0,10 no quadro grande para o CF-514. O card é concluído com as mudanças já integradas e as regressões determinísticas existentes de arranque, seleção e projeção, detalhes do card e atualização do quadro. O protocolo D1 abaixo continua valendo para os demais cards que exigirem medição.

## Preparação

Use um Mac com a sessão gráfica ativa, Xcode com Instruments e Python 3.10 ou superior. A ferramenta que inicia a coleta precisa ter acesso à Acessibilidade do macOS. Deixe o painel visível e use as mesmas condições de monitor, energia e carga nos dois lados.

No checkout do CF-509, prepare o diff das sondas a partir do commit que as introduziu. Guarde o diff junto dos resultados. A build do painel e a do agente vêm do mesmo SwiftPM.

```sh
ref=7d6508fa1cdd161b3a7c2c8ca6c3d073daba7cca
probe_commit=8de4a7fb35b0c5ee751277359220aaccd29993bd
mkdir -p .build/board-perf
git diff "$ref" "$probe_commit" -- Sources ':(exclude)Sources/CherryFlow/BoardPerf.swift' \
  > .build/board-perf/probe.patch
git diff "$ref" "$probe_commit" -- Sources/CherryFlow/BoardPerf.swift \
  >> .build/board-perf/probe.patch

swift build --scratch-path .build/board-perf/swift-a
swift build --scratch-path .build/board-perf/swift-b
for side in a b; do
  python3 -B scripts/board-perf/measure.py seal \
    --bin ".build/board-perf/swift-$side/debug" \
    --output ".build/board-perf/$side" \
    --probe-diff .build/board-perf/probe.patch \
    --configuration debug --source-sha "$ref"
done
```

Esses comandos compilam a referência a partir do commit das sondas. Para medir outro SHA da feature, aplique o mesmo `probe.patch` em um checkout desse SHA, compile com o mesmo toolchain e configuração e passe o SHA desse checkout ao preparar a segunda build. Use caminhos explícitos para as duas builds e um diretório novo por rodada:

```sh
caffeinate -di python3 -B scripts/board-perf/measure.py measure \
  --baseline .build/board-perf/a --candidate .build/board-perf/b \
  --output .build/board-perf/comparacao --rounds 3 --repetitions 6 --idle 145

caffeinate -di python3 -B scripts/board-perf/measure.py measure \
  --baseline .build/board-perf/a --candidate .build/board-perf/b \
  --output .build/board-perf/perfis --profile --idle 145
```

A preparação monta cópias descartáveis com identificadores próprios. O executor verifica os binários, a configuração compilada, o caminho do processo aberto pelo macOS o SHA-256 do diff e, no exemplo, a identidade do arquivo que define o SampleBoard. Cada processo recebe um home descartável. No quadro grande, o CherryAgent também tem banco e socket próprios. No exemplo, as leituras ficam no mesmo home isolado e o app usa o `SampleBoard`. O pacote de medição contém o painel e o CherryAgent. As sondas suspendem T3, notificações, registro no login e atualização de releases nos dois casos, para não consultar contas da sessão. A leitura do quadro pelo socket e seu agendamento seguem o caminho normal. O teste de Acessibilidade aciona os botões do app. A latência inclui o custo de consultar essa API.

## Protocolo

- O executor prepara o banco com 1.200 cards inventados, dois projetos e um comentário por card, antes de iniciar o app. A outra massa é o exemplo existente, com 211 cards e três projetos.
- O primeiro processo de cada lado aquece caches do sistema. Seus dados brutos ficam no diretório de saída e saem da estatística. Após o aquecimento, cada rodada abre um processo novo e alterna a ordem das builds.
- O lançamento vai do início do processo, informado pelo macOS, até a tela Overview e os dois botões de projeto habilitados na árvore de Acessibilidade. A ida ao Board fica fora das ações medidas.
- A seleção vai do acionamento do botão até o card esperado aparecer e a árvore deixar de mostrar cards de outro projeto. A abertura vai do acionamento do card até a descrição recolhida estar disponível e o estado dos comentários desse card constar na interface. A primeira passagem por cada projeto e card é contada separadamente das demais.
- A primeira rodada de cada massa inclui uma janela de repouso por build, com o painel visível após cinco segundos de estabilização. O executor converte o delta dos contadores Mach de CPU do processo em nanossegundos e divide pelo tempo monotônico decorrido. A CPU é expressa em porcentagem de um núcleo. O relatório registra a razão de conversão do Mac em `cpu_timebase_ns_per_tick` (numerador e denominador). Amostra RSS aproximadamente uma vez por segundo, em bytes, e guarda mediana e pico. Para o quadro grande, a janela só é válida quando inclui pelo menos duas leituras do quadro.
- `report.json` contém metadados, unidades, contagens, mediana e p95 interpolado. Cada JSONL registra as observações em nanossegundos monotônicos e os IDs medidos. Os logs registram as leituras do quadro. O Time Profiler e o SwiftUI gravam outros processos. O Instruments se anexa antes da criação do modelo e da cena. A gravação começa com o executável já carregado e usa pausas de três segundos entre ações para facilitar a leitura das trilhas.

## Alteração externa do quadro

Em outro terminal, inicie uma cópia do quadro com o mesmo importador. O comando imprime o socket e mantém o agente ativo até Ctrl-C.

```sh
python3 -B scripts/board-perf/measure.py fixture --build .build/board-perf/a
```

Use o socket informado em `socket`. A API local aceita a alteração e devolve a lista nova.

```sh
curl --fail --unix-socket "$socket" -X PUT -H 'X-Cherry-Author: user' \
  'http://localhost/1/cards/CF-1?idList=perf-0'
```

## Validação do coletor

```sh
python3 -B -m unittest discover -s scripts/board-perf
```

## Projeto escolhido no estágio local

Use uma cópia estática do quadro escolhido, mantida em um diretório privado. Coloque nela `board.json` e `actions.json` no formato de `cherry-agent import`. Em `targets.json`, inclua dois trios `[projeto, ID CF após a importação, contagem de comentários como texto]`. Escolha cards visíveis no Board com descrição e mantenha os mesmos alvos em todos os ensaios. Passe `--scenario caminho/para/copia --mass local` aos dois comandos de coleta. O executor importa a mesma cópia para cada lançamento e registra seu hash. Guarde os resultados do projeto real no estágio local. O PR publica a medição dos quadros inventados.

## Aceite do painel no Mac (CF-515)

Sergio dispensou a meta de 0,10 nas duas massas inventadas do CF-515 e
aceitou a primeira seleção de projeto no exemplo com razão de até 1,23.
A última coleta completa registrou 1,22621 nessa série. As outras séries
ainda exigem queda da mediana. S4 e S5 mantêm os vereditos da
[última coleta completa](acceptance-result.json).

Em um checkout limpo da feature com o executor, prepare o diff `probe.patch`
como acima. As sondas de D1 já fazem parte da feature. O arquivo de referência
pode ser compilado dentro do próprio checkout e sem trocar de branch.

```sh
ref=7d6508fa1cdd161b3a7c2c8ca6c3d073daba7cca
probe_commit=8de4a7fb35b0c5ee751277359220aaccd29993bd
mkdir -p .build/board-perf/baseline-source
git archive "$probe_commit" | tar -x -C .build/board-perf/baseline-source
swift build --package-path .build/board-perf/baseline-source \
  --scratch-path .build/board-perf/swift-a
swift build
python3 -B scripts/board-perf/measure.py seal \
  --bin .build/board-perf/swift-a/debug --output .build/board-perf/a \
  --probe-diff .build/board-perf/probe.patch --configuration debug --source-sha "$ref"
python3 -B scripts/board-perf/measure.py seal \
  --bin .build/debug --output .build/board-perf/b \
  --probe-diff .build/board-perf/probe.patch --configuration debug --source-sha "$(git rev-parse HEAD)"
```

```sh
caffeinate -di python3 -B scripts/board-perf/acceptance.py \
  --baseline .build/board-perf/a --candidate .build/board-perf/b \
  --output .build/board-perf/aceite
```

O comando usa as massas e as séries de D1. Cada build aquece uma vez e
participa de três rodadas, com seis pares de seleção e abertura por rodada.
O relatório mantém lançamento, primeira seleção, repetição de seleção,
primeira abertura e repetição de abertura como séries distintas. Ele inclui as
amostras, a mediana, o p95 e as razões por rodada para mostrar a variação
residual. A primeira interação confirma que o painel lançado permite selecionar
um projeto. O relatório calcula a menor razão exata e indica se ela atingiu
0,10. Nas massas inventadas, a dispensa mantém esse dado no relatório e
permite o aceite mesmo acima de 0,10.

A execução verifica os IDs na árvore de Acessibilidade, abre a descrição e
confere seu texto e o dos comentários. A troca rápida exercita o último projeto
e o último card selecionados. O cenário de status só roda no quadro grande. Ele
abre outro processo, move o card entre colunas por um PUT no agente isolado e
observa a coluna e o status pela interface, sem entrada local após a escrita.
O limite da candidata é de 70 s, incluindo os 60 s da leitura com o painel
visível e um ciclo de 10 s do agendador. A coleta observa ambas as builds por
até 90 s para registrar inclusive uma atualização que ultrapasse o limite.
O teste de repouso mede CPU média e RSS
mediano e de pico na janela de 145 s, em outro processo em relação ao PUT.
A queda de CPU e RSS é obrigatória no quadro normal, e os resultados do exemplo
também constam do relatório.

Use um diretório novo a cada execução. `report.json` inclui os SHAs, as séries e
vereditos e referencia os JSONL das observações. Uma tentativa inválida repete o
par na mesma ordem e conserva os arquivos das duas tentativas. O comando devolve
`0` com todos os requisitos atendidos, `1` quando uma comparação válida reprova
e `2` para uma coleta impossível, incompatível ou incompleta.

Acrescente `--only S1`, `--only S2`, `--only S3`, `--only S4` ou `--only S5`
para aplicar o veredito de um cenário. Use `--only S1 --only S2 --only S3`
para repetir só as latências com a mesma dispensa do aceite integrado, sem
esperar as janelas de S4 e S5. Os três cenários de latência compartilham a
sequência D1.

No estágio local, passe `--scenario caminho/para/copia`. Além dos três arquivos
de D1, inclua `acceptance.json`, com `alternateCard` (outro card visível no
primeiro projeto) e `content` (objeto por ID CF com `description`, `comments`
e `count`). Copie o texto e a contagem esperados dos dois alvos e do card
alternativo. A comparação importa cópias descartáveis e só faz leituras durante
as medições locais. O cenário com PUT fica reservado à massa inventada.
