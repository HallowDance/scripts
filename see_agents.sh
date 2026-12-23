#!/bin/bash
# Animated ASCII office showing every coding agent currently running on this
# PC: each one is a little developer at a desk, with its name, project, the
# task it was given and what it is doing right now. In the spirit of sl/cowsay.
#
# Usage: see_agents.sh [-1] [-d delay]
#   -1        draw a single frame and exit (no animation)
#   -d delay  seconds between animation frames (default: 0.25)
#   q / Ctrl-C to quit
#
# Claude Code sessions are read from ~/.claude/sessions/<pid>.json and their
# transcripts in ~/.claude/projects/. Other agent CLIs (codex, aider, gemini,
# opencode, goose) are picked up from the process list with less detail.
# Needs: bash 4+, jq, Linux /proc.

once=0
delay=0.25
while getopts "1d:h" opt; do
    case $opt in
        1) once=1 ;;
        d) delay=$OPTARG ;;
        *) sed -n '2,15p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
    esac
done
command -v jq >/dev/null || { echo "see_agents.sh: needs jq" >&2; exit 1; }

CLAUDE_DIR="${CLAUDE_CONFIG_DIR:-$HOME/.claude}"
CELL_W=44            # width of one desk cell incl. gap
REFRESH_EVERY=12     # re-scan agents every N frames

# ---------------------------------------------------------------- data ----

# One line of text: collapse whitespace.
flat() { tr '\n\t' '  ' | tr -s ' ' | sed 's/^ //'; }

fmt_age() {
    local s=$1
    if ((s >= 86400)); then printf '%dd%02dh' $((s/86400)) $((s%86400/3600))
    elif ((s >= 3600)); then printf '%dh%02dm' $((s/3600)) $((s%3600/60))
    else printf '%dm%02ds' $((s/60)) $((s%60)); fi
}

proc_age() { ps -o etimes= -p "$1" 2>/dev/null | tr -d ' '; }

# Latest real human prompt in a Claude transcript (skips tool results,
# meta messages and <command> wrappers).
transcript_task() {
    tac "$1" 2>/dev/null \
        | awk '/"type":"user"/ && !/"tool_result"/ && !/"isMeta":true/' \
        | head -n 40 \
        | jq -r '.message.content
                 | if type == "string" then . else (map(select(.type == "text").text) | join(" ")) end
                 | gsub("\\s+"; " ") | ltrimstr(" ") | sub("^#+ "; "")
                 | select(length > 0 and (startswith("<") | not))' 2>/dev/null \
        | head -n 1
}

# What the agent did most recently: last tool call (its description if it
# has one) or last bit of assistant text.
transcript_now() {
    tac "$1" 2>/dev/null \
        | awk '/"type":"assistant"/' \
        | head -n 20 \
        | jq -r '.message.content[]?
                 | if .type == "tool_use" then
                       (.input.description // (.name + " " + ((.input.command // .input.file_path // .input.pattern // .input.url // "") | tostring)))
                   elif .type == "text" then .text
                   else empty end
                 | gsub("\\s+"; " ") | ltrimstr(" ") | sub("^#+ "; "")
                 | select(length > 0)' 2>/dev/null \
        | tail -n 1
}

# Fills the parallel arrays A_NAME A_KIND A_STATUS A_PROJ A_AGE A_TASK A_NOW.
scan_agents() {
    A_NAME=() A_KIND=() A_STATUS=() A_PROJ=() A_AGE=() A_TASK=() A_NOW=()
    local f pid info sid cwd name status age tf seen=" "

    for f in "$CLAUDE_DIR"/sessions/*.json; do
        [[ -e $f ]] || continue
        pid=$(basename "$f" .json)
        [[ $pid =~ ^[0-9]+$ && -d /proc/$pid ]] || continue
        grep -qa claude "/proc/$pid/cmdline" 2>/dev/null || continue
        info=$(jq -r '[.sessionId, .cwd, (.name // ""), (.status // "busy")] | @tsv' "$f" 2>/dev/null) || continue
        IFS=$'\t' read -r sid cwd name status <<<"$info"
        tf="$CLAUDE_DIR/projects/${cwd//[^a-zA-Z0-9]/-}/$sid.jsonl"
        [[ -f $tf ]] || tf=$(ls "$CLAUDE_DIR"/projects/*/"$sid".jsonl 2>/dev/null | head -n 1)
        age=$(proc_age "$pid")
        A_NAME+=("${name:-claude-$pid}")
        A_KIND+=("claude")
        A_STATUS+=("$status")
        A_PROJ+=("${cwd/#$HOME/\~}")
        A_AGE+=("$(fmt_age "${age:-0}")")
        A_TASK+=("$( [[ -n $tf ]] && transcript_task "$tf")")
        A_NOW+=("$( [[ -n $tf ]] && transcript_now "$tf")")
        seen+="$pid "
    done

    # Other agent CLIs: only what the process list can tell us.
    local comm args
    while read -r pid comm args; do
        [[ $seen == *" $pid "* ]] && continue
        cwd=$(readlink "/proc/$pid/cwd" 2>/dev/null)
        A_NAME+=("$comm-$pid")
        A_KIND+=("$comm")
        A_STATUS+=("busy")
        A_PROJ+=("${cwd/#$HOME/\~}")
        A_AGE+=("$(fmt_age "$(proc_age "$pid")")")
        A_TASK+=("$(printf '%s' "$args" | flat)")
        A_NOW+=("")
    done < <(ps -eo pid=,comm=,args= | awk '$2 ~ /^(codex|aider|gemini|opencode|goose)$/ { $3=""; print }')
}

