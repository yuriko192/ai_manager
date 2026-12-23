# aim

A terminal app to find, open and start AI agents.

Agents register what they are working on. `aim` groups similar tasks, lets you search them, and opens any agent in a tmux session. You can leave an agent and it keeps working.

```
╭─ All  Active 3  Inactive 8 ╮╭────────────────────────────────────────────╮
│▾ login  2 running, 1 waiti…││ Fix login timeout                          │
│  ● Fix login timeout    now││ working  ~/shop                            │
│  ◆ Add login rate limit  4m││ Token expiry check is wrong                │
│▾ api pagination  1 running ││────────────────────────────────────────────│
│  ○ Compare pagination    2h││ (live preview of the agent)                │
╰────────────────────────────╯╰────────────────────────────────────────────╯
  Open (l)   New (n)   Regroup (r)   Stop (x)   Search (s)   Quit (q)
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
| `s` or `/` | Show the search box. `Enter` keeps the matches, `Esc` clears them and hides the box |
| `[` / `]` | Previous / next list: all, active or inactive agents |
| `n` | Start a new agent in a folder you choose |
| `r` | Move the agent to another group, or rename the group |
| `x` | Stop the agent, or remove an inactive one from the list. An idle agent with nothing running in the background stops without a question |
| `Ctrl+x` | Stop all idle agents with nothing running in the background, without a question. Includes agents hidden by the search or a folded group |
| `q` | Quit. Agents keep running |

`aim` starts with the list of active agents. Those that have ended are inactive and have a list of their own: press `]` or click **Inactive** above the list. **All** shows both. Open one to resume its conversation, which makes it active again. An idle agent still runs, so it stays active. While you search, the numbers above the list show how many active and inactive agents match.

The mouse works too: click to select, double-click to open, scroll the list or the preview, and click the buttons.

### Start an agent from a shell

`aim claude` starts Claude Code in the current folder, inside tmux, and takes the options of `claude`. Only agents in tmux can be opened from `aim` and controlled from other devices. To always use it, add this to your shell's configuration:

```sh
alias claude='aim claude'
```

Scripts and commands such as `claude -p` and `claude mcp` still run without tmux.

### Return from an agent

To return from an agent, click **Back** at the left of the tmux status bar, or press your tmux prefix and `d` (`Ctrl+b d` by default). If you run `aim` itself inside tmux, use **Back**: the prefix and `d` would detach you from tmux.

What opening does depends on the agent:

- **Running in tmux:** shows it.
- **Running in the background:** shows it in a new tmux session, see below.
- **Ended:** resumes the conversation in a new tmux session.
- **Running outside tmux:** offers a copy of the conversation, because a running program cannot be moved into tmux. The original keeps running.

### Send an agent to the background

`/background` in Claude Code ends the session and continues it as a copy, which runs without a terminal. `aim` shows the copy in place of the original, with the same title and group. The same goes for agents that you start with `claude --bg`.

Open the agent to show it in tmux again, with `claude attach`. Until then it has no preview, and other devices cannot control it. Closing that view, for example with `Ctrl+z`, does not stop the agent. **Stop** does.

## Commands

```
aim                    Open the TUI
aim list               Print all agents
aim groups             Print existing groups
aim claude [...]       Start Claude Code in tmux. Takes the options of Claude Code
aim start              Start the web server in the background
aim stop               Stop it
aim restart            Stop it and start it again
aim status             Show whether it is running
aim logs               Show its last messages
aim serve [--host <IP address>] [--port <number>]
                       Start the web server in this terminal
aim secret             Print the file with the secret for other devices
aim register --title <text> [--group <name>] [--summary <text>] [--session <id>]
aim hooks install      Add the hooks to Claude Code
aim hooks uninstall    Remove them
```

## Control the agents from other devices

A web server lets other devices show and control the agents, for example a dashboard on a tablet. `make install` sets it up as a systemd user service. It is off until you start it:

```sh
aim start      # start the server in the background
aim stop       # stop it
aim restart    # stop it and start it again
aim status     # show whether it is running
aim logs       # show its last messages. Add -f to follow them
```

The server does not start at login. After a crash systemd starts it again. It stops when you log out. Stopping it does not stop the agents.

The server looks for `claude` in the `PATH` of the shell where you ran `make install`. Run that again if `claude` moves to another folder.

If the computer has a firewall, allow TCP port 6969, for example with `sudo ufw allow 6969/tcp`.

To run the server in the terminal instead, use `aim serve`, or `make serve` to run your latest code without installing it. Both use the same port as the service, so run `aim stop` first.

Each request needs the secret in an `aim-secret` header. `make install` creates it, and `aim secret` prints the file that holds it. To replace it, delete the file, run `aim secret` and `aim restart`, and build the dashboard app again.

```sh
curl -H "aim-secret: $(cat "$(aim secret)")" http://<your-LAN-IP>:6969/api/agents
```

### `GET /api/agents`

This returns the agents, newest first:

```json
{"agents":[{"id":"…","title":"Fix login timeout","group":"login","summary":"Token expiry check is wrong","status":"working","program":"Claude Code","resume_command":"claude --resume …","folder":"~/shop","controllable":true,"created":1798020000,"updated":1798020600}]}
```

- `status` is `starting`, `working`, `needs_input`, `idle` or `ended`.
- `id` is the session ID of Claude Code. `resume_command` continues the session, and only works in its `folder`. For an agent in the background it is `claude attach …`.
- `controllable` is true for an agent in tmux. The screen and input addresses only work for those.
- `created` and `updated` are in seconds since 1970.
- `title` is empty for an agent that did not register, because its title is the start of its prompt. This list never contains prompts.

### `GET /api/agents/<id>/screen`

This returns the terminal of the agent, with ANSI colors and up to 300 earlier lines, as `{"screen":"…","version":"…"}`. The version changes with the visible text.

### `POST /api/agents/<id>/input`

This types into the agent. Send one of these:

- `{"text":"Add a test"}` types the text and presses Enter. If the text does not show up, `aim` does not press Enter and answers with status 409.
- `{"key":"escape"}` presses a key: `enter`, `escape`, `up`, `down`, `left`, `right`, `tab`, `shift_tab`, `ctrl_c` or a digit. `enter` and the digits can approve what an agent asks, so they also need the `version` of the screen that the user saw. If the screen has changed since, the answer is status 409.

### `POST /api/agents/<id>/resume`

This continues an ended agent in a new tmux session, like opening it in `aim`. For an agent that is already in tmux it does nothing. For one that still runs outside tmux, the answer is status 409.

### `POST /api/agents/<id>/stop`

This stops an agent, also one outside tmux or in the background. If that may interrupt its work, `aim` does not stop it and answers with status 409. Ask the user, then send `{"interrupt":true}` to stop it anyway.

### `POST /api/agents/stop`

This stops all agents, except those whose work it may interrupt. It returns how many it stopped, left running and could not stop, as `{"stopped":2,"busy":1,"failed":0}`. Send `{"interrupt":true}` to stop the busy ones too.

### Security

Anyone with the secret can run commands on your computer through an agent. The server does not encrypt, so someone who can listen in on your network can read the secret and everything on the screens. On a network you do not trust, use `make install HOST=127.0.0.1` to keep the server on this computer. `PORT` changes the port. Give the same options on every update.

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
