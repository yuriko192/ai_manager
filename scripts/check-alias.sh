#!/bin/sh
# Tells the user how to make `claude`, `agy`, `jcode` and `omp` start in aim, unless their shell already does.
shell=${SHELL:-/bin/sh}
out=$(mktemp) || exit 0
trap 'rm -f "$out"' EXIT

# Only an interactive shell reads the file with the aliases. It gets no terminal, because it could take that away from
# make. The output goes to a file, because programs that the shell leaves running would keep a pipe open.
run_with_timeout() {
    case $(uname) in
        # macOS has no setsid and timeout, but it has Perl.
        Darwin) perl -MPOSIX -e '
            my $pid = fork // exit 137;
            if (!$pid) { POSIX::setsid(); exec @ARGV; exit 127 }
            $SIG{ALRM} = sub { kill "KILL", $pid; exit 137 };
            alarm 10;
            waitpid $pid, 0;
            exit($? >> 8)' "$@" ;;
        *) setsid -w timeout -s KILL 10 "$@" ;;
    esac
}

case ${shell##*/} in
    zsh) file="${ZDOTDIR:-$HOME}/.zshrc" ;;
    bash) file="$HOME/.bashrc" ;;
    fish) file="${XDG_CONFIG_HOME:-$HOME/.config}/fish/config.fish" ;;
    *) file="your shell's configuration" ;;
esac

check_one() {
    cmd="$1"
    command -v "$cmd" >/dev/null 2>&1 || return 0
    run_with_timeout "$shell" -ic "type $cmd" </dev/null >"$out" 2>/dev/null
    [ $? -eq 137 ] && return 0 # It took too long, so the answer is not known.
    grep -q "aim $cmd" "$out" && return 0
    cat <<EOF

Warning: \`$cmd\` is not set to start in aim.
Agents that you start with \`$cmd\` outside tmux cannot be opened from aim, and get no tabs.
To change that, add this line to $file and open a new terminal:

    alias $cmd='aim $cmd'

EOF
}

check_one claude
check_one agy
check_one jcode
check_one omp
