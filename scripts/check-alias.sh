#!/bin/sh
# Tells the user how to make `claude` start in aim, unless their shell already does.
shell=${SHELL:-/bin/sh}
out=$(mktemp) || exit 0
trap 'rm -f "$out"' EXIT

# Only an interactive shell reads the file with the aliases. It gets no terminal, because it could take that away from
# make. The output goes to a file, because programs that the shell leaves running would keep a pipe open.
setsid -w timeout -s KILL 10 "$shell" -ic 'type claude' </dev/null >"$out" 2>/dev/null
[ $? -eq 137 ] && exit 0 # It took too long, so the answer is not known.
grep -q 'aim claude' "$out" && exit 0

case ${shell##*/} in
    zsh) file="${ZDOTDIR:-$HOME}/.zshrc" ;;
    bash) file="$HOME/.bashrc" ;;
    fish) file="${XDG_CONFIG_HOME:-$HOME/.config}/fish/config.fish" ;;
    *) file="your shell's configuration" ;;
esac
cat <<EOF

Warning: \`claude\` is not set to start in aim.
Agents that you start with \`claude\` outside tmux cannot be opened from aim, and get no tabs.
To change that, add this line to $file and open a new terminal:

    alias claude='aim claude'

EOF
