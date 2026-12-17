#!/usr/bin/env bash
# tmuxpad-host.sh - the host half of TmuxPad. Lives on the server in
# ~/.local/bin; the iPad app installs it over stdin and calls its subcommands
# over ssh exec channels. The contract is §7 of docs/tmuxpad-spec.md.
#
# Based on agt-remote-host.sh from the remote-claude-session recipe of agterm
# (MIT, https://github.com/umputun/agterm/tree/master/cookbook/remote-claude-session).
#
#   version          print the script version
#   list             sessions and projects as TSV, header `V 1`
#   new NAME PROJECT create a tmux session and start the agent in it
#   attach NAME      attach this device's client to a session
#   take NAME        attach and detach every other client
#   copy-cancel NAME leave tmux copy-mode before typing
#   capture NAME [LINES] plain text of the pane: LINES of history and the screen
#   kill NAME        end a session (DESTRUCTIVE: everything in it dies)
#   mkproject PROJECT an empty project folder
#   clone PROJECT URL git clone a repository into a new project folder
#   setup            host preparation; idempotent
#   doctor           check the host, TSV `ok|warn|fail KEY MESSAGE`
#   auth             store the agent's OAuth token from stdin
set -u

VERSION=5

STATE=$HOME/.tmuxpad
PROJECTS=${TMUXPAD_PROJECTS:-$HOME/projects}
PROJECTS=${PROJECTS/#\~/$HOME}
[[ $PROJECTS == /* ]] || PROJECTS=$HOME/$PROJECTS
# a symlinked root must not break the "path right under the root" filter of list
PROJECTS=$(realpath -m -- "$PROJECTS")
CMD=${TMUXPAD_CMD:-claude}
CLIENT=${TMUXPAD_CLIENT:-}

die() {
	echo "$1" >&2
	exit "${2:-1}"
}

if [[ -n $CLIENT && ! $CLIENT =~ ^[0-9a-fA-F]{8}(-[0-9a-fA-F]{4}){3}-[0-9a-fA-F]{12}$ ]]; then
	die "bad TMUXPAD_CLIENT: $CLIENT" 2
fi

valid_name() { [[ $1 =~ ^[A-Za-z0-9_-]{1,64}$ ]]; }
valid_project() { [[ $1 =~ ^[A-Za-z0-9_-][A-Za-z0-9._-]{0,127}$ ]]; }
# network git URLs only: no file://, no local paths, no ext::, no password, no
# leading `-`; the same rules as Validation.isValidRepositoryURL in the app
valid_url() {
	local u=$1
	((${#u} <= 2048)) && [[ $u =~ ^[A-Za-z0-9._~:/@%+=-]+$ && $u != -* ]] || return 1
	[[ $u =~ ^(https?|ssh|git)://[^/]+(/.*)?$ || $u =~ ^[A-Za-z0-9._-]+@[A-Za-z0-9.-]+:.+$ ]] || return 1
	# user:password@ anywhere, and any user@ in http(s) (a token passed as the
	# user name): it would stay in .git/config and in git's error text
	[[ ! $u =~ ^[a-z]+://[^/@]*:[^/@]*@ && ! $u =~ ^https?://[^/]*@ ]]
}
need_client() { [[ -n $CLIENT ]] || die "TMUXPAD_CLIENT is required" 2; }

# the agent gets -n/--session-id/--resume only when the command is claude itself
CMD_FIRST=${CMD%%[[:space:]]*}
is_claude() { [[ ${CMD_FIRST##*/} == claude ]]; }
# the pane runs a login shell, the exec channel does not: ask where the pane asks
claude_has_name() { bash -lc "$CMD --help" </dev/null 2>/dev/null | grep -q -- --name; }

# tmux_version - MAJOR.MINOR of the installed tmux (`3.2a` -> 3.2, `next-3.5` -> 3.5)
tmux_version() {
	[[ $(tmux -V 2>/dev/null) =~ ([0-9]+)\.([0-9]+) ]] || return 1
	echo "${BASH_REMATCH[1]}.${BASH_REMATCH[2]}"
}

