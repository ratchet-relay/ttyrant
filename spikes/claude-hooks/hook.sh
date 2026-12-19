#!/bin/bash
# Throwaway spike hook: logs every event, holds permission requests until
# ./decide answers, and hands Claude an OSC 777 to send back to the terminal.
DIR="$(cd "$(dirname "$0")" && pwd)"
STATE="$DIR/state"
mkdir -p "$STATE"
LOG="$STATE/events.log"

input="$(cat)"
event="$(jq -r '.hook_event_name // "unknown"' <<<"$input")"
printf '%s %s %s\n' "$(date +%H:%M:%S)" "$event" "$(jq -c . <<<"$input")" >>"$LOG"

if [ "$event" = "PermissionRequest" ]; then
    rm -f "$STATE/decision"
    jq -c '{tool_name, tool_input}' <<<"$input" >"$STATE/pending"
    waited=0
    limit="${SPIKE_WAIT:-45}"
    while [ ! -f "$STATE/decision" ] && [ "$waited" -lt "$limit" ]; do
        sleep 1
        waited=$((waited + 1))
    done
    rm -f "$STATE/pending"
    if [ ! -f "$STATE/decision" ]; then
        printf '%s   -> no decision after %ss, exiting silently\n' "$(date +%H:%M:%S)" "$waited" >>"$LOG"
        exit 0
    fi
    decision="$(cat "$STATE/decision")"
    rm -f "$STATE/decision"
    printf '%s   -> %s after %ss\n' "$(date +%H:%M:%S)" "$decision" "$waited" >>"$LOG"
    if [ "$decision" = "allow" ]; then
        jq -nc '{hookSpecificOutput: {hookEventName: "PermissionRequest", decision: {behavior: "allow"}}}'
    else
        jq -nc '{hookSpecificOutput: {hookEventName: "PermissionRequest", decision: {behavior: "deny", message: "Denied from the spike", interrupt: false}}}'
    fi
    exit 0
fi

seq="$(printf '\033]777;notify;magic-shell;event=%s\007' "$event")"
jq -nc --arg seq "$seq" '{terminalSequence: $seq}'
