#!/bin/bash
# The agent studio: a live, animated picture of every coding agent running on
# this PC. Each agent gets a desk in a little development studio (monitor of
# scrolling code, coffee, a cable from the server rack streaming data to it),
# and a full-width line in the team roster underneath with its project, the
# task it was given, what it is doing right now and how many tokens it has
# used so far. When an agent exits it stays at its desk for a while as
# "finished", so its final token count can be admired. Drawn pipes.sh-style
# with cursor addressing and box-drawing characters; wants a UTF-8 terminal.
#
# Usage: see_agents.sh [-1] [-c] [-d delay] [-k secs]
#   -1        draw a single frame and exit (plain-text roster when piped)
#   -c        print this year's holiday calendar and exit
#   -d delay  seconds between animation frames (default: 0.15)
#   -k secs   keep finished agents in the studio this long (default: 600)
#   q / Ctrl-C to quit
#
# On Bulgarian holidays and through their seasons (Christmas, Baba Marta,
# Holy Week and Easter by the Orthodox calendar, ...) the studio is decorated
# for the day; the list of dates is HOLIDAYS below. SEE_AGENTS_HOLIDAY=<theme>
# or =none forces a theme, SEE_AGENTS_DATE=YYYY-MM-DD pretends it is that day.
#
# Claude Code sessions are read from ~/.claude/sessions/<pid>.json and their
# transcripts in ~/.claude/projects/. Other agent CLIs (codex, aider, gemini,
# opencode, goose) are picked up from the process list with less detail
# (and no token counts). Token counts include Claude's subagents; "cache" is
# prompt cache reads and writes, which is most of what a long session reads.
# Needs: bash 4+, jq, Linux /proc.

once=0 calendar=0
delay=0.15 linger=600
while getopts "1cd:k:h" opt; do
    case $opt in
        1) once=1 ;;
        c) calendar=1 ;;
        d) delay=$OPTARG ;;
        k) linger=$OPTARG ;;
        *) sed -n '2,28p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
    esac
done
command -v jq >/dev/null || { echo "see_agents.sh: needs jq" >&2; exit 1; }
[[ $linger =~ ^[0-9]+$ ]] || { echo "see_agents.sh: -k wants whole seconds" >&2; exit 1; }
[[ -z ${SEE_AGENTS_DATE:-} || $SEE_AGENTS_DATE =~ ^[0-9]{4}-(0[1-9]|1[0-2])-(0[1-9]|[12][0-9]|3[01])$ ]] \
    || { echo "see_agents.sh: SEE_AGENTS_DATE wants YYYY-MM-DD" >&2; exit 1; }

# ${#s} must count characters, not bytes, for the box-drawing art to line up.
[[ ${LC_ALL:-${LC_CTYPE:-$LANG}} == *[Uu][Tt][Ff]* ]] || export LC_ALL=C.UTF-8
shopt -s extglob

CLAUDE_DIR="${CLAUDE_CONFIG_DIR:-$HOME/.claude}"
REFRESH_EVERY=20     # re-scan agents every N frames
# ---------------------------------------------------------------- data ----

# One line of text: collapse whitespace.
flat() { tr '\n\t' '  ' | tr -s ' ' | sed 's/^ //'; }

# fmt_age SECONDS: 1d02h, 3h05m or 4m09s in REPLY.
fmt_age() {
    local s=$1
    if ((s >= 86400)); then printf -v REPLY '%dd%02dh' $((s/86400)) $((s%86400/3600))
    elif ((s >= 3600)); then printf -v REPLY '%dh%02dm' $((s/3600)) $((s%3600/60))
    else printf -v REPLY '%dm%02ds' $((s/60)) $((s%60)); fi
}

# fmt_tok N: a token count as 950, 12.3k, 456k, 7.8M or 1.2G in REPLY.
fmt_tok() {
    local n=$1
    if ((n >= 1000000000)); then printf -v REPLY '%d.%dG' $((n / 1000000000)) $((n % 1000000000 / 100000000))
    elif ((n >= 1000000)); then printf -v REPLY '%d.%dM' $((n / 1000000)) $((n % 1000000 / 100000))
    elif ((n >= 10000)); then printf -v REPLY '%dk' $((n / 1000))
    elif ((n >= 1000)); then printf -v REPLY '%d.%dk' $((n / 1000)) $((n % 1000 / 100))
    else REPLY=$n; fi
}

# tok_total "IN CACHE_WRITE CACHE_READ OUT": all of it, in REPLY.
tok_total() { local a b c d; read -r a b c d <<<"$1"; REPLY=$((a + b + c + d)); }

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