# version_ge A B - A >= B for MAJOR.MINOR; no sort -V, busybox lacks it
version_ge() {
	local a1=${1%%.*} a2=${1#*.} b1=${2%%.*} b2=${2#*.}
	((a1 > b1 || (a1 == b1 && a2 >= b2)))
}

# ---------------------------------------------------------------- doctor, setup

DOCTOR_FAILED=0
report() {
	printf '%s\t%s\t%s\n' "$1" "$2" "$3"
	[[ $1 != fail ]] || DOCTOR_FAILED=1
}

doctor() {
	local raw v path n=0 d
	if ! command -v tmux >/dev/null 2>&1; then
		report fail tmux "tmux not found, 3.1 required"
	elif ! v=$(tmux_version); then
		report fail tmux "cannot parse \`$(tmux -V 2>&1)\`, 3.1 required"
	else
		raw=$(tmux -V)
		raw=${raw#tmux }
		if version_ge "$v" 3.1; then
			report ok tmux "tmux $raw"
		else
			report fail tmux "tmux $raw found, 3.1 required"
		fi
	fi

	if ! is_claude; then
		report ok claude "custom command"
	elif path=$(bash -lc "command -v $(printf '%q' "$CMD_FIRST")" </dev/null 2>/dev/null) && [[ -n $path ]]; then
		report ok claude "${path##*$'\n'}"
		if claude_has_name; then
			report ok claude_name "--name supported"
		else
			report warn claude_name "no --name in \`$CMD_FIRST --help\`, sessions will start unnamed"
		fi
	else
		# not fatal: new checks again in the pane's shell and, if it is missing
		# there too, the session keeps a plain shell
		report warn claude "$CMD_FIRST not found by bash -lc; if the pane's shell has none either, sessions open a plain shell"
	fi

	if [[ -d $PROJECTS ]]; then
		for d in "$PROJECTS"/*/; do
			[[ -d $d ]] || continue
			d=${d%/}
			valid_project "${d##*/}" && ((n++))
		done
		report ok projects "$n projects in $PROJECTS"
	else
		report fail projects "$PROJECTS is not a directory"
	fi

	if command -v git >/dev/null 2>&1; then
		report ok git "$(git --version 2>/dev/null)"
	else
		report warn git "git not found, cloning projects is unavailable"
	fi

	report ok script "tmuxpad-host $VERSION"
	return "$DOCTOR_FAILED"
}

# an append to a file whose last line has no newline glues onto it
end_newline() {
	[[ -s $1 && -n $(tail -c1 "$1") ]] && printf '\n' >>"$1"
	return 0
}

# idempotent: the tmux.conf block is added once, by its marker. Leaves alone
# ~/.profile (new sources $STATE/env itself), ~/.claude and ~/.ssh.
setup() {
	mkdir -p "$STATE" "$STATE/clients" "$PROJECTS" || exit 1

	# OSC 52 (clipboard) and OSC 9/777 (notifications) from the agent have to
	# pass through tmux. No global `mouse on`: new and attach set it per session.
	local conf=$HOME/.tmux.conf v opt
	local -a opts=('set-clipboard on' 'history-limit 50000')
	# tmux before 3.3 stops reading the config at an unknown option
	if v=$(tmux_version) && version_ge "$v" 3.3; then
		opts+=('allow-passthrough on')
	fi
	if ! grep -qsxF '# tmuxpad: begin' "$conf"; then
		end_newline "$conf"
		{
			echo '# tmuxpad: begin'
			for opt in "${opts[@]}"; do echo "set -g $opt"; done
			echo '# tmuxpad: end'
		} >>"$conf" || exit 1
		# a running server read the config before the block was there
		if tmux has-session 2>/dev/null; then
			# shellcheck disable=SC2086 # option and value are two words
			for opt in "${opts[@]}"; do tmux set -g $opt; done
		fi
	fi

	doctor
}

# ---------------------------------------------------------------- auth

auth() {
	# the token file is created before it can be chmod'd, and a channel that drops
	# between the write and the rename leaves the temporary behind
	umask 077
	local token
	IFS= read -r token
	[[ $token =~ ^[A-Za-z0-9_-]+$ ]] || die "no usable token on stdin" 2
	local env=$STATE/env
	if ! { mkdir -p "$STATE" && touch "$env" && chmod 600 "$env" && rm -f "$env.tmp"; }; then
		die "cannot write $env" 1
	fi
	# grep exits 1 when env has no other lines, which is fine
	grep -v '^export CLAUDE_CODE_OAUTH_TOKEN=' "$env" >"$env.tmp"
	(($? <= 1)) || die "cannot write $env.tmp" 1
	if ! { printf "export CLAUDE_CODE_OAUTH_TOKEN='%s'\n" "$token" >>"$env.tmp" &&
		chmod 600 "$env.tmp" && mv "$env.tmp" "$env"; }; then
		die "cannot write $env" 1
	fi
	echo "token stored in $env"
}

# ---------------------------------------------------------------- clients, list

# mine PID - the tmux client PID belongs to this device: its file holds $CLIENT
mine() {
	local f=$STATE/clients/$1 id
	[[ -n $CLIENT && -f $f ]] || return 1
	IFS= read -r id <"$f"
	[[ $id == "$CLIENT" ]]
}

# prune_clients - drop the client files of PIDs tmux no longer lists. A file
# whose PID is still the script before its `exec tmux attach-session`, or the
# tmux client after it but before the server lists it, is kept: a list running
# next to an attach must not unmark that client. tmux renames its client to
# "tmux: client" right after exec, so both comm forms count.
prune_clients() {
	local live f pid comm
	live=$(tmux list-clients -F '#{client_pid}' 2>/dev/null)
	for f in "$STATE"/clients/*; do
		[[ -e $f ]] || continue
		pid=${f##*/}
		if [[ $pid =~ ^[0-9]+$ ]]; then
			grep -qxF "$pid" <<<"$live" && continue
			grep -qsF tmuxpad-host "/proc/$pid/cmdline" && continue
			comm=$(cat "/proc/$pid/comm" 2>/dev/null) && [[ $comm == tmux || $comm == "tmux: client" ]] && continue
		fi
		rm -f "$f"
	done
}

