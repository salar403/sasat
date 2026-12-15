#!/usr/bin/env bash
set -euo pipefail

project_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)
cd -- "$project_dir"
title='start my day'
prompt='tell me current timestamp'

die() {
    printf 'Start my day: %s\n' "$*" >&2
    exit 1
}

load_env() {
    local name value
    [[ -f .env ]] || return 0
    while IFS='=' read -r name value || [[ -n $name ]]; do
        read -r name <<< "$name"
        case "$name" in
            CODEX_BIN|CODEX_HOME|CODEX_MODEL|OPENAI_API_KEY|START_MY_DAY_TIME) ;;
            *) continue ;;
        esac
        [[ -v $name ]] && continue
        read -r value <<< "$value"
        case "$value" in
            \"*\") value=${value:1:-1} ;;
            \'*\') value=${value:1:-1} ;;
        esac
        export "$name=$value"
    done < .env
}

# Cron uses a POSIX shell. Single-quote each value for that shell.
shell_quote() {
    local value=${1//\'/\'\\\'\'}
    printf "'%s'" "$value"
}

install_cron() {
    local time=${START_MY_DAY_TIME:-07:30} hour minute spool updated error command entry codex_bin
    [[ $time =~ ^([01][0-9]|2[0-3]):([0-5][0-9])$ ]] ||
        die 'START_MY_DAY_TIME must be HH:MM in 24-hour time, for example 07:30.'
    hour=$((10#${BASH_REMATCH[1]}))
    minute=$((10#${BASH_REMATCH[2]}))
    if ! command -v crontab >/dev/null; then
        if [[ -n ${TERMUX_VERSION:-} ]]; then
            die 'Install cron with pkg install cronie termux-services.'
        fi
        die 'Install a cron package that provides crontab.'
    fi
    codex_bin=$(type -P "${CODEX_BIN:-codex}") || die 'Set CODEX_BIN to the Codex executable.'
    [[ $codex_bin == /* ]] || codex_bin=$project_dir/$codex_bin

    command="PATH=$(shell_quote "$(dirname -- "$codex_bin"):$PATH")"
    command+=" CODEX_BIN=$(shell_quote "$codex_bin")"
    if [[ -n ${CODEX_HOME:-} ]]; then
        command+=" CODEX_HOME=$(shell_quote "$CODEX_HOME")"
    fi
    if [[ -n ${CODEX_MODEL:-} ]]; then
        command+=" CODEX_MODEL=$(shell_quote "$CODEX_MODEL")"
    fi
    command+=" $(shell_quote "$BASH") $(shell_quote "$project_dir/start-my-day.sh") --run"
    command+=" >> $(shell_quote "$project_dir/.start-my-day.log") 2>&1"
    [[ $command != *$'\n'* ]] || die 'Cron configuration cannot contain a newline.'
    entry="$minute $hour * * * ${command//%/\\%} # start-my-day"

    error=$(mktemp)
    if ! spool=$(LC_ALL=C crontab -l 2>"$error"); then
        if ! grep -Fxq "no crontab for $(id -un)" "$error"; then
            cat -- "$error" >&2
            rm -f -- "$error"
            die 'Could not read the current user crontab.'
        fi
        spool=''
    fi
    rm -f -- "$error"

    # Put our job before existing cron environment directives.
    updated=$(
        printf '%s\n' "$entry"
        if [[ -n $spool ]]; then
            printf '%s\n' "$spool" | awk '!/ # start-my-day$/'
        fi
    )
    if [[ $updated != "$spool" ]]; then
        printf '%s\n' "$updated" | crontab - || die 'Could not install the cron entry.'
    fi
    printf 'Scheduled "%s" daily at %s (cron host local time).\n' "$title" "$time"
}

send() {
    printf '%s\n' "$1" >&"$rpc_in" || die 'Could not send a request to Codex.'
}

collect() {
    local event_thread event_type turn
    event_thread=$(jq -r '.params.threadId // empty' <<< "$message")
    [[ $event_thread == "$thread_id" ]] || return 0
    event_type=$(jq -r '.method // empty' <<< "$message")
    case "$event_type" in
        item/completed)
            if [[ $(jq -r '.params.item.type' <<< "$message") == agentMessage ]]; then
                turn=$(jq -r '.params.turnId' <<< "$message")
                replies["$turn"]=$(jq -r '.params.item.text' <<< "$message")
            fi
            ;;
        turn/completed)
            turn=$(jq -r '.params.turn.id' <<< "$message")
            completed["$turn"]=$(jq -c '.params.turn' <<< "$message")
            ;;
    esac
}

receive() {
    local kind status
    if ! IFS= read -r -t 120 -u "$rpc_out" message; then
        die 'Codex closed the connection or went 120 seconds without a response.'
    fi
    kind=$(jq -r 'if has("method") and has("id") then "request" elif has("method") then "notification" else "response" end' <<< "$message")
    case "$kind" in
        request)
            send "$(jq -c '{id, error: {code: -32601, message: "Unsupported server request."}}' <<< "$message")"
            ;;
        notification)
            if [[ -n $thread_id ]]; then
                collect
            fi
            ;;
    esac
}

request() {
    local method=$1 params=$2
    request_id=$((request_id + 1))
    send "$(jq -nc --arg method "$method" --argjson id "$request_id" --argjson params "$params" '{id: $id, method: $method, params: $params}')"
    while true; do
        receive
        if jq -e --argjson id "$request_id" '.id == $id and (has("method") | not)' <<< "$message" >/dev/null; then
            if jq -e '.error != null' <<< "$message" >/dev/null; then
                die "$method: $(jq -r '.error.message' <<< "$message")"
            fi
            response=$(jq -c '.result' <<< "$message")
            return
        fi
    done
}

find_thread() {
    local archived=$1 cursor=null
    while true; do
        request thread/list "$(jq -nc --arg cwd "$project_dir" --arg title "$title" \
            --argjson archived "$archived" --argjson cursor "$cursor" \
            '{cwd: $cwd, searchTerm: $title, archived: $archived, cursor: $cursor,
              sortKey: "updated_at", sourceKinds: ["cli", "vscode", "exec", "appServer", "unknown"],
              modelProviders: []}')"
        existing=$(jq -r --arg title "$title" 'first(.data[] | select(.name == $title) | .id) // empty' <<< "$response")
        cursor=$(jq -c '.nextCursor' <<< "$response")
        [[ -z $existing && $cursor != null ]] || return 0
    done
}

run_prompt() {
    local rpc_in rpc_out rpc_pid message response options existing turn_id reply error
    local request_id=0 thread_id='' provider=''
    local -A replies=() completed=()
    local -a args=(app-server --listen stdio://)
    command -v jq >/dev/null || die 'Install jq to run the Bash launcher.'
    command -v flock >/dev/null || die 'Install flock to run the Bash launcher.'
    command -v "${CODEX_BIN:-codex}" >/dev/null || die 'Set CODEX_BIN to the Codex executable.'
    exec 9> .start-my-day.lock
    flock -w 120 9 || die 'Another run is still in progress.'

    if [[ -n ${OPENAI_API_KEY:-} ]]; then
        provider=start_my_day_api
        args+=(
            -c 'model_providers.start_my_day_api.name="OpenAI API"'
            -c 'model_providers.start_my_day_api.base_url="https://api.openai.com/v1"'
            -c 'model_providers.start_my_day_api.env_key="OPENAI_API_KEY"'
            -c 'model_providers.start_my_day_api.wire_api="responses"'
        )
    fi
    coproc CODEX_PROCESS { exec "${CODEX_BIN:-codex}" "${args[@]}" 9>&-; }
    rpc_pid=$CODEX_PROCESS_PID
    trap 'kill "$rpc_pid" 2>/dev/null || true' EXIT
    exec {rpc_in}>&"${CODEX_PROCESS[1]}" {rpc_out}<&"${CODEX_PROCESS[0]}"
    # Close the original input descriptor so closing rpc_in also sends EOF.
    local original_in=${CODEX_PROCESS[1]}
    exec {original_in}>&-

    request initialize '{"clientInfo":{"name":"start_my_day","title":"start my day","version":"1.0.0"}}'
    send '{"method":"initialized"}'
    if [[ -z $provider ]]; then
        request account/read '{}'
        if jq -e '.requiresOpenaiAuth and (.account == null)' <<< "$response" >/dev/null; then
            die 'Sign in with codex login as the user running this job.'
        fi
    fi
    options=$(jq -nc --arg cwd "$project_dir" --arg provider "$provider" --arg model "${CODEX_MODEL:-}" \
        '{cwd: $cwd, approvalPolicy: "never", sandbox: "read-only"}
         + (if $provider == "" then {} else {modelProvider: $provider} end)
         + (if $model == "" then {} else {model: $model} end)')
    find_thread false
    if [[ -z $existing ]]; then
        find_thread true
        if [[ -n $existing ]]; then
            request thread/unarchive "$(jq -nc --arg id "$existing" '{threadId: $id}')"
        fi
    fi
    if [[ -n $existing ]]; then
        request thread/resume "$(jq -c --arg id "$existing" '. + {threadId: $id, excludeTurns: true}' <<< "$options")"
        thread_id=$(jq -r '.thread.id' <<< "$response")
        printf 'Reopened "%s" (%s)\n' "$title" "$thread_id" >&2
    else
        request thread/start "$options"
        thread_id=$(jq -r '.thread.id' <<< "$response")
        request thread/name/set "$(jq -nc --arg id "$thread_id" --arg title "$title" '{threadId: $id, name: $title}')"
        printf 'Created "%s" (%s)\n' "$title" "$thread_id" >&2
    fi

    request turn/start "$(jq -nc --arg id "$thread_id" --arg prompt "$prompt" \
        '{threadId: $id, input: [{type: "text", text: $prompt}]}')"
    turn_id=$(jq -r '.turn.id' <<< "$response")
    while [[ ! -v 'completed[$turn_id]' ]]; do
        receive
    done
    if ! jq -e '.status == "completed"' <<< "${completed[$turn_id]}" >/dev/null; then
        error=$(jq -r '.error.message // ("Codex turn " + .status + ".")' <<< "${completed[$turn_id]}")
        die "$error"
    fi
    reply=${replies[$turn_id]:-}
    [[ -n $reply ]] || die 'Codex completed the turn without a text reply.'
    printf '%s\n' "$reply"
    exec {rpc_in}>&- {rpc_out}<&-
    # Give the server time to flush the thread to disk after EOF.
    local attempts
    for ((attempts=0; attempts<50; attempts++)); do
        kill -0 "$rpc_pid" 2>/dev/null || break
        sleep 0.1
    done
    kill "$rpc_pid" 2>/dev/null || true
    trap - EXIT
}

load_env
case "${1:---install-cron}" in
    --install-cron) install_cron ;;
    --run) run_prompt ;;
    *) die 'Usage: bash start-my-day.sh [--install-cron | --run]' ;;
esac
