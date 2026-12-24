#!/bin/bash
set -eu
fixtures="$(dirname "$0")"
if [[ "$*" == "usage --json" ]]; then
    printf '%s\n' "${GEMINI_API_KEY+set}" > usage-env
    cat "$fixtures/usage-1.6.4.json"
    exit
fi
[[ "$1" == acp ]]
printf '%s\n' "${GEMINI_API_KEY+set}" > acp-env
trap 'printf "sigint\n" >> wire; exit 130' INT
turn=0
while IFS= read -r line; do
    printf '%s\n' "$line" >> wire
    case "$line" in
        *'"method":"initialize"'*)
            if [[ "$SCENARIO" == fallback ]]; then
                sed 's/"loadSession":true/"loadSession":false/' "$fixtures/initialize-1.6.4.json"
            else
                cat "$fixtures/initialize-1.6.4.json"
            fi
            ;;
        *'"method":"session/new"'*)
            if [[ "$SCENARIO" == config ]]; then
                sed -n '1p' "$fixtures/config-1.6.4.jsonl"
            else
                cat "$fixtures/session-1.6.4.json"
            fi
            ;;
        *'"method":"session/set_config_option"'*)
            case "$line" in
                *'"configId":"model"'*) sed -n '2p' "$fixtures/config-1.6.4.jsonl" ;;
                *'"configId":"thought_level"'*) sed -n '3p' "$fixtures/config-1.6.4.jsonl" ;;
            esac
            ;;
        *'"method":"session/load"'*)
            printf '%s\n' '{"jsonrpc":"2.0","id":2,"result":{}}'
            ;;
        *'"method":"session/prompt"'*)
            turn=$((turn + 1))
            if [[ "$turn" == 2 ]]; then
                printf '%s\n' '{"jsonrpc":"2.0","id":4,"result":{"stopReason":"end_turn"}}'
                continue
            fi
            case "$SCENARIO" in
                permission) cat "$fixtures/permission-doc.json" ;;
                native) cat "$fixtures/question-doc.json" ;;
                marker) cat "$fixtures/question-marker-1.6.4.jsonl" ;;
                tools) cat "$fixtures/tools-doc.jsonl"; exit ;;
                config) printf '%s\n' '{"jsonrpc":"2.0","id":5,"result":{"stopReason":"end_turn"}}' ;;
                quota) cat "$fixtures/quota-error-doc.json"; exit ;;
                interrupt|cancel)
                    printf '%s\n' '{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"sample-session","update":{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"Working"}}}}'
                    ;;
                *) printf '%s\n' '{"jsonrpc":"2.0","id":3,"result":{"stopReason":"end_turn"}}' ;;
            esac
            ;;
        *'"method":"session/cancel"'*)
            if [[ "$SCENARIO" == cancel ]]; then
                printf '%s\n' '{"jsonrpc":"2.0","id":3,"result":{"stopReason":"cancelled"}}'
            fi
            ;;
        *'"id":"permission-1"'*|*'"id":701'*)
            printf '%s\n' '{"jsonrpc":"2.0","id":3,"result":{"stopReason":"end_turn"}}'
            ;;
    esac
done
