PREFIX ?= $(HOME)/.local
CLAUDE_DIR ?= $(if $(CLAUDE_CONFIG_DIR),$(CLAUDE_CONFIG_DIR),$(HOME)/.claude)

.PHONY: build run install service skills

build:
	zig build

run: build
	./zig-out/bin/aim

install:
	zig build --release=safe
	install -Dm755 zig-out/bin/aim $(DESTDIR)$(PREFIX)/bin/aim

# Installs or updates the systemd service for `aim serve`. A running service restarts, so that it uses the new version.
service:
	mkdir -p "$(PREFIX)/share/systemd/user"
	sed 's|@APP@|$(PREFIX)/bin/aim|' scripts/aim.service > "$(PREFIX)/share/systemd/user/aim.service"
	systemctl --user daemon-reload
	systemctl --user try-restart aim

skills:
	install -Dm644 skills/aim/SKILL.md $(CLAUDE_DIR)/skills/aim/SKILL.md
