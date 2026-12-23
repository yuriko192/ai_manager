# aim

A terminal app to find, open and start AI agents.

Agents register what they are working on. `aim` groups similar tasks, lets you search them, and opens any agent in a tmux session. You can leave an agent and it keeps working.

```
╭─ Search (s) ─────────────────────────────────────────────────────────────╮
│                                                                          │
╰──────────────────────────────────────────────────────────────────────────╯
╭────────────────────────────╮╭────────────────────────────────────────────╮
│▾ login  2/2 running        ││ Fix login timeout                          │
│  ● Fix login timeout    now││ working  ~/shop                            │
│  ◆ Add login rate limit  4m││ Token expiry check is wrong                │
│▾ api pagination  0/1 runni…││────────────────────────────────────────────│
│  · Compare pagination    2h││ (live preview of the agent)                │
╰────────────────────────────╯╰────────────────────────────────────────────╯
  Open (l)   New (n)   Regroup (r)   Stop (x)   Quit (q)
```

`●` working, `◆` needs input, `○` idle, `·` ended

## Requirements

- Linux
- Zig 0.17.1
- tmux (tested with 3.8a)
- systemd, to run the web server in the background
- SQLite 3, including its development files
- [Claude Code](https://claude.com/claude-code), the only agent supported so far
- Optional: a Nerd Font for the folder icons. Ghostty has them built in.

## Install

```sh
make install         # builds aim, copies it to ~/.local/bin and installs its service
make skills          # installs the skill that teaches agents to register
aim hooks install    # lets Claude Code report to aim
```

`aim hooks install` shows the changes to Claude Code's `settings.json`, asks before writing, and makes a backup. Add `--yes` to skip the question. Your other hooks and settings are kept.

Use `make install PREFIX=/some/path` to install somewhere else. `make run` builds and opens the TUI without installing.

## Use

Run `aim`.

| Key | Action |
| --- | --- |
| `j` / `k` | Down / up |
| `h` | Go to the group; on a group, fold it |
| `l` | Open the agent; on a group, unfold it or go to its first agent |
| `g` / `G` | Top / bottom |
| `Ctrl+d` / `Ctrl+u` | Half a page down / up |
| `s` or `/` | Search. `Enter` keeps the matches, `Esc` clears them |
| `n` | Start a new agent in a folder you choose |
| `r` | Move the agent to another group, or rename the group |
| `x` | Stop the agent, or remove an ended one from the list |
| `q` | Quit. Agents keep running |

The mouse works too: click to select, double-click to open, scroll the list or the preview, and click the buttons.

To return from an agent, click **Back** at the left of the tmux status bar, or press your tmux prefix and `d` (`Ctrl+b d` by default). If you run `aim` itself inside tmux, use **Back**: the prefix and `d` would detach you from tmux.

What opening does depends on the agent:

- **Running in tmux:** shows it.
- **Ended:** resumes the conversation in a new tmux session.
- **Running outside tmux:** offers a copy of the conversation, because a running program cannot be moved into tmux. The original keeps running.

## Commands

```
aim                    Open the TUI
aim list               Print all agents
aim groups             Print existing groups
aim start              Start the web server in the background
aim stop               Stop it
aim restart            Stop it and start it again
aim status             Show whether it is running
aim logs               Show its last messages
aim serve [--host <IP address>] [--port <number>]
                       Start the web server in this terminal
aim register --title <text> [--group <name>] [--summary <text>] [--session <id>]
aim hooks install      Add the hooks to Claude Code
aim hooks uninstall    Remove them
```

## Show the agents on other devices

A read-only web server shows the agents to other devices, for example to a dashboard on a tablet. `make install` sets it up as a systemd user service. It is off until you start it:

```sh
aim start      # start the server in the background
aim stop       # stop it
aim restart    # stop it and start it again
aim status     # show whether it is running
aim logs       # show its last messages. Add -f to follow them
```

The server does not start at login. After a crash systemd starts it again. It stops when you log out.

If the computer has a firewall, allow TCP port 6969, for example with `sudo ufw allow 6969/tcp`.

To run the server in the terminal instead, use `aim serve`, or `make serve` to run your latest code without installing it. Both use the same port as the service, so run `aim stop` first.

`GET http://<your-LAN-IP>:6969/api/agents` returns the agents, newest first:

```json
{"agents":[{"id":"…","title":"Fix login timeout","group":"login","summary":"Token expiry check is wrong","status":"working","program":"Claude Code","resume_command":"claude --resume …","folder":"~/shop","created":1798020000,"updated":1798020600}]}
```

- `status` is `starting`, `working`, `needs_input`, `idle` or `ended`.
- `id` is the session ID of Claude Code. `resume_command` continues the session, and only works in its `folder`.
- `created` and `updated` are in seconds since 1970.
- `title` is empty for an agent that did not register, because its title is the start of its prompt. Prompts are never sent.

The server has no password and does not encrypt, so everyone on your network can read this list. On a network you do not trust, use `make install HOST=127.0.0.1` to keep it on this computer. `PORT` changes the port. Give the same options on every update.

## How it works

- **Registration:** hooks remind each agent to run `aim register` when it gets a task. The agent joins an existing group or names a new one. Sessions that do not register are titled with their first prompt and grouped by similar wording within the same folder.
- **Status:** Claude Code's hooks report when an agent is working, needs input, is idle or has ended.
- **tmux:** agents run in your normal tmux server with your own config. `aim` changes no config files. Its sessions use a separate key table, so global bindings such as `Ctrl+h` reach the agent and still work everywhere else.
- **Server-wide tmux settings:** for keys such as `Shift+Enter`, `aim` turns on `extended-keys` and may add an entry to `terminal-features`. tmux has no per-session version of these. They last until the tmux server stops.

## Your data

Titles, summaries, folders and the first prompt of each session are stored unencrypted in `~/.local/share/aim/aim.db`, in a folder that only you can read. `aim` sends nothing over the network, unless you start its web server. Set `AIM_DATA_DIR` to use another folder.

## Uninstall

```sh
aim hooks uninstall
aim stop
rm ~/.local/share/systemd/user/aim.service
rm ~/.local/bin/aim
rm -r ~/.claude/skills/aim ~/.local/share/aim
```
