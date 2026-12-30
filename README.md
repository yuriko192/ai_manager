# aim

A terminal app to find, open and start AI agents.

Agents register what they are working on. `aim` groups them by project, lets you search them, and opens any agent in a tmux session. You can leave an agent and it keeps working.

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

- Linux or macOS
- Zig 0.17.1
- tmux (tested with 3.8a)
- On Linux: systemd, to run the web server in the background. On macOS, launchd does this
- SQLite 3, OpenSSL 3 or newer and libqrencode, including their development files
- [Claude Code](https://claude.com/claude-code), [Antigravity CLI](https://antigravity.google) (`agy`), Jcode (`jcode`) and/or OMP (`omp`)
- Optional: `tprint`, to print cards for tasks, see [below](#extension-printed-cards-with-tprint)
- Optional: a Nerd Font for the folder icons. Ghostty has them built in.

## Install

```sh
make install         # builds aim, copies it to ~/.local/bin and installs its service
make skills          # installs the skill that teaches agents to register, and one for tprint if you have it
aim hooks install    # lets Claude Code, Antigravity, Jcode and/or OMP report to aim
```

`aim hooks install` installs hooks for every detected agent CLI (pass `claude`, `agy`, `jcode` or `omp` to pick one). For Claude Code it updates `settings.json`; for Antigravity it updates `~/.gemini/config/hooks.json` and adds the `aim register` allow rule to `~/.gemini/antigravity-cli/settings.json`; for Jcode it updates the `[hooks]` table of `~/.jcode/config.toml`; for OMP it writes the extension `~/.omp/agent/extensions/aim.js`. It shows each change, asks before writing, and makes a backup. Add `--yes` to skip the question. Your other hooks and settings are kept.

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
| `H` | Show the commits of the project of the agent, see [below](#open-the-agent-behind-a-commit). `q` goes back |
| `y` | Copy the agent's ID, for example for `claude --resume <id>`. The terminal must allow programs to set the clipboard (OSC 52) |
| `c` | Scan the QR code of an agent with the camera, and open that agent, see [below](#scan-the-qr-code-of-an-agent). Only on macOS |
| `x` | Stop the agent, or remove an inactive one from the list. An idle agent with nothing running in the background stops without a question |
| `Ctrl+x` | Stop all idle agents with nothing running in the background, without a question. Includes agents hidden by the search or a folded group |
| `q` | Quit. Agents keep running |

`aim` starts with the list of active agents. Those that have ended are inactive and have a list of their own: press `]` or click **Inactive** above the list. **All** shows both. Inactive agents and their groups are ordered by when they were last active. In **All**, the active agents of a group come first, and groups with active agents come before the others. Open an inactive agent to resume its conversation, which makes it active again. An idle agent still runs, so it stays active. While you search, the numbers above the list show how many active and inactive agents match.

When you start a new agent, press `/` in the list of folders to search it as in Neovim. The pattern is a regular expression, and ignores case unless it has a capital letter. `Enter` keeps the match and `Esc` goes back to where you were. Then `n` and `N` go to the next and previous match. `Ctrl+y` starts the agent in the highlighted folder, even while you type a pattern. `Enter` does the same when you are not typing one, and `Esc` closes the dialog.

The mouse works too: click to select, double-click to open, scroll the list or the preview, and click the buttons.

### Start an agent from a shell

`aim claude`, `aim agy`, `aim jcode` and `aim omp` start Claude Code, Antigravity CLI, Jcode and OMP in the current folder, inside tmux, and take the options of `claude`, `agy`, `jcode` and `omp` (`aim agy` passes `--no-server` unless `--server` is given, so each session stays inside tmux). Only agents in tmux can be opened from `aim` and controlled from other devices. To always use them, add these lines to your shell's configuration. `make install` reminds you if one is missing:

```sh
alias claude='aim claude'
alias agy='aim agy'
alias jcode='aim jcode'
alias omp='aim omp'
```

Scripts and commands such as `claude -p`, `claude mcp`, `agy -p`, `agy models`, `jcode run`, `jcode model list`, `omp -p` and `omp models` still run without tmux.

### Switch between agents

The tmux status bar shows a tab for each agent that runs in tmux. Click a tab to switch to that agent. The title of the open agent scrolls if it is long.

Click **All** at the right to choose from all agents, in a popup with the same grouped list as `aim`. `Esc` closes it.

### Return from an agent

To return from an agent, click **Back** at the left of the tmux status bar, or press your tmux prefix and `d` (`Ctrl+b d` by default). If you run `aim` itself inside tmux, use **Back**: the prefix and `d` would detach you from tmux.

What opening does depends on the agent:

- **Running in tmux:** shows it.
- **Running in the background:** shows it in a new tmux session, see below.
- **Ended:** resumes the conversation in a new tmux session.
- **Running outside tmux:** offers a copy of the conversation, because a running program cannot be moved into tmux. The original keeps running.

For Jcode the last one shows the same session in a new tmux session, with `jcode --resume <id>`, because the session runs in Jcode's server. The terminal that started it keeps working.

### Send an agent to the background

`/background` in Claude Code ends the session and continues it as a copy, which runs without a terminal. `aim` shows the copy in place of the original, with the same title and group. The same goes for agents that you start with `claude --bg`.

Open the agent to show it in tmux again, with `claude attach`. Until then it has no preview, and other devices cannot control it. Closing that view, for example with `Ctrl+z`, does not stop the agent. **Stop** does.

### Jira tickets

An agent that works on a Jira ticket can register with its key:

```sh
aim register --ticket PROJ-123 --title "Fix login timeout"
```

The ticket becomes the group, so all agents on one ticket are together. A group that you chose by hand stays.

### Scan the QR code of an agent

A QR code with the command that resumes an agent, such as `claude --resume <id>` or `jcode --resume <id>`, opens that agent. Its ID alone works too. You can make one with any QR code program, for example to put it on a note or a ticket. Press `y` in `aim` to copy the ID.

Run `aim scan`, or press `c` in `aim`, and hold the code up to the camera. This only works on macOS. The first time, macOS asks whether your terminal may use the camera. Inside tmux, that is the terminal where the tmux server started.

This also works for agents that `aim` does not know yet, such as those from before you installed its hooks. If Claude Code still has the conversation, `aim` adds it to the list and opens it. Otherwise it tells you that the agent does not exist.

### Extension: printed cards with `tprint`

`tprint` is a separate program that prints cards for tasks, with the QR code of the agent. If it is on your `PATH`, `aim` uses it. Otherwise `aim` does not print cards or mention them to agents. After you install `tprint`, run `make skills` again, which then also teaches agents to use it.

- `aim` asks agents to register with their Jira ticket, and has `tprint` print a card for each new ticket.
- Without a Jira ticket, nothing is printed. If you ask the agent for a card, it runs `tprint task --project <group>`, which creates a personal project with a key such as `PSNL-1` and prints its card.

To use a program of your own, name it `tprint`. For a ticket, `aim` runs `tprint task --key <key> --summary <title> --agent <Claude|Antigravity|Jcode|OMP> --session <id> [--note <text>]`, each time that an agent registers with it. The program has to skip tickets that it already printed. To make its cards work with `aim scan`, see [above](#scan-the-qr-code-of-an-agent).

### Commits in jj repositories

In a repository of [jj](https://jj-vcs.dev), each commit of an agent can name the agent that made it:

```
Fix login timeout

Agent-Id: e4bb5b55-bf34-4526-a5cf-4a043b9b875f
```

`aim history` opens the agents behind the commits, see below. `claude --resume <id>` also continues that conversation. A commit that several agents changed has several IDs. Subagents use the ID of the agent that started them.

The hooks give jj the ID, in `JJ_OP_USERNAME`, so `jj op log` shows it too. To get it into the commits, add this to your jj configuration (`jj config edit --user`). It needs jj 0.48 or newer:

```toml
# Commits only the hunks in the patch file $OWN_HUNKS and leaves the rest in the working copy.
[merge-tools.own-hunks]
program = "sh"
edit-args = ["-c", '''
set -e
patch=$(realpath "$OWN_HUNKS")
find "$2" -mindepth 1 -delete
cp -a "$1/." "$2/"
chmod -R u+w "$2"
cd "$2"
git apply --recount "$patch"
''', "own-hunks", "$left", "$right"]

# Only for agents.
[[--scope]]
--when.environments = ["JJ_OP_USERNAME"]

[--scope.templates]
commit_trailers = '"Agent-Id: " ++ config("operation.username").as_string() ++ "\n"'

# Agents may change commits of other agents, but not yours (without an ID) or pushed ones.
[--scope.revset-aliases]
"immutable_heads()" = '''
builtin_immutable_heads() | remote_bookmarks()
| (~description(exact:"") ~ description(regex:"(?m)^Agent-Id: ") ~ root())
'''
```

Agents in the same folder share its uncommitted changes. So that each one commits only its own, a hook stops these commands and tells the agent what to do instead:

- `git commit`, which leaves out the ID
- `jj commit`, `squash`, `split`, `absorb` and `describe` when they take all changes in the folder. Agents have to name their files. For a file that others changed too, they use `--tool own-hunks` with a patch of their own hunks
- `--ignore-immutable`
- Commits by subagents. The agent that started them commits

This is a reminder for agents that forget, not a barrier. Repositories without jj are left alone, and so are git worktrees.

### Open the agent behind a commit

Run `aim history` in the folder of a jj repository, or press `H` on one of its agents in `aim`. It shows all commits, and for the selected one its agents, message, files and the changes in them. A long title scrolls while it is selected.

The commits are at the left and the details at the right. `h` and `l` go from one to the other. These work in both:

| Key | Action |
| --- | --- |
| `h` / `l` | Go to the commits / the details. `Enter` on a commit also goes to its details |
| `o` | Open the agent that made the commit. If several agents changed it, choose one. The last editor is first |
| `j` / `k`, `g` / `G`, `Ctrl+d` / `Ctrl+u` | Select a commit, or move through the lines of the details. A mark at the left shows the line, and the name of a file is highlighted |
| `Ctrl+f` / `Ctrl+b` | Scroll the details by a page |
| `s` or `/` | Search messages, authors, bookmarks, IDs of commits and titles of agents |
| `y` | Copy the ID of the agent |
| `q` | Quit |

These work in the details:

| Key | Action |
| --- | --- |
| `Enter` on an agent | Open that agent. Double-clicking it does the same |
| `J` / `K` | Go to the next / previous file |
| `Enter`, `Tab` or `Space` on a file | Fold or unfold it, on its name or anywhere in its changes. Clicking the name does the same |
| `z` | Fold all files, or unfold them if they all are |

An agent opens as it does from `aim`, and **Back** returns to the history. You get the conversation as it is now, not as it was at the commit.

Commits without an ID are dim, such as yours. If an agent changed a commit but its ID is missing there, `aim` can still find it in the log of jj, on the computer where the agent ran.

The conversation must be on this computer. Claude Code deletes conversations after 30 days, unless you change `cleanupPeriodDays` in its settings. After `/background`, older commits open the copy that continues the conversation.

## Commands

```
aim                    Open the TUI
aim scan               Scan the QR code of an agent and open that agent (macOS)
aim history            Show the commits of the jj repository in this folder, and open the agents behind them
aim list               Print all agents
aim groups             Print existing groups
aim claude [...]       Start Claude Code in tmux. Takes the options of Claude Code
aim agy [...]          Start Antigravity CLI in tmux. Takes the options of agy
aim jcode [...]        Start Jcode in tmux. Takes the options of jcode
aim omp [...]          Start OMP in tmux. Takes the options of omp
aim start              Start the web server in the background, and at every login
aim stop               Stop it, and no longer start it at login
aim restart            Stop it and start it again
aim status             Show whether it is running
aim logs               Show its last messages
aim serve [--host <IP address>] [--port <number>]
                       Start the web server in this terminal
aim pair [--host <name or IP address>] [--port <number>]
                       Show a QR code that lets an app on another device control the agents
aim devices            Print the paired devices
aim unpair <number>    Lock out a device
aim register --title <text> [--ticket <key>] [--group <name>] [--summary <text>] [--session <id>]
aim hooks install [claude|agy|jcode|omp] [--yes]
                       Add hooks to Claude Code, Antigravity, Jcode and/or OMP
aim hooks uninstall [claude|agy|jcode|omp] [--yes]
                       Remove them
```

## Control the agents from other devices

A web server lets other devices show and control the agents, for example a dashboard on a tablet. `make install` sets it up as a systemd user service, or on macOS as a launchd agent. It is off until you start it:

```sh
aim start      # start the server in the background, and at every login
aim stop       # stop it, and no longer start it at login
aim restart    # stop it and start it again
aim status     # show whether it is running
aim logs       # show its last messages. Add -f to follow them
```

The server starts at every login after `aim start`, until you run `aim stop`. `aim restart` does not change this. After a crash it starts again. It stops when you log out. Stopping it does not stop the agents.

The server looks for `claude` in the `PATH` of the shell where you ran `make install`. Run that again if `claude` moves to another folder.

If the computer has a firewall, allow TCP port 6969, for example with `sudo ufw allow 6969/tcp`.

To run the server in the terminal instead, use `aim serve`, or `make serve` to run your latest code without installing it. Both use the same port as the service, so run `aim stop` first.

### Pair a device

Each device needs to be paired once. Run this in a terminal:

```sh
aim pair
```

It starts the server if needed and shows a QR code. Scan it in the app, or paste the link below it there. The code then disappears, and the app shows a number of 6 digits. If the terminal shows the same number, answer `y`.

The code works once, for 5 minutes, and only while `aim pair` runs. Do not show it to others.

`aim devices` lists the paired devices with their numbers. `aim unpair <number>` locks one out from its next request, for example after you lose it.

The QR code contains the address of the computer in the local network, followed by its Tailscale address when Tailscale is connected and the server answers there. If the local network address changes, pair again, or use `aim pair --host my-pc.local` to put a name in the code instead.

The app tries the local network address first, then Tailscale. A computer that is paired stays paired when it switches between them: requests use whichever address answers, and the app remembers it in the background.

If you used a version with `aim secret`, pair your devices again. The old secret does not work any more, so you can delete `~/.local/share/aim/secret`.

### Write an app for it

**The link.** The QR code contains `aim://pair?server=<host:port>&key=<fingerprint>&code=<code>&hostname=<hostname>`. The fingerprint is the SHA-256 hash of the server's public key (its `SubjectPublicKeyInfo`), in base64url without padding. When Tailscale is connected on the computer, the link also has `tailscale=<host:port>`, which is the computer's Tailscale address (100.64.0.0/10). An app should try `server` first and `tailscale` when nothing answers there. The key and the link are the same for both addresses, so a device that is paired over one address needs no new pairing over the other. `hostname` is the computer's hostname, to show as the default name of the computer when the user has not chosen one.

**The connection.** The server only speaks HTTPS, with TLS 1.2 or newer and a certificate that it signed itself. On **every** connection, compare the public key in the certificate with the fingerprint, and send nothing if they differ. Ignore the name and dates in the certificate. An app that skips this check is open to anyone in the network.

**Pairing.** Send `POST /api/pair` with `{"code":"…","name":"Pixel 9"}`. The answer is `{"secret":"…"}`, with 32 bytes in hexadecimal. A code that is wrong, used or expired gives status 403. Do not send it twice.

Calculate HMAC-SHA256 of the text `aim pair` with the secret. Read the first 4 bytes as a big-endian number, and show the remainder after dividing by 1,000,000 with 6 digits. Until the user agrees in the terminal, signed requests give status 403. After a refusal they give 401.

**Each other request** needs these headers:

- `aim-time`: seconds since 1970. It may differ by 60 seconds from the clock of the computer.
- `aim-nonce`: 16 to 64 random characters, new for each request
- `aim-signature`: HMAC-SHA256 with the secret, in lowercase hexadecimal, of these lines, joined by `\n` and without one at the end:
  1. The method, such as `GET`
  2. The path with its query, exactly as sent
  3. The IP address that the device uses to reach the computer, as bytes in lowercase hexadecimal: `192.168.0.20` is `c0a80014`
  4. `aim-time`
  5. `aim-nonce`
  6. SHA-256 of the body, in lowercase hexadecimal, also when the body is empty

For example, with the secret `000102030405060708090a0b0c0d0e0f101112131415161718191a1b1c1d1e1f`, this text:

```
POST
/api/agents/stop
c0a80014
1798020000
00112233445566778899aabbccddeeff
945b8598389f04a2fef4e52f80313c4d23abbf6271f40ff7a5fb8d8b2e88abf4
```

gives `e324b4ac6c381ac6dd1a230d11a6295818409a6591d386f8e707be5401c8cc6e`. The body is `{"interrupt":true}`, and the number for pairing is `131 096`.

Status 401 means `wrong time` or `not a paired device`. The second one also appears when the address in the signature is not the one that the server sees, for example through a VPN.

### `GET /api/agents`

This returns the agents, newest first:

```json
{"agents":[{"id":"…","title":"Fix login timeout","group":"login","summary":"Token expiry check is wrong","status":"working","shell":true,"program":"Claude Code","resume_command":"claude --resume …","folder":"~/shop","controllable":true,"open_with":"none","created":1798020000,"updated":1798020600}],"alternate":"100.x.y.z:6969","hostname":"Ivan-Wijaya.local"}
```

- `status` is `starting`, `working`, `needs_input`, `idle` or `ended`.
- `shell` is true while the agent runs a shell command, also one in the background. An idle agent can have one.
- `id` is the session ID (Claude Code, Antigravity conversation ID, Jcode session ID or OMP session ID). `resume_command` continues the session, and only works in its `folder`. For a Claude Code agent in the background it is `claude attach …`.
- `open_with` says how to get a terminal for an agent that has none: `resume`, `fork` or `none`.
- `controllable` is true for an agent in tmux. The screen and input addresses only work for those.
- `created` and `updated` are in seconds since 1970.
- `title` is empty for an agent that did not register, because its title is the start of its prompt. This list never contains prompts.
- `alternate` is the Tailscale address of the computer (`100.64.0.0/10`), or empty when Tailscale is not connected. An app that already knows the computer keeps it as a fallback address, so it can switch to Tailscale without pairing again.
- `hostname` is the hostname of the computer, such as `Ivan-Wijaya.local`. An app can show it as the default name of the computer.

### `POST /api/agents`

This starts a new agent in tmux, in the folder that you send as `{"folder":"~/shop"}` (optionally add `"program":"agy"`, `"jcode"` or `"omp"`; defaults to `"claude"`). The path must start with `/` or `~`. The answer is the ID of the agent, as `{"id":"…"}`. If the folder does not exist or cannot be used, the answer is status 404. Do not repeat a request that got no answer, because it may have started an agent.

### `GET /api/folders?path=<path>`

This lists the subfolders of a folder, so that the user can pick one for a new agent:

```json
{"path":"~/Source","parent":"~","folders":["dashboard","shop"]}
```

- The path must start with `/` or `~`. Encode it like a form value: a space is `+` or `%20`, and a plus sign is `%2B`. Without a path, this lists the home folder.
- `parent` is `null` for `/`.
- `folders` has names, sorted, without hidden folders and files.
- If the folder does not exist, the answer is status 404 with `no such folder`. An older `aim` without this address answers 404 with `not found`. If `aim` may not read the folder, the status is 403.

### `POST /api/folders`

This creates the folder that you send as `{"folder":"~/Source/shop"}`, with the missing folders above it. The path must start with `/` or `~`. If the folder is there already, nothing changes, so you can repeat the request. The answer is the same as for `GET`. If `aim` may not create the folder, the status is 403. If a file is in the way, it is 409.

### `GET /api/agents/<id>/screen`

This returns the terminal of the agent, with ANSI colors and up to 300 earlier lines, as `{"screen":"…","version":"…"}`. The version changes with the visible text.

### `POST /api/agents/<id>/input`

This types into the agent. Send one of these:

- `{"text":"Add a test"}` types the text and presses Enter. If the text does not show up, `aim` does not press Enter and answers with status 409.
- `{"key":"escape"}` presses a key: `enter`, `escape`, `up`, `down`, `left`, `right`, `tab`, `shift_tab`, `ctrl_c` or a digit. `enter` and the digits can approve what an agent asks, so they also need the `version` of the screen that the user saw. If the screen has changed since, the answer is status 409.

### `POST /api/agents/<id>/resume`

This continues an ended agent in a new tmux session, like opening it in `aim`. For an agent that is already in tmux it does nothing. For a Claude Code agent in the background it opens a view in tmux. For one that runs in another terminal, the answer is status 409.

### `POST /api/agents/<id>/fork`

This opens a copy of the conversation of a Claude Code agent in tmux and answers with `{"id":"…"}` of the copy. The original keeps running. Use it when `open_with` is `fork`, which means the agent runs in another terminal.

### `POST /api/agents/<id>/stop`

This stops an agent, also one outside tmux or in the background. If that may interrupt its work, `aim` does not stop it and answers with status 409. Ask the user, then send `{"interrupt":true}` to stop it anyway.

### `POST /api/agents/stop`

This stops all agents, except those whose work it may interrupt. It returns how many it stopped, left running and could not stop, as `{"stopped":2,"busy":1,"failed":0}`. Send `{"interrupt":true}` to stop the busy ones too.

### Security

A paired device can run commands on your computer through an agent, so only pair your own.

- **Nobody in the network can listen in or pretend to be the computer.** The connection is encrypted, and the app knows the key of the computer from the QR code. This depends on the app checking that key.
- **The secret of a device is only sent once**, while pairing. After that, the app signs each request. A signature only fits one request, from one IP address, for up to a minute on either side of its time. Within that time, the server would accept an exact copy.
- **The computer keeps the secrets** in `~/.local/share/aim/aim.db`, and its own key in `tls-key.pem` next to it. Keep both out of shared backups. To replace the key, delete the file, run `aim restart` and pair your devices again.
- **Not covered:** programs that already run as you on the computer, or that control the device.

Use `make install HOST=127.0.0.1` to keep the server on this computer. `PORT` changes the port. Give the same options on every update.

## How it works

- **Registration:** hooks remind each agent to run `aim register` when it gets a task. The agent uses the name of its project as the group. An agent that you start in the folder of the selected agent begins in the same group. Sessions that do not register are titled with their first prompt and grouped by similar wording within the same folder.
- **Status:** Claude Code, Antigravity, Jcode and OMP hooks report when an agent is working, needs input, is idle or has ended. Jcode has no needs-input signal yet.
- **tmux:** agents run in your normal tmux server with your own config. `aim` changes no config files. Its sessions have their own status bar, and use a separate key table, so global bindings such as `Ctrl+h` reach the agent and still work everywhere else.
- **Server-wide tmux settings:** for keys such as `Shift+Enter`, `aim` turns on `extended-keys` and may add an entry to `terminal-features`. tmux has no per-session version of these. They last until the tmux server stops.

## Your data

Titles, summaries, folders, the first prompt of each session, and the secrets of paired devices are stored unencrypted in `~/.local/share/aim/aim.db`, in a folder that only you can read. `aim` sends nothing over the network, unless you start its web server. Set `AIM_DATA_DIR` to use another folder.

## Uninstall

```sh
aim hooks uninstall
aim stop
rm ~/.local/bin/aim
rm -rf ~/.claude/skills/aim ~/.claude/skills/aim-tprint ~/.gemini/config/skills/aim ~/.gemini/config/skills/aim-tprint ~/.jcode/skills/aim ~/.jcode/skills/aim-tprint ~/.omp/agent/skills/aim ~/.omp/agent/skills/aim-tprint ~/.local/share/aim
```

Then remove the service. On Linux:

```sh
rm ~/.local/share/systemd/user/aim.service
```

On macOS:

```sh
rm -r ~/Library/Application\ Support/aim
rm ~/Library/Logs/aim.log
```

## License

This project is licensed under the [Elastic License 2.0](LICENSE).