# ------------------------------------------------------------- drawing ----

if [[ -t 1 ]] && (( $(tput colors 2>/dev/null || echo 0) >= 8 )); then
    RST=$(tput sgr0) BLD=$(tput bold) DIM=$(tput dim)
    GRN=$(tput setaf 2) YEL=$(tput setaf 3) CYN=$(tput setaf 6) MAG=$(tput setaf 5) WHT=$(tput setaf 7)
fi

CODE_WORDS=(if for fn let ret '{' '}' '=>' '();' '&&' '[]' 'x=1' git make ok 'i++' '//' '#' 'def' 'cd' 'ls' 'jq' 'echo' 'npm' '0x1f' 'nil' 'self')

# A pseudo-random line of "code" for the monitor, stable per (agent, line).
code_line() {
    local seed=$1 out="" w i=0
    local indent=$(( seed % 3 * 2 ))
    printf -v out '%*s' "$indent" ''
    while (( ${#out} < 12 && i < 6 )); do
        w=${CODE_WORDS[(seed * 7 + i * 13) % ${#CODE_WORDS[@]}]}
        out+="$w "
        ((i++))
    done
    printf '%s' "${out:0:12}"
}

fit() { local s=$1 n=$2; ((${#s} > n)) && s="${s:0:n-3}..."; printf '%-*s' "$n" "$s"; }

# Emits the lines of one desk cell (plain text + colours) into CELL[].
draw_cell() {
    local i=$1 t=$2
    local status=${A_STATUS[i]} busy=0 col
    [[ $status != idle ]] && busy=1
    if ((busy)); then col=$GRN; else col=$YEL; fi

    local s1 s2 s3 head arms legs bubble steam1 steam2
    if ((busy)); then
        # scrolling code, blinking cursor on the last line
        s1=$(code_line $((i * 31 + t / 2)))
        s2=$(code_line $((i * 31 + t / 2 + 1)))
        s3=$(code_line $((i * 31 + t / 2 + 2)))
        ((t % 2)) && s3="${s3:0:10}_"
        head="(o_o)"
        case $((t % 4)) in
            0) arms='--/|\  ' ;; 1) arms='_-/|\  ' ;;
            2) arms='--/|\  ' ;; 3) arms='-_/|\  ' ;;
        esac
        bubble=$( ((t / 6 % 3 == 0)) && echo ' tap tap' || echo '        ')
        case $((t % 3)) in 0) steam1=' ) ' steam2='(  ' ;; 1) steam1='(  ' steam2=' ) ' ;; *) steam1='  )' steam2=' ( ' ;; esac
    else
        # screensaver: a dot bouncing around the monitor
        local x=$(( (t + i * 5) % 22 )) y=$(( (t / 2 + i) % 4 ))
        ((x > 11)) && x=$((22 - x))
        ((y > 2)) && y=$((4 - y))
        s1='            ' s2='            ' s3='            '
        local -n row="s$((y + 1))"
        row="${row:0:x}*${row:x+1}"
        head="(-_-)"
        arms='  /|\  '
        case $((t / 3 % 3)) in 0) bubble='  z     ' ;; 1) bubble='   Z    ' ;; *) bubble='    zZ  ' ;; esac
        steam1='   ' steam2='   '
    fi

    # Fixed columns: monitor (19) | developer (12) | coffee (11) = 42 wide.
    local m="${CYN}" p="${col}" d="${DIM}" r="${RST}"
    CELL=(
        "   .--------------.  ${d}${bubble}${r}             "
        "   | ${m}${s1}${r} |   ${p}${head}${r}        ${d}${steam1}${r}    "
        "   | ${m}${s2}${r} |  ${p}${arms}${r}       ${d}${steam2}${r}    "
        "   | ${m}${s3}${r} |    ${p}/ \\${r}         c[_]   "
        "   '------..------'    [_]                "
        " ____[__________]_______|_______________  "
        " |                                     |  "
    )

    local proj=${A_PROJ[i]} task=${A_TASK[i]:-?} now=${A_NOW[i]:--}
    local tag="[${A_STATUS[i]}]"
    local name_w=$((42 - 3 - ${#tag} - ${#A_AGE[i]}))
    ((name_w < 8)) && name_w=8 tag="${tag:0:42 - 3 - 8 - ${#A_AGE[i]}}"
    CELL+=(
        " ${BLD}${col}$(fit "${A_NAME[i]}" "$name_w")${RST} ${col}${tag}${RST} ${DIM}${A_AGE[i]}${RST}"
        " ${MAG}$(fit "$proj" 41)${RST}"
        " ${WHT}task:${RST} $(fit "$task" 35)"
        " ${WHT}now:${RST}  ${DIM}$(fit "$now" 35)${RST}"
    )
}

render() {
    local t=$1 cols n=${#A_NAME[@]} out="" line r c i k busy=0
    local tw
    tw=$(stty size </dev/tty 2>/dev/null | cut -d' ' -f2)
    tw=${tw:-${COLUMNS:-80}}
    cols=$(( tw / CELL_W )); ((cols < 1)) && cols=1

    for ((i = 0; i < n; i++)); do [[ ${A_STATUS[i]} != idle ]] && ((busy++)); done
    out+="${BLD} THE AGENT OFFICE${RST}  ${DIM}$n agent(s), $busy busy, $((n - busy)) idle   $(date +%H:%M:%S)   q to quit${RST}"$'\e[K\n\e[K\n'

    if ((n == 0)); then
        local x=$(( t % (tw > 20 ? tw - 12 : 8) ))
        out+=$'\e[K\n'"   Nobody is at work. The office is empty."$'\e[K\n\e[K\n'
        out+="$(printf '%*s' "$x" '')${YEL}  @@@ ${RST}"$'\e[K\n'
        out+="$(printf '%*s' "$x" '')${YEL} @@@@@${RST}"$'\e[K\n'
        out+="$(printf '%*s' "$x" '')${YEL}  @@@ ${RST}"$'\e[K\n'
        out+="$(printf '%*s' "$tw" '' | tr ' ' '_')"$'\e[K\n'
    fi

    for ((r = 0; r * cols < n; r++)); do
        local -a rows=()
        for ((c = 0; c < cols && r * cols + c < n; c++)); do
            i=$((r * cols + c))
            draw_cell "$i" "$t"
            for k in "${!CELL[@]}"; do rows[k]+="${CELL[k]}  "; done
        done
        for k in "${!rows[@]}"; do out+="${rows[k]}"$'\e[K\n'; done
        out+=$'\e[K\n'
    done
    printf '\e[H%s\e[J' "$out"
}

# ---------------------------------------------------------------- main ----

if ((once)); then
    scan_agents
    render 0 | sed 's/\x1b\[[HJK]//g'
    exit 0
fi

cleanup() { tput cnorm; tput rmcup; stty echo 2>/dev/null; }
trap cleanup EXIT
trap 'exit 0' INT TERM
tput smcup; tput civis; stty -echo 2>/dev/null; clear

t=0
while :; do
    ((t % REFRESH_EVERY == 0)) && scan_agents
    render "$t"
    ((t++))
    if read -rsn1 -t "$delay" key 2>/dev/null; then
        [[ $key == q || $key == Q ]] && break
    fi
done
