---
name: aim
description: Register the task you are working on with the user's agent manager (aim), so they can find this session, see it grouped with similar work, and come back to it later. Use when you start a new task for the user, when the task changes to something different, or when its status is worth updating.
---

# Register your task with aim

`aim` is the user's agent manager. It lists every agent session, grouped by similar tasks. Your registration is what the user reads and searches.

## When to register

- When the user gives you a task that takes more than a quick answer. Register once, before you start.
- When the user moves to a different task. Register again; it replaces the earlier entry.
- When you finish, or learn something that changes the summary.

Do not register for greetings, quick questions or each small step. If you are a subagent, do not register.

## How to register

1. Run `aim groups` to see the existing groups, unless you were already shown them.
2. Register:

```
aim register --title "Fix login timeout" --group "auth" --summary "Token expiry check uses < instead of <="
```

- `--title`: the task in 3 to 8 words. Say what is being done, not which files.
- `--group`: reuse an existing group when the task is about the same feature, bug or area. Otherwise name the topic in 1 to 3 words, such as "login", and not the kind of work, such as "docs" or "bugfix". If you leave it out, aim picks a group.
- `--summary`: one sentence of context that the user would search for.

Run it as a command of its own. Joined to other commands with `;` or `&&`, it needs the user's permission.

Leave secrets, tokens and customer data out of all three fields.

The session is detected automatically. If the command is missing or fails, carry on with the task and do not retry.
