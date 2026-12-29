#!/bin/bash
# Bash only: CI's Swift container has no Python.
set -eu
[[ "${!#}" == app-server ]] || { echo "Expected app-server over stdio" >&2; exit 1; }
fixtures="$(dirname "$0")"
scenario="$CODEX_TEST_SCENARIO"

present() { if [[ -n "${!1+set}" ]]; then printf true; else printf false; fi; }
printf '{"OPENAI_API_KEY":%s,"CODEX_API_KEY":%s}\n' \
    "$(present OPENAI_API_KEY)" "$(present CODEX_API_KEY)" > environment.json

# Prints the recorded value of one method; the fixture keeps one method per line.
fixture() { sed -n "s|^  \"$1\": \(.*[^,]\),\{0,1\}\$|\1|p" "$fixtures/wire-0.180.0.json"; }
reply() { printf '{"id":%s,"result":%s}\n' "$id" "$1"; }
notify() { printf '{"method":"%s","params":%s}\n' "$1" "${2-$(fixture "$1")}"; }
delta() { notify item/agentMessage/delta "$(fixture item/agentMessage/delta | sed "$1")"; }
finish() {
    notify turn/completed "$(fixture turn/completed |
        sed "s/\"status\":\"completed\"/\"status\":\"${1-completed}\"/; s/\"error\":null/\"error\":${2-null}/")"
}

interrupted=""
on_interrupt() {
    printf '{"signal":"SIGINT"}\n' >> calls.jsonl
    interrupted=yes
    finish interrupted
}
trap on_interrupt INT

turns=0
while IFS= read -r line; do
    printf '%s\n' "$line" >> calls.jsonl
    id=""
    if [[ "$line" =~ \"id\":([0-9]+) ]]; then id="${BASH_REMATCH[1]}"; fi
    case "$line" in
        *'"method":"initialize"'*)
            case "$scenario" in
                marker*) reply "$(fixture initialize | sed 's|cherry_flow/0.180.0|cherry_flow/0.85.0|')" ;;
                *) reply "$(fixture initialize)" ;;
            esac
            ;;
        *'"method":"initialized"'*) ;;
        *'"method":"account/read"'*)
            if [[ "$scenario" == api-key ]]; then
                reply '{"account":{"type":"apiKey"},"requiresOpenaiAuth":true}'
            else
                reply "$(fixture account/read)"
            fi
            ;;
        *'"method":"thread/start"'*)
            [[ "$line" =~ \"cwd\":\"([^\"]*)\" ]]
            cwd="${BASH_REMATCH[1]}"
            reply "$(fixture thread/start)"
            ;;
        *'"method":"thread/resume"'*) reply "$(fixture thread/resume)" ;;
        *'"method":"turn/start"'*)
            turns=$((turns + 1))
            reply "$(fixture turn/start)"
            notify turn/started
            case "$scenario" in
                native)
                    printf '{"id":"ask-1","method":"tool/requestUserInput","params":%s}\n' \
                        "$(fixture item/tool/requestUserInput)"
                    ;;
                native-multiple)
                    printf '{"id":701,"method":"item/tool/requestUserInput","params":%s}\n' \
                        "$(fixture item/tool/requestUserInput |
                            sed 's/\]}$/,{"id":"color","question":"Which color?","options":null}]}/')"
                    ;;
                permission)
                    # One path inside the working folder and one outside, plus network access.
                    printf '{"id":702,"method":"item/permissions/requestApproval","params":%s}\n' \
                        "$(fixture item/permissions/requestApproval | sed \
                            -e "s|\"cwd\":\"/example\"|\"cwd\":\"$cwd\"|" \
                            -e "s|\"/example/result.txt\"\]}|\"$(pwd -P)/result.txt\",\"/outside/result.txt\"]},\"network\":{\"enabled\":true}|")"
                    ;;
                quota*) finish failed '{"message":"Usage limit reached","codexErrorInfo":"usageLimitExceeded"}' ;;
                interrupt | signal) notify item/agentMessage/delta ;;
                two-messages)
                    delta 's/Working/Checks done./'
                    delta 's/Working/F1: /; s/sample-message/new-message/'
                    delta 's/Working/FIXED/; s/sample-message/new-message/'
                    finish
                    ;;
                *)
                    if [[ "$scenario" == marker* && $turns == 1 ]]; then
                        delta 's/Working/Pick a shape.\\nQUES/'
                        delta 's/Working/TION: Circle or square?\\n\\n/'
                        case "$scenario" in
                            marker-middle) delta 's/Working/End of example./' ;;
                            marker-earlier-item) delta 's/Working/End of example./; s/sample-message/new-message/' ;;
                        esac
                    else
                        notify item/agentMessage/delta
                    fi
                    finish
                    ;;
            esac
            ;;
        *'"method":"turn/interrupt"'*)
            if [[ "$scenario" == signal ]]; then
                # No reply, so the driver falls back to SIGINT. Bash runs the trap between two sleeps.
                for ((i = 0; i < 300; i++)); do
                    [[ -z "$interrupted" ]] || break
                    sleep 0.1 || true
                done
            else
                reply "$(fixture turn/interrupt)"
                finish interrupted
            fi
            ;;
        *'"method":"account/rateLimits/read"'*)
            case "$scenario" in
                quota-no-reply) ;;
                quota-no-date) reply "$(fixture account/rateLimits/read | sed 's/"resetsAt":[0-9]*/"resetsAt":null/')" ;;
                *) reply "$(fixture account/rateLimits/read)" ;;
            esac
            ;;
        *'"result":'*) finish ;;
        *) echo "Unexpected fixture request" >&2; exit 1 ;;
    esac
done
