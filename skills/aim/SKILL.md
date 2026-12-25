---
name: aim
description: Register the task you are working on with the user's agent manager (aim), so they can find this session, see it grouped with similar work, and come back to it later. Use when you start or continue a Jira issue (a key like ABC-123 or an atlassian.net/browse/ URL), when you start a new task for the user, when the task changes to something different, or when its status is worth updating.
---

# Register your task with aim

`aim` is the user's agent manager. It lists every agent session, grouped by project. Your registration is what the user reads and searches.

## When to register

- When the user gives you a task that takes more than a quick answer. Register once, before you start.
- When the user moves to a different task. Register again; it replaces the earlier entry.
- When you finish, or learn something that changes the summary.

Do not register for greetings, quick questions or each small step. If you are a subagent, do not register.

## How to register

1. Run `aim groups` to see the existing groups, unless you were already shown them.
2. Register:

```
aim register --title "Fix login timeout" --group "web shop" --summary "Token expiry check uses < instead of <="
```

- `--title`: the task in 3 to 8 words. Say what is being done, not which files.
- `--group`: the name of the project that the task changes, in lowercase words, usually from its folder, such as "web shop" for `~/web_shop`. Not the feature or the kind of work. Reuse an existing group only when it is for the same project. Check its folders, because a similar title is not enough. If you leave it out, aim picks a group.
- `--summary`: one sentence of context that the user would search for.

Run it as a command of its own. Joined to other commands with `;` or `&&`, it needs the user's permission.

## Jira tickets

When the task is a Jira issue, pass its key and leave out `--group`, because the ticket is the group:

```
aim register --ticket PROJ-123 --title "Fix login timeout" --summary "Reproducing the timeout first"
```

- Use the real key, and a title based on the summary of the issue. Do not put the key in the title.
- If the user has `tprint`, this also prints a card for the ticket, once. Do not wait for it or check the printer.
- At milestones (cause found, fix in place, PR opened) and when you finish, register again with the same `--ticket` and `--title`, and a new `--summary`.
- Only when the user asks for the card again, run `tprint task --key PROJ-123 --summary "Fix login timeout" --agent <Claude|Antigravity> --force`.
- Only reading, summarizing or commenting on an issue is not working on it.

## Printing a card without a Jira ticket

Registering with `--group` prints nothing. Only when the user asks for a card, run:

```
tprint task --project "<group>" --summary "<title>" --note "<one or two sentences>" --agent <Claude|Antigravity>
```

- This creates a personal project with a key such as `PSNL-1` and prints its card. Tell the user the key.
- Use the group and title that you registered with. The note describes the task.
- A new title creates a new project. The same group and title print only once, unless you add `--force`.
- `PSNL` keys are not Jira issues. Never pass them to `--ticket`. Run `tprint project show PSNL-1` to see what one is about.
- Only when the user asks for an existing card again, run `tprint task --key PSNL-1 --agent <Claude|Antigravity> --force`.
- Only when the user says that it is finished, run `tprint project move PSNL-1 done`.

Leave secrets, tokens and customer data out of all fields.

The session is detected automatically. If the command is missing or fails, carry on with the task and do not retry.