# Token use in a Claude transcript, read incrementally: TK_DONE[file] is how
# many complete lines have been counted, TK_SUM[file] the running
# "IN CACHE_WRITE CACHE_READ OUT LAST_ID". A message is logged once per
# content block, each time with the same usage, so repeats of an id are
# skipped.
declare -A TK_DONE=() TK_SUM=()
tok_file() {
    local f=$1 total done=${TK_DONE[$1]:-0} sum=${TK_SUM[$1]:-0 0 0 0 -}
    total=$(wc -l <"$f" 2>/dev/null) || return
    ((total < done)) && done=0 sum="0 0 0 0 -"   # the file was rewritten
    ((total > done)) || return
    TK_SUM[$f]=$(tail -n +$((done + 1)) "$f" | head -n $((total - done)) \
        | grep -aF '"usage"' \
        | jq -r 'select(.type == "assistant" and .message.usage) | .message
                 | [.id // "-", .usage.input_tokens // 0, .usage.cache_creation_input_tokens // 0,
                    .usage.cache_read_input_tokens // 0, .usage.output_tokens // 0] | @tsv' 2>/dev/null \
        | awk -v s="$sum" 'BEGIN { split(s, a, " "); i = a[1]; c = a[2]; r = a[3]; o = a[4]; last = a[5] }
                           $1 != last { i += $2; c += $3; r += $4; o += $5 }
                           { last = $1 }
                           END { printf "%.0f %.0f %.0f %.0f %s\n", i, c, r, o, last }')
    TK_DONE[$f]=$total
}

# transcript_tokens FILE: "IN CACHE_WRITE CACHE_READ OUT" of a session and its
# subagents, in REPLY.
transcript_tokens() {
    local f a b c d i=0 w=0 r=0 o=0
    for f in "$1" "${1%.jsonl}"/subagents/*.jsonl; do
        [[ -f $f ]] || continue
        tok_file "$f"
        read -r a b c d _ <<<"${TK_SUM[$f]}"
        ((i += a, w += b, r += c, o += d))
    done
    REPLY="$i $w $r $o"
}

# Fills the parallel arrays A_NAME A_KIND A_STATUS A_PROJ A_AGE A_TASK A_NOW
# A_TOK (token counts, empty when unknown) and A_END (when a finished agent
# stopped), via settle_agents.
scan_agents() {
    A_KEY=() A_NAME=() A_KIND=() A_STATUS=() A_PROJ=() A_AGE=() A_TASK=() A_NOW=() A_TOK=() A_TF=()
    local f pid info sid cwd name status age tf seen=" "

    for f in "$CLAUDE_DIR"/sessions/*.json; do
        [[ -e $f ]] || continue
        pid=$(basename "$f" .json)
        [[ $pid =~ ^[0-9]+$ && -d /proc/$pid ]] || continue
        grep -qa claude "/proc/$pid/cmdline" 2>/dev/null || continue
        info=$(jq -r '[.sessionId, .cwd, (.name // ""), (if (.status // "") == "" then "busy" else .status end)] | @tsv' "$f" 2>/dev/null) || continue
        IFS=$'\t' read -r sid cwd name status <<<"$info"
        tf="$CLAUDE_DIR/projects/${cwd//[^a-zA-Z0-9]/-}/$sid.jsonl"
        [[ -f $tf ]] || tf=$(ls "$CLAUDE_DIR"/projects/*/"$sid".jsonl 2>/dev/null | head -n 1)
        age=$(proc_age "$pid")
        A_KEY+=("claude:$pid:$sid")
        A_NAME+=("${name:-claude-$pid}")
        A_KIND+=("claude")
        A_STATUS+=("$status")
        A_PROJ+=("${cwd/#$HOME/\~}")
        fmt_age "${age:-0}"; A_AGE+=("$REPLY")
        A_TASK+=("$( [[ -n $tf ]] && transcript_task "$tf")")
        A_NOW+=("$( [[ -n $tf ]] && transcript_now "$tf")")
        REPLY=""; [[ -n $tf ]] && transcript_tokens "$tf"; A_TOK+=("$REPLY")
        A_TF+=("$tf")
        seen+="$pid "
    done

    # Other agent CLIs: only what the process list can tell us.
    local comm args
    while read -r pid comm args; do
        [[ $seen == *" $pid "* ]] && continue
        cwd=$(readlink "/proc/$pid/cwd" 2>/dev/null)
        A_KEY+=("$comm:$pid")
        A_NAME+=("$comm-$pid")
        A_KIND+=("$comm")
        A_STATUS+=("busy")
        A_PROJ+=("${cwd/#$HOME/\~}")
        age=$(proc_age "$pid"); fmt_age "${age:-0}"; A_AGE+=("$REPLY")
        A_TASK+=("$(printf '%s' "$args" | flat)")
        A_NOW+=("")
        A_TOK+=("")
        A_TF+=("")
    done < <(ps -eo pid=,comm=,args= | awk '$2 ~ /^(codex|aider|gemini|opencode|goose)$/ { $3=""; print }')
    settle_agents
}

# Everyone keeps their desk: ORDER is the agents in order of arrival, REC
# their last scanned details. An agent that is gone stays on as "finished"
# for $linger seconds from GONE_AT, with a last look at its transcript.
declare -A REC=() GONE_AT=()
ORDER=() US=$'\x1f'
settle_agents() {
    local i key now name kind st proj age task doing tok tf keep=()
    local -A cur=()
    printf -v now '%(%s)T' -1
    for ((i = 0; i < ${#A_KEY[@]}; i++)); do
        key=${A_KEY[i]} cur[$key]=1
        REC[$key]=${A_NAME[i]}$US${A_KIND[i]}$US${A_STATUS[i]}$US${A_PROJ[i]}$US${A_AGE[i]}$US${A_TASK[i]}$US${A_NOW[i]}$US${A_TOK[i]}$US${A_TF[i]}
        unset 'GONE_AT[$key]'
        [[ " ${ORDER[*]} " == *" $key "* ]] || ORDER+=("$key")
    done
    A_KEY=() A_NAME=() A_KIND=() A_STATUS=() A_PROJ=() A_AGE=() A_TASK=() A_NOW=() A_TOK=() A_TF=() A_END=()
    for key in "${ORDER[@]}"; do
        IFS=$US read -r name kind st proj age task doing tok tf <<<"${REC[$key]}"
        if [[ -z ${cur[$key]} ]]; then
            if [[ -z ${GONE_AT[$key]} ]]; then
                GONE_AT[$key]=$now
                if [[ $tf ]]; then
                    transcript_tokens "$tf"; tok=$REPLY
                    REPLY=$(transcript_now "$tf"); doing=${REPLY:-$doing}
                    REC[$key]=$name$US$kind$US$st$US$proj$US$age$US$task$US$doing$US$tok$US$tf
                fi
            fi
            if ((now - GONE_AT[$key] >= linger)); then
                unset 'REC[$key]' 'GONE_AT[$key]'
                for i in "$tf" "${tf%.jsonl}"/subagents/*.jsonl; do unset 'TK_DONE[$i]' 'TK_SUM[$i]'; done
                continue
            fi
            st=finished
        fi
        keep+=("$key")
        A_KEY+=("$key") A_NAME+=("$name") A_KIND+=("$kind") A_STATUS+=("$st") A_PROJ+=("$proj")
        A_AGE+=("$age") A_TASK+=("$task") A_NOW+=("$doing") A_TOK+=("$tok") A_TF+=("$tf")
        A_END+=("${GONE_AT[$key]:-}")
    done
    ORDER=("${keep[@]}")
}

# ------------------------------------------------------------- drawing ----
#
# Like pipes.sh, every frame is a batch of "move cursor to (y,x), print this"
# commands appended to OUT and written in one go. Things that move redraw the
# whole strip they live in, so nothing has to be erased.

NCOL=0
[[ -t 1 ]] && NCOL=$(tput colors 2>/dev/null || echo 0)
# fg/bg 256-colour-index 8-colour-fallback
fg() { ((NCOL >= 256)) && printf '\e[38;5;%dm' "$1" || { ((NCOL >= 8)) && printf '\e[3%dm' "$2"; }; }
bg() { ((NCOL >= 256)) && printf '\e[48;5;%dm' "$1" || { ((NCOL >= 8)) && printf '\e[4%dm' "$2"; }; }
if ((NCOL >= 8)); then RST=$'\e[0m' BLD=$'\e[1m' DIM=$'\e[2m' REV=$'\e[7m'; fi

C_TITLE=$BLD$(bg 24 4)$(fg 231 7)
C_PIPE=$(fg 244 7)     C_FRAME=$(fg 252 7)  C_MON=$(fg 250 7)  C_SCREEN=$(bg 235 0)
C_DESK=$(fg 137 3)     C_FLOOR=$(fg 94 3)   C_RACK=$(fg 245 7) C_CAT=$(fg 180 3)
C_STEAM=$DIM$(fg 250 7) C_MUG=$(fg 255 7)   C_CLOCK=$(fg 230 7)
C_PROJ=$(fg 176 5)     C_NOW=$(fg 152 6)
C_BUSY=$(fg 82 2)      C_IDLE=$(fg 221 3)   C_ALERT=$(fg 203 1)
C_DONE=$(fg 81 6)      C_TOK=$(fg 223 3)
LED_ON=$(fg 46 2)      LED_AMB=$(fg 214 3)  LED_OFF=$DIM$(fg 238 7)
AGC=("$(fg 39 4)" "$(fg 205 5)" "$(fg 214 3)" "$(fg 120 2)" "$(fg 141 5)" "$(fg 51 6)" "$(fg 203 1)" "$(fg 227 3)")
CODE_C=("$(fg 75 4)" "$(fg 176 5)" "$(fg 114 2)" "$(fg 180 3)" "$(fg 245 7)")
SYNC_ON=$'\e[?2026h' SYNC_OFF=$'\e[?2026l'   # synchronized output, where supported
# Holiday decorations are painted from art plus a mask of these letters.
declare -A PAL=(
    [w]=$(fg 231 7) [s]=$(fg 250 7) [d]=$(fg 240 7) [e]=$(fg 223 3)
    [r]=$(fg 196 1) [R]=$(fg 124 1) [P]=$(fg 205 5) [p]=$(fg 91 5)
    [y]=$BLD$(fg 226 3) [o]=$(fg 214 3) [b]=$(fg 94 3)
    [g]=$(fg 28 2) [G]=$(fg 46 2) [B]=$(fg 39 4) [n]=$(fg 25 4)
)
C_TREE_BG=$(bg 28 2)
FLAME=("$(fg 226 3)" "$(fg 214 3)" "$(fg 208 1)")
ABC=АБВГДЕЖЗИЙКЛМНОПРСТУФХЦЧШЩЪЬЮЯ

# Screen geometry (rows/columns, 1-based like the cursor).
RACK_X=2             # server rack: columns RACK_X .. RACK_X+5
CABLE_X=$((RACK_X + 2))
CEIL_Y=2             # the cable tray along the ceiling
DESK_X0=10 DESK_Y0=9 DESK_W=24 DESK_H=8

rep() { local n=$1; ((n < 0)) && n=0; printf -v REPLY '%*s' "$n" ''; REPLY=${REPLY// /$2}; }

# fit TEXT N: truncate with an ellipsis and pad to exactly N characters.
fit() {
    local s=$1 n=$2
    ((n < 1)) && { REPLY=""; return; }
    ((${#s} > n)) && s="${s:0:n-1}…"
    rep $((n - ${#s})) ' '
    REPLY=$s$REPLY
}

# clip TEXT SKIP KEEP: drop the first SKIP visible characters of TEXT and keep
# the next KEEP; colour escapes inside TEXT are kept and take no room.
clip() {
    local s=$1 skip=$2 keep=$3 i=0 col=0 c out=""
    while ((i < ${#s})); do
        c=${s:i:1}
        if [[ $c == $'\e' && ${s:i} =~ ^$'\e'\[[0-9\;?]*[a-zA-Z] ]]; then
            out+=$BASH_REMATCH; ((i += ${#BASH_REMATCH})); continue
        fi
        ((col >= skip && col < skip + keep)) && out+=$c
        ((i++, col++))
    done
    REPLY=$out
}

# put Y X COLOUR TEXT: draw TEXT at row Y, column X, clipped to the screen.
put() {
    local y=$1 x=$2 s=$4 max skip=0 v
    ((y < 1 || y > H || x > W)) && return
    ((x < 1)) && skip=$((1 - x)) x=1
    max=$((W - x + 1 - (y == H)))   # never touch the bottom-right cell: it scrolls
    ((max < 1)) && return
    v=$s; [[ $s == *$'\e'* ]] && v=${s//$'\e'\[*([0-9;?])[a-zA-Z]/}
    if ((skip || ${#v} > max)); then
        if [[ $v == "$s" ]]; then s=${s:skip:max}; else clip "$s" "$skip" "$max"; s=$REPLY; fi
    fi
    OUT+=$'\e['"$y;${x}H$3$s$RST"
}

# put on a freshly cleared row.
putrow() { ((${1} <= H)) && OUT+=$'\e['"$1;1H"$'\e[K'; put "$@"; }

# A pool of "code" lines for busy monitors: syntax-coloured bars, 11 wide.
CODE=()
gen_code() {
    local s k n w out
    for ((s = 0; s < 64; s++)); do
        if ((s % 11 == 5)); then CODE+=("           "); continue; fi
        w=$(((s * 5 + s / 3) % 4)); rep "$w" ' '; out=$REPLY; k=0
        while ((w < 11)); do
            n=$((1 + (s * 7 + k * 5) % 5)); ((w + n > 11)) && n=$((11 - w))
            rep "$n" '━'; out+=${CODE_C[(s + k) % ${#CODE_C[@]}]}$REPLY; ((w += n, k++))
            ((w >= 11)) && break
            if (((s + k) % 3 == 0 && w > 5)); then rep $((11 - w)) ' '; out+=$REPLY; w=11
            else out+=' '; ((w++)); fi
        done
        CODE+=("$out")
    done
}
gen_code

# The view out of the window: two rows of sky that drift past (clouds by day,
# twinkling stars by night, in two variants A/B) over a static skyline.
gen_sky() {
    local w=$1 night=$2 x r c
    local -a a=() b=()
    RANDOM=7
    rep "$w" ' '; a=("$REPLY" "$REPLY"); b=("$REPLY" "$REPLY")
    if ((night)); then
        SKY_BG=$(bg 17 4) SKY_FG=$(fg 229 7) TOWN_FG=$(fg 236 0)
        for ((r = 0; r < 2; r++)); do
            for ((x = 0; x < w; x++)); do
                ((RANDOM % 9)) && continue
                c=$(( RANDOM % 4 ))
                a[r]=${a[r]:0:x}${STARS:c:1}${a[r]:x+1}
                ((RANDOM % 3)) && c=$(( (c + 1) % 4 ))
                b[r]=${b[r]:0:x}${STARS:c:1}${b[r]:x+1}
            done
        done
    else
        SKY_BG=$(bg 117 6) SKY_FG=$(fg 231 7) TOWN_FG=$(fg 67 4)
        for ((x = RANDOM % 9; x + 11 < w; x += 14 + RANDOM % 18)); do
            if ((RANDOM % 2)); then c=("  ▂▄▆█▆▄▂  " " ▀▀▀▀▀▀▀▀▀ ")
            else c=(" ▄▆▄ " "▀▀▀▀▀"); fi
            a[0]=${a[0]:0:x}${c[0]}${a[0]:x+${#c[0]}}
            a[1]=${a[1]:0:x}${c[1]}${a[1]:x+${#c[1]}}
        done
        b=("${a[@]}")
    fi
    SKY_A=("${a[0]}${a[0]}" "${a[1]}${a[1]}") SKY_B=("${b[0]}${b[0]}" "${b[1]}${b[1]}")
    TOWN=""
    while ((${#TOWN} < w)); do
        c=$((RANDOM % 9)); rep $((2 + RANDOM % 4)) "${TOWERS:c:1}"; TOWN+=$REPLY
    done
}
STARS='·*+.' TOWERS=' ▂▃▄▅▆▇█▁'

# Work out where everything goes for the current terminal size and team.
layout() {
    local hw n=${#A_NAME[@]} night hour i
    hw=$(stty size </dev/tty 2>/dev/null)
    H=${hw% *} W=${hw#* }
    [[ $H =~ ^[0-9]+$ ]] || H=${LINES:-24}
    [[ $W =~ ^[0-9]+$ ]] || W=${COLUMNS:-80}

    PER_ROW=$(((W - DESK_X0) / DESK_W)); ((PER_ROW < 1)) && PER_ROW=1
    DESK_ROWS=$(((n + PER_ROW - 1) / PER_ROW)); ((DESK_ROWS < 1)) && DESK_ROWS=1
    # On a short terminal keep a few lines for the roster: fewer desks, and
    # the agents without one are still listed there.
    i=$(((H - DESK_Y0 - 2 - (n < 6 ? n : 6)) / DESK_H)); ((i < 1)) && i=1
    ((DESK_ROWS > i)) && DESK_ROWS=$i
    ND=$((n < DESK_ROWS * PER_ROW ? n : DESK_ROWS * PER_ROW))
    LANE_Y=$((DESK_Y0 + DESK_ROWS * DESK_H))
    FLOOR_Y=$((LANE_Y + 1))
    ROSTER_Y=$((FLOOR_Y + 1))
    DX=() DY=()
    for ((i = 0; i < ND; i++)); do
        DX[i]=$((DESK_X0 + i % PER_ROW * DESK_W))
        DY[i]=$((DESK_Y0 + i / PER_ROW * DESK_H))
    done

    # Back wall, right to left: kanban board, clock, then one long window.
    local right=$W
    KAN_X=0 CLK_X=0 WIN_X0=12 WIN_X1=0
    ((W >= 100)) && KAN_X=$((W - 27)) right=$((W - 29))
    ((W >= 64)) && CLK_X=$((right - 9)) right=$((right - 11))
    if ((right - WIN_X0 >= 12)); then
        WIN_X1=$right
        local iw=$((WIN_X1 - WIN_X0 - 1)) top bot x
        rep "$iw" '─'; top=$REPLY bot=$REPLY
        for ((x = 12; x < iw - 3; x += 12)); do
            top=${top:0:x-1}┬${top:x}; bot=${bot:0:x-1}┴${bot:x}
        done
        WIN_TOP="┌$top┐" WIN_BOT="└$bot┘"
    fi

    printf -v hour '%(%H)T' -1
    night=$((10#$hour < 7 || 10#$hour >= 19))
    [[ $W.$night == "$SKY_KEY" ]] || { gen_sky "$W" "$night"; SKY_KEY=$W.$night; }

    # Holiday decorations, re-picked when the date changes. The centrepiece
    # goes in the first free desk slot, or in the gap right of the desks if
    # it is wide enough.
    local ymd
    if [[ ${SEE_AGENTS_DATE:-} ]]; then ymd=${SEE_AGENTS_DATE//-/ }
    else printf -v ymd '%(%Y %m %d)T' -1; fi
    [[ $ymd == "$HOLIDAY_KEY" ]] || { holiday $ymd; HOLIDAY_KEY=$ymd; }
    PROP_X=0
    if ((${#PROP[@]})); then
        if ((n == 0)); then PROP_X=$((DESK_X0 + 42))
        elif ((n < PER_ROW)); then PROP_X=$((DESK_X0 + n * DESK_W + 6))
        else PROP_X=$((DESK_X0 + PER_ROW * DESK_W + 1)); fi
        ((PROP_X + 9 <= W)) || PROP_X=0
    fi
}

# ------------------------------------------------------------ holidays ----
#
# The holiday calendar: first day, last day, theme, greeting. Days are MMDD,
# or E-N / E+N days from Orthodox Easter (see easter_doy); a range may wrap
# round the new year. The first matching line wins, so single days go above
# the seasons they fall in. What the themes look like is in set_theme.
#
#  Christmas season: Ignazhden (20 Dec) opens it, the first guest of the day
#   (polaznik) brings the year's luck; Badni vecher (24 Dec) is an odd
#   number of meatless dishes and the pita with a coin baked in; then the
#   koledari sing for Christmas. New Year is survakane: children tap backs
#   with the survachka, a cornel branch hung with popcorn, dried fruit, red
#   thread and coins. Yordanovden (6 Jan) a cross is thrown into an icy
#   river and men dance a horo in the water after it; Ivanovden follows.
#  Trifon Zarezan (1 Feb, and 14 Feb by the old style): vines are pruned and
#   sprinkled with wine, the "vine king" wears a wreath of vine.
#  Kukeri: men in goat-fur costumes, horned masks and heavy bells chase off
#   evil before Lent; on Sirni zagovezni (7 weeks before Easter) bonfires
#   are jumped and everyone asks forgiveness.
#  Baba Marta (March): red and white martenitsi (Pizho and Penda) are worn
#   until you see the first stork or swallow, then tied to a blossoming tree.
#  3 March, 6 and 22 September: Liberation, Unification and Independence
#   Day; the white-green-red flag.
#  Easter by the Orthodox (Julian) date: Lazarovden girls (lazarki) in flower
#   wreaths sing for health; Tsvetnitsa brings willow branches; through
#   Holy Week candles; on Holy Thursday the eggs are dyed and the first is
#   red; Good Friday people pass under the table holding the shroud; at the
#   midnight of Holy Saturday the candles are lit; at Easter eggs are tapped
#   to "Hristos voskrese!" - "Voistina voskrese!", for the Bright Week.
#  Gergyovden (6 May): St George, the lamb, green wreaths and swings.
#  24 May: the Cyrillic alphabet, flowers for the teachers.
#  Enyovden (24 Jun): herbs are picked at sunrise and woven into a wreath.
#  1 November: the National Awakeners, books and learning.
HOLIDAYS='
1220 1220 xmas      Игнажден: първият гост носи късмет
1224 1224 xmas      Бъдни вечер. Христос се ражда!
1225 1227 xmas      Весела Коледа! Христос се роди!
1231 0102 newyear   Честита Нова година! Сурва, сурва година!
0106 0106 jordan    Честит Йордановден!
0107 0107 jordan    Честит Ивановден!
1201 0105 xmas      Весели празници!
0201 0201 trifon    Честит Трифон Зарезан! Наздраве!
0214 0214 trifon    Трифон Зарезан по стар стил. Наздраве!
0301 0301 marta     Честита Баба Марта!
0303 0303 flag      Честит 3 март! Ден на Освобождението
E-49 E-49 kukeri    Сирни заговезни. Прости ми! Простено да ти е!
E-55 E-50 kukeri    Кукерите гонят злото
E-8  E-8  lazar     Лазаровден. Лазарки пеят за здраве
E-7  E-7  palm      Честита Цветница!
E-6  E-6  holyweek  Велики понеделник. Страстна седмица
E-5  E-5  holyweek  Велики вторник. Страстна седмица
E-4  E-4  holyweek  Велика сряда. Страстна седмица
E-3  E-3  eggs      Велики четвъртък: първото яйце е червено
E-2  E-2  petak     Разпети петък
E-1  E-1  sabota    Велика събота: в полунощ палим свещите
E+0  E+1  easter    Христос воскресе! Воистина воскресе!
0506 0506 lamb      Честит Гергьовден!
E+2  E+6  easter    Светла седмица. Христос воскресе!
0302 0331 marta     Носете мартеничките до първия щъркел
0524 0524 abc       Честит 24 май! Ден на българската азбука
0624 0624 enyo      Честит Еньовден! Днес билките лекуват
0906 0906 flag      Честит 6 септември! Ден на Съединението
0922 0922 flag      Честит 22 септември! Ден на Независимостта
1101 1101 buditeli  Ден на народните будители
'

# doy Y M D: day of the year.
doy() {
    local m=$((10#$2)) d=$((10#$3)) cum=(0 31 59 90 120 151 181 212 243 273 304 334)
    REPLY=$((cum[m - 1] + d + (m > 2 && ($1 % 4 == 0 && $1 % 100 != 0 || $1 % 400 == 0))))
}

# md_of DOY: back to DD.MM in YEAR.
md_of() {
    local d=$1 m=12 cum=(0 31 59 90 120 151 181 212 243 273 304 334) leap
    leap=$((YEAR % 4 == 0 && YEAR % 100 != 0 || YEAR % 400 == 0))
    while ((m > 1 && d <= cum[m - 1] + (m > 2 && leap))); do ((m--)); done
    printf -v REPLY '%02d.%02d' $((d - cum[m - 1] - (m > 2 && leap))) $m
}

# Orthodox Easter of year Y as a day of the (Gregorian) year: Meeus' Julian
# algorithm, plus the 13 days the Julian calendar lags behind (1900-2099).
easter_doy() {
    local y=$1 a b c d e
    a=$((y % 4)) b=$((y % 7)) c=$((y % 19))
    d=$(((19 * c + 15) % 30)) e=$(((2 * a + 4 * b - d + 34) % 7))
    doy "$y" $(((d + e + 114) / 31)) $(((d + e + 114) % 31 + 1))
    ((REPLY += 13))
}

# spec_doy MMDD|E±N: a HOLIDAYS day as a day of YEAR.
spec_doy() {
    if [[ $1 == E* ]]; then REPLY=$((EASTER + ${1#E})); else doy "$YEAR" "${1:0:2}" "${1:2:2}"; fi
}

# holiday Y M D: pick the day's THEME and GREETING and dress the studio.
holiday() {
    local today from to theme greet a
    YEAR=$1; easter_doy "$1"; EASTER=$REPLY
    doy "$1" "$2" "$3"; today=$REPLY
    THEME="" GREETING=""
    while read -r from to theme greet; do
        [[ $from ]] || continue
        spec_doy "$from"; a=$REPLY; spec_doy "$to"
        if ((a <= REPLY ? (today >= a && today <= REPLY) : (today >= a || today <= REPLY))); then
            THEME=$theme GREETING=$greet; break
        fi
    done <<<"$HOLIDAYS"
    case ${SEE_AGENTS_XMAS:-} in 1) SEE_AGENTS_HOLIDAY=xmas ;; 0) SEE_AGENTS_HOLIDAY=none ;; esac
    # forced: the last (most general) greeting of that theme
    if [[ ${SEE_AGENTS_HOLIDAY:-} && $SEE_AGENTS_HOLIDAY != "$THEME" ]]; then
        THEME=$SEE_AGENTS_HOLIDAY GREETING=""
        while read -r from to theme greet; do
            [[ $theme == "$THEME" ]] && GREETING=$greet
        done <<<"$HOLIDAYS"
    fi
    set_theme "$THEME"
}

# For -c: this year's calendar in date order, today's line marked.
print_calendar() {
    local ymd from to theme greet a b mark
    if [[ ${SEE_AGENTS_DATE:-} ]]; then ymd=${SEE_AGENTS_DATE//-/ }
    else printf -v ymd '%(%Y %m %d)T' -1; fi
    holiday $ymd
    md_of "$EASTER"; echo "Orthodox Easter $YEAR: $REPLY"
    while read -r from to theme greet; do
        [[ $from ]] || continue
        spec_doy "$from"; a=$REPLY; spec_doy "$to"; b=$REPLY
        mark=" "; [[ $theme == "$THEME" && $greet == "$GREETING" ]] && mark="*"
        md_of "$a"; from=$REPLY; md_of "$b"
        [[ $from == "$REPLY" ]] && REPLY="      " || REPLY="-$REPLY"
        printf '%03d %s %s%s  %-9s %s\n' "$a" "$mark" "$from" "$REPLY" "$theme" "$greet"
    done <<<"$HOLIDAYS" | sort -n | cut -c5-
}

# cols 256/8 ...: a list of foreground colours into COLS.
cols() { local c; COLS=(); for c; do COLS+=("$(fg "${c%/*}" "${c#*/}")"); done; }

# paint ART MASK T: colour ART by its MASK, one PAL letter per character.
# Animated letters: t twinkles through TW (T: the same on the tree's green),
# f flickers like a flame, L cycles through the alphabet. Counts in K.
paint() {
    local art=$1 mask=$2 t=$3 i c m col prev=- out=""
    for ((i = 0; i < ${#art}; i++)); do
        c=${art:i:1} m=${mask:i:1}
        case $m in
            ' ') col="" ;;
            t) col=$BLD${TW[(K++ + t / 4) % ${#TW[@]}]} ;;
            T) col=$C_TREE_BG$BLD${TW[(K++ + t / 4) % ${#TW[@]}]} ;;
            f) col=$BLD${FLAME[(t / 2 + i) % 3]} ;;
            L) c=${ABC:(K++ * 11 + t / 8) % ${#ABC}:1} col=${PAL[R]} ;;
            *) col=${PAL[$m]} ;;
        esac
        [[ $col == "$prev" ]] || { out+=$RST$col; prev=$col; }
        out+=$c
    done
    REPLY=$out
}

# set_theme NAME: how the studio is dressed for a holiday.
#   C_BAR     title bar colour
#   PROP      the centrepiece, 6 rows of 9 (12 rows: two frames that
#             alternate), coloured by PROP_MASK; TW are its twinkle colours
#   GAR       colours of the string of lights over the window, GAR_CH the
#             characters on it
#   WX        what goes past the window: fall, rise, birds or fireworks, in
#             WX_CH and WX_COL
#   hat       worn by the developers (4 wide), coloured by hmask
#   MUG       on the desk, in MUG_C
set_theme() {
    local hat="" hmask=""
    C_BAR=$C_TITLE TW=() GAR=() GAR_CH="•" WX="" WX_CH="*·" WX_COL=() PROP=() PROP_MASK=()
    HAT_S="" MUG="[_]" MUG_C=$C_MUG
    case $1 in
    xmas)
        C_BAR=$BLD$(bg 124 1)$(fg 231 7)
        cols 196/1 226/3 39/4 201/5 46/2; TW=("${COLS[@]}") GAR=("${COLS[@]}")
        WX=fall; cols 231/7; WX_COL=("${COLS[@]}")
        hat="▄█▄●" hmask="rrrw"
        PROP=("    *    " "   ▟█▙   " "  ▟█●█▙  " " ▟●███●▙ " "▟██●█●██▙" " ▆▆ █ ▆▆ ")
        PROP_MASK=("    y    " "   ggg   " "  ggTgg  " " gTgggTg " "gggTgTggg" " rr b BB ")
        ;;
    newyear)
        C_BAR=$BLD$(bg 54 5)$(fg 226 3)
        cols 231/7 196/1 226/3 214/3; TW=("${COLS[@]}")
        cols 196/1 226/3 39/4 201/5 46/2; GAR=("${COLS[@]}")
        WX=fireworks; WX_COL=("${COLS[@]}")
        hat="▄█▄●" hmask="rrrw"
        PROP=(" ╭──┬──╮ " " │●╭┴╮●│ " " ╰─┤●├─╯ " "  ●╰┬╯●  " "    │    " "    ┃    ")
        PROP_MASK=(" bbbbbbb " " btbbbtb " " bbbtbbb " "  tbbbt  " "    b    " "    r    ")
        ;;
    jordan)
        C_BAR=$BLD$(bg 31 6)$(fg 231 7)
        cols 39/4 45/6 231/7 27/4 117/6; TW=("${COLS[@]}")
        cols 231/7 39/4; GAR=("${COLS[@]}")
        WX=fall; cols 231/7; WX_COL=("${COLS[@]}")
        PROP=("    █    " "  ▀▀█▀▀  " "    █    " "   ✿█    " "≈~≈~█~≈~≈" "~≈~≈~≈~≈~")
        PROP_MASK=("    y    " "  yyyyy  " "    y    " "   Gy    " "ttttytttt" "ttttttttt")
        ;;
    trifon)
        C_BAR=$BLD$(bg 89 5)$(fg 231 7)
        cols 91/5 127/5 54/5 135/5 99/5; TW=("${COLS[@]}")
        cols 91/5 28/2 127/5 28/2; GAR=("${COLS[@]}") GAR_CH="●"
        WX=fall; cols 231/7; WX_COL=("${COLS[@]}")
        hat="~●~ " hmask="GpG "
        MUG="\\_/" MUG_C=$(fg 125 1)
        PROP=(" ~╮   ╭~ " "  ●●●●●  " "   ●●●   " "    ●    " " ▐█████▌ " " ▝▀▀▀▀▀▘ ")
        PROP_MASK=(" gg   gg " "  ttttt  " "   ttt   " "    t    " " bbbbbbb " " bbbbbbb ")
        ;;
    kukeri)
        C_BAR=$BLD$(bg 52 1)$(fg 226 3)
        cols 226/3 250/7 214/3; TW=("${COLS[@]}")
        cols 196/1 226/3 46/2 39/4 201/5; GAR=("${COLS[@]}") GAR_CH="▾"
        WX=rise WX_CH="·'"; cols 214/3 202/1 226/3; WX_COL=("${COLS[@]}")
        hat="╲▄╱ " hmask="brb "
        PROP=(" ╲╲   ╱╱ " "  ▐▀▀▀▌  " "  ▐●▄●▌  " " ▓▓▓▓▓▓▓ " " ▓●▓●▓●▓ " "  ▓▓ ▓▓  ")
        PROP_MASK=(" bb   bb " "  rrrrr  " "  rywyr  " " ddddddd " " dtdtdtd " "  dd dd  ")
        ;;
    marta)
        C_BAR=$BLD$(bg 160 1)$(fg 231 7)
        cols 231/7 196/1; GAR=("${COLS[@]}") GAR_CH="◆"
        WX=birds; cols 255/7; WX_COL=("${COLS[@]}")
        hat=" ◖◗ " hmask=" wr "
        PROP=("╲╱╲╱╲╱╲╱╲" " │     │ " " ●     ● " "▝█▘   ▝█▘" " █     █ " "▕ ▏   ▟█▙")
        PROP_MASK=("wrwrwrwrw" " w     r " " w     r " "www   rrr" " w     r " "w w   rrr")
        ;;
    flag)
        C_BAR=$BLD$(bg 28 2)$(fg 231 7)
        cols 231/7 46/2 196/1; GAR=("${COLS[@]}") GAR_CH="■"
        WX=fireworks; WX_COL=("${COLS[@]}")
        PROP=("●        " "│███████ " "│███████ " "│███████ " "│        " "┻        "
              "●        " "│██████▀ " "│██████▀ " "│██████▀ " "│        " "┻        ")
        PROP_MASK=("y        " "swwwwwww " "sggggggg " "srrrrrrr " "s        " "s        ")
        ;;
    lazar|palm)
        C_BAR=$BLD$(bg 64 2)$(fg 231 7)
        cols 28/2 250/7; GAR=("${COLS[@]}") GAR_CH="°"
        WX=fall; cols 218/5 231/7; WX_COL=("${COLS[@]}")
        PROP=(" °╲ │ ╱° " "  °╲│╱°  " "   ╲│╱   " "  ▐▀▀▀▌  " "  ▐███▌  " "   ▀▀▀   ")
        PROP_MASK=(" sb b bs " "  sbbbs  " "   bbb   " "  BBBBB  " "  BBBBB  " "   BBB   ")
        if [[ $1 == lazar ]]; then
            C_BAR=$BLD$(bg 168 5)$(fg 231 7)
            cols 205/5 226/3 231/7 213/5; TW=("${COLS[@]}") GAR=("${COLS[@]}") GAR_CH="✿"
            hat="✿✿✿ " hmask="PyP "
            PROP[0]=" ✿╲ │ ╱✿ " PROP[1]="  ✿╲│╱✿  "
            PROP_MASK[0]=" tb b bt " PROP_MASK[1]="  tbbbt  "
        fi
        ;;
    holyweek|sabota)
        C_BAR=$BLD$(bg 53 5)$(fg 231 7)
        PROP=("    ♦    " "   ▐█▌   " "   ▐█▌   " "   ▐█▌   " "   ▐█▌   " "  ▀▀▀▀▀  ")
        PROP_MASK=("    f    " "   eee   " "   eee   " "   eee   " "   eee   " "  yyyyy  ")
        if [[ $1 == sabota ]]; then
            C_BAR=$BLD$(bg 17 4)$(fg 226 3)
            GAR=("${FLAME[@]}") GAR_CH="♦"
        fi
        ;;
    eggs)
        C_BAR=$BLD$(bg 130 3)$(fg 231 7)
        cols 196/1 226/3 39/4 46/2 201/5 208/3; TW=("${COLS[@]}")
        PROP=("         " "         " " ●       " "  ●●●●●  " "▐▄▄▄▄▄▄▄▌" " ▝▀▀▀▀▀▘ ")
        PROP_MASK=("         " "         " " r       " "  ttttt  " "sssssssss" " sssssss ")
        ;;
    petak)
        C_BAR=$(bg 236 0)$(fg 250 7)
        PROP=(" ♦     ♦ " " ┃     ┃ " "▄▄▄▄▄▄▄▄▄" "█▓▓▓†▓▓▓█" "▌       ▐" "▌       ▐")
        PROP_MASK=(" f     f " " e     e " "RRRRRRRRR" "RRRRyRRRR" "b       b" "b       b")
        ;;
    easter)
        C_BAR=$BLD$(bg 136 3)$(fg 231 7)
        cols 196/1 226/3 39/4 46/2 201/5 208/3; TW=("${COLS[@]}") GAR=("${COLS[@]}") GAR_CH="●"
        WX=birds; cols 255/7; WX_COL=("${COLS[@]}")
        PROP=("  ╭───╮  " "  │   │  " " ●●●●●●● " "▐▓▓▓▓▓▓▓▌" " ▀▓▓▓▓▓▀ " "         ")
        PROP_MASK=("  bbbbb  " "  b   b  " " rtttttt " "bbbbbbbbb" " bbbbbbb " "         ")
        ;;
    lamb)
        C_BAR=$BLD$(bg 34 2)$(fg 231 7)
        cols 28/2 34/2 70/2; GAR=("${COLS[@]}") GAR_CH="♣"
        WX=fall; cols 218/5 231/7; WX_COL=("${COLS[@]}")
        hat="✿✿✿ " hmask="PyP "
        PROP=("         " "   ▄▄▄▄▄ " "▗▆▙█████▌" "  ▝█████▘" "   ▌▌ ▌▌ " "         ")
        PROP_MASK=("         " "   wwwww " "dddwwwwww" "  wwwwwww" "   dd dd " "         ")
        ;;
    abc)
        C_BAR=$BLD$(bg 24 4)$(fg 231 7)
        cols 231/7 39/4 226/3; GAR=("${COLS[@]}") GAR_CH=$ABC
        WX=fall; cols 218/5 231/7 226/3; WX_COL=("${COLS[@]}")
        PROP=("         " "╭───┬───╮" "│ A │ A │" "│ A │ A │" "╰───┴───╯" "         ")
        PROP_MASK=("         " "wwwwwwwww" "w L w L w" "w L w L w" "wwwwwwwww" "         ")
        ;;
    enyo)
        C_BAR=$BLD$(bg 100 3)$(fg 231 7)
        cols 226/3 231/7 213/5 141/5 208/3; TW=("${COLS[@]}")
        cols 28/2 226/3; GAR=("${COLS[@]}") GAR_CH="✿"
        WX=rise WX_CH="·"; cols 190/3 226/3; WX_COL=("${COLS[@]}")
        hat="✿✿✿ " hmask="GyG "
        PROP=("    │    " "  ╭✿─✿╮  " " ✿     ✿ " " │     │ " " ✿     ✿ " "  ╰✿─✿╯  ")
        PROP_MASK=("    b    " "  gtgtg  " " t     t " " g     g " " t     t " "  gtgtg  ")
        ;;
    buditeli)
        C_BAR=$BLD$(bg 94 3)$(fg 231 7)
        WX=fall; cols 208/3 130/3 166/1; WX_COL=("${COLS[@]}")
        PROP=("  ♦      " "  █      " "▐▀▀▀▀▀▀▌ " " ▐▀▀▀▀▀▀▌" "▐▀▀▀▀▀▀▌ " "         ")
        PROP_MASK=("  f      " "  e      " "RRRRRRRR " " nnnnnnnn" "gggggggg " "         ")
        ;;
    *)
        THEME="" GREETING="" ;;
    esac
    ((${#GAR[@]})) || GAR_CH=""
    [[ $hat ]] && { paint "$hat" "$hmask" 0; HAT_S=$REPLY; }
}

# The holiday centrepiece, 9 wide and 6 tall, standing on the first row of
# desks.
draw_prop() {
    local t=$1 r f=0
    ((PROP_X)) || return
    ((${#PROP[@]} > 6 && t / 4 % 2)) && f=6
    K=0
    for ((r = 0; r < 6; r++)); do
        paint "${PROP[f + r]}" "${PROP_MASK[r]}" "$t"
        put $((DESK_Y0 + 1 + r)) "$PROP_X" "" "$REPLY"
    done
}

# What goes past the window on a holiday, and the lights strung along its
# frame.
draw_weather() {
    local t=$1 x y iw=$((WIN_X1 - WIN_X0 - 1)) k=0 b p cyc c
    case $WX in
    fall|rise)
        for ((x = 1; x < iw; x += 3)); do
            y=$(( (t / 3 + x * 7 % 11) % 5 ))
            ((y < 3)) || continue
            [[ $WX == rise ]] && y=$((2 - y))
            put $((4 + y)) $((WIN_X0 + x + (t / 6 + x) % 2)) "$SKY_BG${WX_COL[x / 3 % ${#WX_COL[@]}]}" "${WX_CH:x % ${#WX_CH}:1}"
        done ;;
    birds)
        # two flocks of storks in a V, flapping
        for b in 0 1; do
            x=$((WIN_X0 + (t / 2 + b * (iw + 8) / 2) % (iw + 8) - 4))
            if ((t / 2 % 2)); then c=v; else c=-; fi
            for p in 0 1 2; do
                y=$((5 + (p == 1) - (p == 2))) k=$((x - 2 * (p > 0)))
                ((k > WIN_X0 && k < WIN_X1)) && put $y $k "$SKY_BG${WX_COL[0]}" "$c"
            done
        done ;;
    fireworks)
        for b in 0 1; do
            p=$(((t / 2 + b * 5) % 10)) cyc=$(((t / 2 + b * 5) / 10))
            x=$((WIN_X0 + 4 + (cyc * 17 + b * 29) % (iw - 7)))
            c="$SKY_BG$BLD${WX_COL[(cyc + b) % ${#WX_COL[@]}]}"
            case $p in
                0) put 6 $x "$c" "'" ;;
                1) put 5 $x "$c" "'" ;;
                2) put 4 $x "$c" "*" ;;
                3) put 4 $((x - 1)) "$c" "\\|/"; put 5 $((x - 1)) "$c" "/|\\" ;;
                4) put 4 $((x - 2)) "$c" "* · *"; put 5 $((x - 2)) "$c" "· * ·"; put 6 $x "$c" "·" ;;
                5) put 4 $((x - 2)) "$c" "·   ·"; put 6 $((x - 2)) "$c" "·   ·" ;;
            esac
        done ;;
    esac
    [[ $GAR_CH ]] || return
    k=0
    for ((x = WIN_X0 + 2; x < WIN_X1 - 1; x += 3)); do
        put 3 $x "$BLD${GAR[(k + t / 4) % ${#GAR[@]}]}" "${GAR_CH:k % ${#GAR_CH}:1}"
        ((k++))
    done
}

