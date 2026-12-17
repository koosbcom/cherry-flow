# Cherry Flow

Cherry Flow é um app de Mac que mostra e conduz um fluxo de trabalho com agentes: cards num quadro, um dispatcher que leva cada card de To Do até o PR mergeado, e threads do T3 Code que constroem, revisam e decidem. Junto vêm duas ferramentas de linha de comando: `cherry-agent`, o agente que guarda o banco de cards e roda o dispatcher em segundo plano, e `cherry-flow`, que expõe os cards por MCP para qualquer cliente de agente.

Não tem relação com o Cherry Studio nem com nenhum outro produto de nome parecido.

## Requisitos

- Mac com Apple Silicon (M1 ou mais novo), macOS 26+. O zip só traz binários arm64.
- T3 Code 0.1.x aberto (a faixa testada é a da 0.1.7). Com outra versão, o app avisa "This T3 version is not supported yet".
- [`gh`](https://cli.github.com) logado na sua conta do GitHub (`gh auth login`), com acesso aos repos que você vai adicionar.
- `git`.

## Instalar

1. Baixe `Cherry-Flow-<versão>.zip` da página de releases do GitHub **pelo navegador**. Confira o SHA-256 das notas do release com `shasum -a 256 ~/Downloads/Cherry-Flow-*.zip`.
2. Abra o zip (dois cliques) e mova `Cherry Flow.app` para `/Applications`.
3. Dê dois cliques no app. O macOS bloqueia, porque o app é assinado ad hoc e não é notarizado. Feche o aviso.
4. Abra **Ajustes do Sistema ▸ Privacidade e Segurança**, desça até **Segurança** e clique em **Abrir Assim Mesmo** ao lado de "Cherry Flow". Confirme com a sua senha. O botão só aparece por cerca de 1 hora depois da tentativa do passo 3; se sumir, tente abrir o app de novo.

Control-clique ▸ Abrir não libera mais apps sem notarização desde o macOS Sequoia, então não use esse caminho.

**Plano B** (não confirmado em todos os Macs): se o botão não aparecer, tire a marca de quarentena que o navegador pôs no app e abra de novo:

```sh
xattr -dr com.apple.quarantine "/Applications/Cherry Flow.app"
```

## Primeiros passos

1. **Agente.** Em **Settings ▸ Agent** (Ajustes ▸ Agente), clique em **Install** (Instalar). O app copia o `cherry-agent` de dentro dele para `~/Library/Application Support/Cherry Flow/bin/` e o registra para abrir no login. Quando o app e o agente estão em versões diferentes, o app mostra as duas e não grava nada pelo agente até você clicar em **Update** (Atualizar) no mesmo lugar.
2. **T3.** Com o T3 Code aberto, vá em **Settings ▸ Advanced ▸ T3 Code** (Ajustes ▸ Avançado) e clique em **Connect T3** (Conectar o T3). O app cria um token só de leitura no T3, válido por 90 dias, e guarda na sua Keychain.
3. **Projeto.** Clique em **Add project…** (Adicionar projeto…) na barra lateral (ou ⇧⌘N) e escolha a pasta de um repo clonado. O app detecta o repo no GitHub, pergunta o que falta e registra o projeto no `dispatcher.json`; no primeiro projeto, o dispatcher passa a rodar (modo live). Para o primeiro teste, use um repo sandbox.
4. **Primeiro card.** Crie uma funcionalidade nesse projeto. O dispatcher abre uma thread no T3 para cada card, o builder abre o PR e o card anda até Done quando o PR é mergeado.

## MCP para qualquer cliente

O app, ao abrir, liga o `cherry-flow` num caminho fixo. Qualquer cliente MCP que aceite um servidor por stdio usa esse caminho com o argumento `mcp`:

```json
{
  "mcpServers": {
    "cherry-flow": {
      "command": "/Users/<você>/Library/Application Support/Cherry Flow/bin/cherry-flow",
      "args": ["mcp"]
    }
  }
}
```

No Claude Code:

```sh
claude mcp add cherry-flow -- "$HOME/Library/Application Support/Cherry Flow/bin/cherry-flow" mcp
```

Use sempre o caminho absoluto: o `cherry-flow` não é posto no PATH.

## Prompt da Keychain depois de atualizar

O app é assinado ad hoc, então cada versão nova tem uma assinatura diferente. Depois de atualizar, o macOS pode pedir permissão na primeira vez que o Cherry Flow lê um item que ele mesmo guardou na Keychain (o token do T3 ou as credenciais dos projetos). Isso é esperado: digite a senha e escolha **Permitir Sempre**.

## Desinstalar

```sh
"/Applications/Cherry Flow.app/Contents/MacOS/cherry-agent" uninstall
```

Isso para o agente e tira o registro de login; o banco de cards e os backups ficam em `~/Library/Application Support/Cherry Flow/`. Depois apague `Cherry Flow.app` de `/Applications`. Para apagar também os dados, remova `~/Library/Application Support/Cherry Flow/` e `~/Library/Logs/Cherry Flow/`.

## Para quem desenvolve

Veja [AGENTS.md](AGENTS.md): build com `swift build`, testes com `swift test`, o app com `scripts/build-app.sh` e o zip de release com `scripts/release.sh`.

## Licença

MIT. Veja [LICENSE](LICENSE).
