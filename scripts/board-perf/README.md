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