status_colour() {
    case $1 in busy) REPLY=$C_BUSY ;; idle) REPLY=$C_IDLE ;; finished) REPLY=$C_DONE ;; *) REPLY=$C_ALERT ;; esac
}

draw_title() {
    local n=${#A_NAME[@]} busy=0 idle=0 done=0 tok=0 i now right
    for ((i = 0; i < n; i++)); do
        case ${A_STATUS[i]} in idle) ((idle++)) ;; finished) ((done++)) ;; *) ((busy++)) ;; esac
        [[ ${A_TOK[i]} ]] && { tok_total "${A_TOK[i]}"; ((tok += REPLY)); }
    done
    printf -v now '%(%H:%M:%S)T' -1
    right="$now   q quit "
    ((done)) && done=" · $done finished" || done=""
    ((tok)) && { fmt_tok "$tok"; tok=" · $REPLY tokens"; } || tok=""
    fit "▚ THE AGENT STUDIO   $n agent(s) · $busy busy · $idle idle$done$tok${GREETING:+   * $GREETING *}" $((W - ${#right} - 3))
    put 1 1 "$C_BAR" " $REPLY  $right"
}

draw_window() {
    local t=$1 y o iw x sky
    if ((WIN_X1)); then
        iw=$((WIN_X1 - WIN_X0 - 1))
        o=$(( (W - t / 5 % W) % W ))
        put 3 $WIN_X0 "$C_FRAME" "$WIN_TOP"
        for y in 0 1; do
            if ((t / 4 % 2)); then sky=${SKY_B[y]}; else sky=${SKY_A[y]}; fi
            put $((4 + y)) $((WIN_X0 + 1)) "$SKY_BG$SKY_FG" "${sky:o:iw}"
        done
        put 6 $((WIN_X0 + 1)) "$SKY_BG$TOWN_FG" "${TOWN:0:iw}"
        [[ $THEME ]] && draw_weather "$t"
        put 7 $WIN_X0 "$C_FRAME" "$WIN_BOT"
        for ((x = 12; x < iw - 3; x += 12)); do
            for y in 4 5 6; do put $y $((WIN_X0 + x)) "$C_FRAME" "│"; done
        done
        for y in 4 5 6; do put $y $WIN_X0 "$C_FRAME" "│"; put $y "$WIN_X1" "$C_FRAME" "│"; done
    fi
}

# Clock and kanban board hang on the wall in front of the cables.
draw_board() {
    local t=$1 y
    if ((CLK_X)); then
        local hm sep=":"; ((t / 4 % 2)) && sep=" "
        printf -v hm '%(%H)T%s%(%M)T' -1 "$sep" -1
        put 3 $CLK_X "$C_FRAME" "╭───────╮"
        put 4 $CLK_X "$C_FRAME" "│ $BLD$C_CLOCK$hm$RST$C_FRAME │"
        put 5 $CLK_X "$C_FRAME" "╰───────╯"
    fi
    if ((KAN_X)); then
        local i col slot lbl doing=0 idle=0
        put 3 $KAN_X "$C_FRAME" "┌─ DOING ────┬─ IDLE ─────┐"
        for y in 4 5 6; do put $y $KAN_X "$C_FRAME" "│            │            │"; done
        put 7 $KAN_X "$C_FRAME" "└────────────┴────────────┘"
        for ((i = 0; i < ${#A_NAME[@]}; i++)); do
            case ${A_STATUS[i]} in
                finished) continue ;;
                idle) col=1 slot=$((idle++)) ;;
                *) col=0 slot=$((doing++)) ;;
            esac
            ((slot < 9)) || continue
            printf -v lbl '%2d ' $((i + 1))
            put $((4 + slot / 3)) $((KAN_X + 2 + col * 13 + slot % 3 * 4)) "${AGC[i % 8]}$REV" "$lbl"
        done
    fi
}

draw_rack() {
    local t=$1 y k leds busy=0 i
    for ((i = 0; i < ${#A_NAME[@]}; i++)); do [[ ${A_STATUS[i]} == busy ]] && busy=1; done
    put 3 $RACK_X "$C_RACK" "┌─┴──┐"
    for ((y = 4; y < LANE_Y; y++)); do
        if (((y - 4) % 3 == 2)); then put $y $RACK_X "$C_RACK" "├────┤"; continue; fi
        leds=""
        for k in 0 1 2 3; do
            case $((busy ? RANDOM % 6 : (k == 0 ? 0 : 5))) in
                0|1) leds+="$LED_ON▪" ;; 2) leds+="$LED_AMB▪" ;; *) leds+="$LED_OFF▪" ;;
            esac
        done
        put $y $RACK_X "$C_RACK" "│$leds$RST$C_RACK│"
    done
    put $LANE_Y $RACK_X "$C_RACK" "└┬──┬┘"
}

# Cables: along the ceiling from the rack, then down beside each desk into
# the side of its monitor.
draw_network() {
    local n=$ND i y xmax
    ((n)) || return
    xmax=${DX[(n < PER_ROW ? n : PER_ROW) - 1]}
    rep $((xmax - CABLE_X - 1)) '─'
    put $CEIL_Y $CABLE_X "$C_PIPE" "┌$REPLY┐"
    for ((i = 0; i < n - 1 && i < PER_ROW - 1; i++)); do put $CEIL_Y "${DX[i]}" "$C_PIPE" "┬"; done
    for ((i = 0; i < n; i++)); do
        for ((y = CEIL_Y + 1; y < DY[i] + 2; y++)); do put $y "${DX[i]}" "$C_PIPE" "│"; done
        if ((i + PER_ROW < n)); then y='├─'; else y='└─'; fi
        put $((DY[i] + 2)) "${DX[i]}" "$C_PIPE" "$y"
    done
}

# Data packets riding the cable to every busy agent.
draw_packets() {
    local t=$1 n=$ND i p y x l1 l2 len gap=9
    for ((i = 0; i < n; i++)); do
        [[ ${A_STATUS[i]} == busy ]] || continue
        l1=$((DX[i] - CABLE_X)) l2=$((DY[i] + 2 - CEIL_Y + 1)); len=$((l1 + l2 + 1))
        for ((p = (t + i * 3) % gap; p < len; p += gap)); do
            if ((p < l1)); then y=$CEIL_Y x=$((CABLE_X + p))
            elif ((p < l1 + l2)); then y=$((CEIL_Y + p - l1)) x=${DX[i]}
            else y=$((DY[i] + 2)) x=$((DX[i] + 1)); fi
            # hidden behind the clock or the board
            ((CLK_X && y >= 3 && y <= 5 && x >= CLK_X && x < CLK_X + 9)) && continue
            ((KAN_X && y >= 3 && y <= 7 && x >= KAN_X && x < KAN_X + 27)) && continue
            put $y $x "$BLD${AGC[i % 8]}" "●"
        done
    done
}

# bubble Y X COLOUR TEXT: the 4-wide thought bubble above a developer. On a
# holiday a hat may take that spot, so it moves right and shrinks to 3.
bubble() {
    local s=$4
    if [[ $HAT_S ]]; then
        if [[ ${s: -1} == ' ' ]]; then s=${s:0:3}; else s=${s: -3}; fi
        put "$1" $(($2 + 21)) "$3" "$s"
    else
        put "$1" $(($2 + 17)) "$3" "$s"
    fi
}

# One workstation, DESK_W x DESK_H, origin (y,x) at its top-left; column x
# itself is left free for the cable coming down from the ceiling:
#
#   │ ┌───────────┐  ..          monitor, developer, thought bubble
#   │ │━━ ━━ ━━   │ (o_o)
#   └─┤ ━━━━ ━━━━ │─/|\          cable plugs into the monitor
#     │  ━ ▌      │  / \ ~
#     └────┬┬─────┘ ╤═╤ [_]      stool, coffee
#    ▀▀▀▀▀▀▀▀▀▀▀▀▀▀▀▀▀▀▀▀▀▀      desk
#     ┃    12.3M tok     ┃      tokens used so far
#     2  name
draw_desk() {
    local i=$1 t=$2 x=${DX[i]} y=${DY[i]} st=${A_STATUS[i]} sc k rv bx by
    status_colour "$st"; sc=$REPLY

    put $y $((x + 2)) "$C_MON" "┌───────────┐"
    put $((y + 1)) $((x + 2)) "$C_MON" "│"; put $((y + 1)) $((x + 14)) "$C_MON" "│"
    put $((y + 2)) $((x + 2)) "$C_MON" "┤"; put $((y + 2)) $((x + 14)) "$C_MON" "│"
    put $((y + 3)) $((x + 2)) "$C_MON" "│"; put $((y + 3)) $((x + 14)) "$C_MON" "│"
    put $((y + 4)) $((x + 2)) "$C_MON" "└────┬┬─────┘"
    put $((y + 4)) $((x + 16)) "$C_DESK" "╤═╤"
    put $((y + 4)) $((x + 20)) "$MUG_C" "$MUG"
    rep 22 '▀'; put $((y + 5)) $((x + 1)) "$C_DESK" "$REPLY"
    put $((y + 6)) $((x + 2)) "$C_DESK" "┃"; put $((y + 6)) $((x + 21)) "$C_DESK" "┃"
    printf -v k '%2d ' $((i + 1)); put $((y + 7)) $((x + 1)) "${AGC[i % 8]}$REV" "$k"
    fit "${A_NAME[i]}" 18; put $((y + 7)) $((x + 5)) "$BLD$sc" "$REPLY"
    if [[ ${A_TOK[i]} ]]; then
        tok_total "${A_TOK[i]}"; fmt_tok "$REPLY"; k="$REPLY tok"
        printf -v k '%*s%s' $(((18 - ${#k}) / 2)) '' "$k"; fit "$k" 18
        put $((y + 6)) $((x + 3)) "$C_TOK" "$REPLY"
    fi

    case $st in
    busy)
        k=$((t / 3 + i * 13))
        put $((y + 1)) $((x + 3)) "$C_SCREEN" "${CODE[k % 64]}"
        put $((y + 2)) $((x + 3)) "$C_SCREEN" "${CODE[(k + 1) % 64]}"
        put $((y + 3)) $((x + 3)) "$C_SCREEN" "${CODE[(k + 2) % 64]}"
        rv=$(((t % 3 + 1) * 4))
        if ((rv < 11)); then rep $((10 - rv)) ' '; put $((y + 3)) $((x + 3 + rv)) "$C_SCREEN$C_BUSY" "▌$REPLY"; fi
        case $((t / 2 % 4)) in 0) k='    ' ;; 1) k='.   ' ;; 2) k='..  ' ;; *) k='... ' ;; esac
        bubble $y $x "$DIM" "$k"
        put $((y + 1)) $((x + 16)) "$sc" "(o_o)"
        if ((t % 2)); then k='─/|\'; else k=' _|\'; fi
        put $((y + 2)) $((x + 15)) "$sc" "$k"
        if ((t / 2 % 2)); then k='~ '; else k=' ~'; fi
        put $((y + 3)) $((x + 21)) "$C_STEAM" "$k"
        ;;
    idle)
        bx=$(((t / 2 + i * 5) % 20)) by=$(((t / 4 + i) % 4))
        ((bx > 10)) && bx=$((20 - bx)); ((by > 2)) && by=$((4 - by))
        for k in 1 2 3; do put $((y + k)) $((x + 3)) "$C_SCREEN" "           "; done
        put $((y + 1 + by)) $((x + 3 + bx)) "$C_SCREEN${AGC[i % 8]}" "●"
        case $((t / 4 % 3)) in 0) k='z   ' ;; 1) k=' Z  ' ;; *) k='  zZ' ;; esac
        bubble $y $x "$DIM$C_IDLE" "$k"
        put $((y + 1)) $((x + 16)) "$sc" "(-_-)"
        put $((y + 2)) $((x + 15)) "$sc" " /|\\"
        put $((y + 3)) $((x + 21)) "" "  "
        ;;
    finished)
        # done and gone: the caption on the screen, a little song, arms up
        put $((y + 1)) $((x + 3)) "$C_SCREEN" "           "
        put $((y + 2)) $((x + 3)) "$C_SCREEN$BLD$C_DONE" " FINISHED  "
        fit "✓ ${A_AGE[i]}" 9; put $((y + 3)) $((x + 3)) "$C_SCREEN$C_DONE" " $REPLY "
        case $((t / 3 % 3)) in 0) k='♪   ' ;; 1) k=' ♫  ' ;; *) k='  ♪ ' ;; esac
        bubble $y $x "$C_DONE" "$k"
        put $((y + 1)) $((x + 16)) "$sc" "(^_^)"
        if ((t / 4 % 2)); then k=' \|/'; else k=' /|\'; fi
        put $((y + 2)) $((x + 15)) "$sc" "$k"
        put $((y + 3)) $((x + 21)) "" "  "
        ;;
    *)
        # anything else (waiting on a human?): flash the status on screen
        k=${st^^}; ((${#k} > 11)) && k=${k:0:11}
        printf -v k '%*s%s' $(((11 - ${#k}) / 2)) '' "$k"; fit "$k" 11; k=$REPLY
        put $((y + 1)) $((x + 3)) "$C_SCREEN" "           "
        put $((y + 3)) $((x + 3)) "$C_SCREEN" "           "
        if ((t / 3 % 2)); then
            put $((y + 2)) $((x + 3)) "$C_SCREEN$BLD$C_ALERT" "$k"; bubble $y $x "$BLD$C_ALERT" "?!  "
        else
            put $((y + 2)) $((x + 3)) "$C_SCREEN$C_ALERT" "$k"; bubble $y $x "" "    "
        fi
        put $((y + 1)) $((x + 16)) "$sc" "(O_O)"
        put $((y + 2)) $((x + 15)) "$sc" " \\|/"
        put $((y + 3)) $((x + 21)) "" "  "
        ;;
    esac
    put $((y + 3)) $((x + 17)) "$sc" "/ \\"
    [[ $HAT_S ]] && put $y $((x + 17)) "" "$HAT_S"
}

# The floor, and the studio cat pacing up and down it.
draw_floor() {
    local t=$1 span=$((W - 20)) p cx
    ((span < 4)) && span=4
    p=$((t / 2 % (2 * span)))
    rep $((W - RACK_X - 7)) ' '; put $LANE_Y $((RACK_X + 7)) "" "$REPLY"
    if ((p < span)); then put $LANE_Y $((10 + p)) "$C_CAT" "~(=^.^)"
    else put $LANE_Y $((10 + 2 * span - p)) "$C_CAT" "(^.^=)~"; fi
    rep "$W" '▀'; put $FLOOR_Y 1 "$C_FLOOR" "$REPLY"
}

# Full-width roster: who is who, and what they are up to. Three lines per
# agent if they all fit, otherwise one line each with just the latest action.
draw_roster() {
    local n=${#A_NAME[@]} i y=$ROSTER_Y room per=3 shown st sc num age line rest mark tok o now
    room=$((H - ROSTER_Y + 1))
    ((room < 3 * n)) && per=1
    shown=$((room / per)); ((shown > n)) && shown=$n
    ((shown < n && shown > 0)) && ((shown--))  # leave a line for "+N more"
    printf -v now '%(%s)T' -1
    for ((i = 0; i < shown; i++)); do
        st=${A_STATUS[i]} age=${A_AGE[i]} mark="●" tok=""
        status_colour "$st"; sc=$REPLY
        if [[ $st == finished ]]; then fmt_age $((now - A_END[i])); st="finished $REPLY ago" mark="✓" age="ran $age"; fi
        if [[ ${A_TOK[i]} ]]; then
            tok_total "${A_TOK[i]}"; fmt_tok "$REPLY"; tok="$REPLY tok"
            ((per > 1)) && { read -r _ _ _ o <<<"${A_TOK[i]}"; fmt_tok "$o"; tok+=" ($REPLY out)"; }
        fi
        printf -v num '%2d ' $((i + 1))
        fit "${A_NAME[i]}" $(( ${#A_NAME[i]} < 32 ? ${#A_NAME[i]} : 32 )); line=$REPLY
        rest="$num $line  $mark $st  $age  ${tok:+$tok  }"; rest=$((W - 2 - ${#rest}))
        line="${AGC[i % 8]}$REV$num$RST $BLD$sc$line$RST  $sc$mark $st$RST  $DIM$age$RST  ${tok:+$C_TOK$tok$RST  }"
        if ((per == 1)); then
            fit "${A_NOW[i]:--}" "$rest"; putrow $y 2 "" "$line$C_NOW$REPLY"
        else
            fit "${A_PROJ[i]}" "$rest"; putrow $y 2 "" "$line$C_PROJ$REPLY"
            fit "${A_TASK[i]:-?}" $((W - 12)); putrow $((y + 1)) 6 "" "${DIM}task$RST  $REPLY"
            fit "${A_NOW[i]:--}" $((W - 12)); putrow $((y + 2)) 6 "" "${DIM}now $RST  $C_NOW$REPLY"
        fi
        ((y += per))
    done
    ((shown < n)) && { putrow $y 2 "$DIM" "… and $((n - shown)) more (make the terminal taller)"; ((y++)); }
    ((y <= H)) && OUT+=$'\e['"$y;1H"$'\e[J'
}

frame() {
    local t=$1 i
    draw_title
    draw_window "$t"
    draw_rack "$t"
    draw_network
    draw_board "$t"
    for ((i = 0; i < ND; i++)); do draw_desk "$i" "$t"; done
    draw_prop "$t"
    ((${#A_NAME[@]})) || put $((DESK_Y0 + 3)) $((DESK_X0 + 4)) "$DIM" "Nobody's in. The studio is empty."
    draw_packets "$t"
    draw_floor "$t"
    draw_roster
}

# Plain text for -1 when stdout is not a terminal.
print_plain() {
    local i a b c d all
    ((${#A_NAME[@]})) || { echo "No agents running."; return; }
    for ((i = 0; i < ${#A_NAME[@]}; i++)); do
        printf '%s [%s] %s  %s\n  task: %s\n  now:  %s\n' "${A_NAME[i]}" "${A_STATUS[i]}" \
            "${A_AGE[i]}" "${A_PROJ[i]}" "${A_TASK[i]:-?}" "${A_NOW[i]:--}"
        [[ ${A_TOK[i]} ]] || continue
        read -r a b c d <<<"${A_TOK[i]}"
        tok_total "${A_TOK[i]}"; fmt_tok "$REPLY"; all=$REPLY
        fmt_tok "$a"; a=$REPLY; fmt_tok $((b + c)); b=$REPLY; fmt_tok "$d"
        printf '  tokens: %s (in %s, cache %s, out %s)\n' "$all" "$a" "$b" "$REPLY"
    done
}

# ---------------------------------------------------------------- main ----

if ((calendar)); then print_calendar; exit 0; fi

if ((once)); then
    scan_agents
    [[ -t 1 ]] || { print_plain; exit 0; }
    layout
    OUT=$'\e[H\e[2J'; frame 0
    printf '%s\e[%d;1H\n' "$OUT" "$(( ROSTER_Y + 3 * ${#A_NAME[@]} < H ? ROSTER_Y + 3 * ${#A_NAME[@]} : H ))"
    exit 0
fi

cleanup() { tput cnorm; tput rmcup; stty echo 2>/dev/null; }
trap cleanup EXIT
trap 'exit 0' INT TERM
trap 'RELAYOUT=1' WINCH
tput smcup; tput civis; stty -echo 2>/dev/null

t=0 RELAYOUT=1 SHAPE=""
while :; do
    if ((t % REFRESH_EVERY == 0)); then scan_agents; RELAYOUT=1; fi
    OUT=""
    if ((RELAYOUT)); then
        layout; RELAYOUT=0
        # only wipe the screen when things actually moved
        [[ $H.$W.${#A_NAME[@]} == "$SHAPE" ]] || { OUT=$'\e[2J'; SHAPE=$H.$W.${#A_NAME[@]}; }
    fi
    frame "$t"
    printf '%s' "$SYNC_ON$OUT$SYNC_OFF"
    ((t++))
    if read -rsn1 -t "$delay" key 2>/dev/null; then
        [[ $key == q || $key == Q ]] && break
    fi
done