list() {
	[[ -d $PROJECTS ]] || die "$PROJECTS is not a directory, run setup" 2
	prune_clients

	# others: clients of the session not marked with this device's UUID
	local -A others=()
	local name pid path project activity d
	while IFS=$'\t' read -r name pid; do
		[[ -n $name ]] || continue
		mine "$pid" || others[$name]=$((${others[$name]:-0} + 1))
	done < <(tmux list-clients -F '#{session_name}'$'\t''#{client_pid}' 2>/dev/null)

	printf 'V\t1\n'
	while IFS=$'\t' read -r name path activity; do
		# a hand-made session with a name attach would refuse is not listed
		valid_name "$name" || continue
		# a session made outside the projects root gets an empty project; only the
		# parent is resolved: a symlinked project keeps its own name
		path=${path%/} project=''
		if [[ $path == */* && $(realpath -m -- "${path%/*}/") == "$PROJECTS" ]] && valid_project "${path##*/}"; then
			project=${path##*/}
		fi
		printf 'S\t%s\t%s\t%s\t%s\n' "$name" "${others[$name]:-0}" "$project" "$activity"
	done < <(tmux list-sessions -F '#{session_name}'$'\t''#{session_path}'$'\t''#{session_activity}' 2>/dev/null |
		LC_ALL=C sort -t $'\t' -k1,1)

	for d in "$PROJECTS"/*/; do
		[[ -d $d ]] || continue
		d=${d%/}
		valid_project "${d##*/}" && printf 'P\t%s\t%s\n' "${d##*/}" "$d"
	done
	return 0
}

# ---------------------------------------------------------------- new

# claude_flags NAME PROJECT - the agent's flags; keeps $STATE/NAME.claude, a
# `<uuid>\t<project>` line: resume it while the transcript is there and the
# project is the same, otherwise a new conversation under a new UUID
claude_flags() {
	local file=$STATE/$1.claude uuid='' project='' t
	if [[ -f $file ]]; then
		IFS=$'\t' read -r uuid project <"$file"
		if [[ $project == "$2" && $uuid =~ ^[0-9a-f-]{36}$ ]]; then
			for t in "$HOME"/.claude/projects/*/"$uuid".jsonl; do
				[[ -f $t ]] && echo "--resume $uuid" && return 0
			done
		fi
	fi
	uuid=$(cat /proc/sys/kernel/random/uuid) || return 1
	mkdir -p "$STATE" && printf '%s\t%s\n' "$uuid" "$2" >"$file" || return 1
	if claude_has_name; then
		echo "-n $1 --session-id $uuid"
	else
		echo "--session-id $uuid"
	fi
}

new() {
	local name=${1:-} project=${2:-} dir pane flags=''
	valid_name "$name" || die "bad session name: $name" 2
	valid_project "$project" || die "bad project name: $project" 2
	dir=$PROJECTS/$project
	[[ -d $dir ]] || die "no project $dir" 2
	# both land inside the sh -c '...' that send-keys types
	[[ $CMD != *\'* && $STATE != *\'* ]] || die "a quote in TMUXPAD_CMD or the state path" 2
	tmux has-session -t "=$name" 2>/dev/null && die "session $name exists" 3
	if ! pane=$(tmux new-session -d -P -F '#{pane_id}' -s "$name" -c "$dir"); then
		# a parallel new with the same name won the race
		tmux has-session -t "=$name" 2>/dev/null && die "session $name exists" 3
		die "cannot create session $name" 1
	fi
	tmux set -t "=$name:" mouse on
	local launch="exec $CMD"
	if is_claude; then
		flags=$(claude_flags "$name" "$project") || {
			tmux kill-session -t "=$name" 2>/dev/null
			die "cannot store the conversation UUID" 1
		}
		# checked where it runs, in the pane's shell: without claude (the App
		# Review demo server) sh exits quietly and the session keeps its shell
		launch="command -v $CMD_FIRST >/dev/null 2>&1 && exec $CMD${flags:+ $flags}"
	fi
	# typed into the pane's shell, not run as the session command: the agent
	# exiting leaves the session and its shell alive
	if ! tmux send-keys -t "$pane" "sh -c '[ -f \"$STATE/env\" ] && . \"$STATE/env\"; $launch'" Enter; then
		tmux kill-session -t "=$name" 2>/dev/null
		die "cannot start the agent in $name" 1
	fi
}

# ---------------------------------------------------------------- mkproject, clone

mkproject() {
	local project=${1:-}
	valid_project "$project" || die "bad project name: $project" 2
	[[ -d $PROJECTS ]] || die "$PROJECTS is not a directory, run setup" 2
	# no -p: mkdir itself is the atomic "already there" check
	[[ -e $PROJECTS/$project || -L $PROJECTS/$project ]] && die "project $project exists" 5
	if ! mkdir -- "$PROJECTS/$project" 2>/dev/null; then
		[[ -e $PROJECTS/$project ]] && die "project $project exists" 5
		die "cannot create $PROJECTS/$project" 1
	fi
}

CLONE_TMP=''
clone_cleanup() { [[ -z $CLONE_TMP ]] || rm -rf -- "$CLONE_TMP"; }

# git gets this long on the server: the app stops waiting after 10 minutes,
# a clone it left behind must not run forever
CLONE_LIMIT=1800

# clone PROJECT URL - into a temporary dot folder list does not see, moved
# into place only on success; nothing may ask a question, there is no terminal
clone() {
	local project=${1:-} url=${2:-} dir
	valid_project "$project" || die "bad project name: $project" 2
	valid_url "$url" || die "bad repository URL" 2
	[[ -d $PROJECTS ]] || die "$PROJECTS is not a directory, run setup" 2
	dir=$PROJECTS/$project
	[[ -e $dir || -L $dir ]] && die "project $project exists" 5
	command -v git >/dev/null 2>&1 || die "git not found" 2
	# a channel the app closed must not leave the temporary folder behind
	trap '' PIPE
	trap clone_cleanup EXIT
	CLONE_TMP=$(mktemp -d "$PROJECTS/.tmuxpad-clone.XXXXXX") || die "cannot create a folder in $PROJECTS" 1
	# credential helpers (gh auth) still answer; askpass programs would wait for
	# a user who is not there, so they fail at once
	export GIT_TERMINAL_PROMPT=0 GIT_ALLOW_PROTOCOL=https:http:ssh:git GIT_ASKPASS=false SSH_ASKPASS_REQUIRE=never
	# the user's own ssh command (a key, a proxy) wins; ours only refuses to ask
	if [[ -z ${GIT_SSH_COMMAND:-} && -z ${GIT_SSH:-} && -z $(git config --get core.sshCommand 2>/dev/null) ]]; then
		export GIT_SSH_COMMAND='ssh -o BatchMode=yes -o StrictHostKeyChecking=accept-new'
	fi
	local rc=0
	timeout -k 10 "$CLONE_LIMIT" git clone --quiet -- "$url" "$CLONE_TMP/repo" \
		</dev/null >/dev/null 2>"$CLONE_TMP/err" || rc=$?
	if ((rc == 124 || rc == 137)); then
		die "git clone took longer than $((CLONE_LIMIT / 60)) minutes" 1
	elif ((rc != 0)); then
		tail -c 400 "$CLONE_TMP/err" >&2
		exit 1
	fi
	# mkdir is the atomic claim: a rename could replace an empty folder that a
	# parallel mkproject made after the check above
	if ! mkdir -- "$dir" 2>/dev/null; then
		[[ -e $dir || -L $dir ]] && die "project $project exists" 5
		die "cannot create $dir" 1
	fi
	if ! find "$CLONE_TMP/repo" -mindepth 1 -maxdepth 1 -exec mv -t "$dir" -- {} +; then
		rm -rf -- "$dir"
		die "cannot move the clone to $dir" 1
	fi
}

# ---------------------------------------------------------------- attach, take, copy-cancel, kill, capture

# attach_impl NAME DETACH_ALL - the attach steps of §7. Only this device's
# stale clients are detached; take passes DETACH_ALL and detaches everyone.
attach_impl() {
	local name=$1 pid tty w
	valid_name "$name" || die "bad session name: $name" 2
	need_client
	# every tmux call fails on a TERM tmux cannot load, has-session included
	infocmp "${TERM:-}" >/dev/null 2>&1 || export TERM=xterm-256color
	tmux has-session -t "=$name" 2>/dev/null || die "no session $name" 4
	prune_clients
	while IFS=$'\t' read -r pid tty; do
		[[ -n $pid ]] || continue
		mine "$pid" && tmux detach-client -t "$tty" 2>/dev/null
	done < <(tmux list-clients -t "=$name" -F '#{client_pid}'$'\t''#{client_tty}' 2>/dev/null)
	tmux set -t "=$name:" mouse on
	# in case the user set `smallest` globally: the most recently active client
	# sizes the window, on every window of the session
	while IFS= read -r w; do
		tmux set -w -t "$w" window-size latest
	done < <(tmux list-windows -t "=$name" -F '#{window_id}' 2>/dev/null)
	mkdir -p "$STATE/clients"
	# after exec the tmux client PID is $$: the file ties the client to the device
	printf '%s\n' "$CLIENT" >"$STATE/clients/$$"
	exec tmux attach-session ${2:+-d} -t "=$name"
}

copy_cancel() {
	valid_name "${1:-}" || die "bad session name: ${1:-}" 2
	# outside copy-mode tmux says `not in a mode`, which is fine
	tmux send-keys -t "=$1:" -X cancel 2>/dev/null
	exit 0
}

capture() {
	local name=${1:-} lines=${2:-2000}
	valid_name "$name" || die "bad session name: $name" 2
	if [[ ! $lines =~ ^[1-9][0-9]{0,4}$ ]] || ((lines > 50000)); then
		die "bad line count: $lines" 2
	fi
	tmux has-session -t "=$name" 2>/dev/null || die "no session $name" 4
	# -J joins wrapped lines but keeps trailing spaces: drop them and the empty
	# rows under the last line of the screen
	tmux capture-pane -p -J -S "-$lines" -t "=$name:" | awk '
		{ sub(/[ \t]+$/, ""); line[NR] = $0; if ($0 != "") last = NR }
		END { for (i = 1; i <= last; i++) print line[i] }'
	local status=("${PIPESTATUS[@]}")
	if ((status[0] != 0)); then
		# the session may end between has-session and capture-pane
		tmux has-session -t "=$name" 2>/dev/null || die "no session $name" 4
		die "cannot capture $name" 1
	fi
	((status[1] == 0)) || die "cannot capture $name" 1
	exit 0
}

kill_session() {
	valid_name "${1:-}" || die "bad session name: ${1:-}" 2
	tmux kill-session -t "=$1" 2>/dev/null || true
	rm -f "$STATE/$1.claude"
	exit 0
}

usage() {
	die "usage: ${0##*/} version | list | new NAME PROJECT | attach NAME | take NAME | copy-cancel NAME | capture NAME [LINES] | kill NAME | mkproject PROJECT | clone PROJECT URL | setup | doctor | auth" 2
}

case ${1:-} in
version) echo "tmuxpad-host $VERSION" ;;
setup) setup ;;
doctor) doctor ;;
auth) auth ;;
list) list ;;
new) new "${2:-}" "${3:-}" ;;
attach) attach_impl "${2:-}" "" ;;
take) attach_impl "${2:-}" 1 ;;
copy-cancel) copy_cancel "${2:-}" ;;
capture) capture "${2:-}" "${3:-2000}" ;;
kill) kill_session "${2:-}" ;;
mkproject) mkproject "${2:-}" ;;
clone) clone "${2:-}" "${3:-}" ;;
*) usage ;;
esac
