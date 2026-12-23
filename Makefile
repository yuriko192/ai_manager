PREFIX ?= $(HOME)/.local
CLAUDE_DIR ?= $(if $(CLAUDE_CONFIG_DIR),$(CLAUDE_CONFIG_DIR),$(HOME)/.claude)

.PHONY: build run install skills

build:
	zig build

run: build
	./zig-out/bin/aim

install:
	zig build --release=safe
	install -Dm755 zig-out/bin/aim $(DESTDIR)$(PREFIX)/bin/aim

skills:
	install -Dm644 skills/aim/SKILL.md $(CLAUDE_DIR)/skills/aim/SKILL.md
