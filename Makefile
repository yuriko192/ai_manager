PREFIX ?= $(HOME)/.local
HOST ?= 0.0.0.0
PORT ?= 6969
CLAUDE_DIR ?= $(if $(CLAUDE_CONFIG_DIR),$(CLAUDE_CONFIG_DIR),$(HOME)/.claude)
AGY_CONFIG_DIR ?= $(HOME)/.gemini/config
JCODE_DIR ?= $(HOME)/.jcode
OMP_DIR ?= $(if $(PI_CODING_AGENT_DIR),$(PI_CODING_AGENT_DIR),$(HOME)/.omp/agent)
OS := $(shell uname)
PLIST = $(DESTDIR)$(HOME)/Library/Application Support/aim/aim.plist

.PHONY: build run serve install install-bin install-service-Linux install-service-Darwin skills

build:
	zig build

run: build
	./zig-out/bin/aim

# Runs the web server in this terminal.
serve:
	zig build run -- serve --host "$(HOST)" --port "$(PORT)"

# Installs the `aim` command and its service, or updates them. The server starts only when it was already running.
install: install-bin install-service-$(OS)
	@scripts/check-alias.sh

install-bin:
	zig build --release=safe
	mkdir -p "$(DESTDIR)$(PREFIX)/bin"
	install -m 755 zig-out/bin/aim "$(DESTDIR)$(PREFIX)/bin/aim"

install-service-Linux: install-bin
	mkdir -p "$(DESTDIR)$(PREFIX)/share/systemd/user"
	sed -e 's|@APP@|$(PREFIX)/bin/aim|' -e 's|@HOST@|$(HOST)|' -e 's|@PORT@|$(PORT)|' \
		-e 's|@PATH@|$(subst %,%%,$(PATH))|' \
		scripts/aim.service > "$(DESTDIR)$(PREFIX)/share/systemd/user/aim.service"
	systemctl --user daemon-reload
	if systemctl --user --quiet is-active aim; then "$(PREFIX)/bin/aim" restart; fi

install-service-Darwin: install-bin
	mkdir -p "$(DESTDIR)$(HOME)/Library/Application Support/aim" "$(DESTDIR)$(HOME)/Library/Logs"
	install -m 644 scripts/aim.plist "$(PLIST)"
	plutil -insert ProgramArguments.0 -string "$(PREFIX)/bin/aim" "$(PLIST)"
	plutil -insert ProgramArguments.3 -string "$(HOST)" "$(PLIST)"
	plutil -insert ProgramArguments.5 -string "$(PORT)" "$(PLIST)"
	plutil -replace EnvironmentVariables.PATH -string "$$PATH" "$(PLIST)"
	plutil -replace EnvironmentVariables.LANG -string "$${LANG:-en_US.UTF-8}" "$(PLIST)"
	plutil -replace StandardOutPath -string "$(HOME)/Library/Logs/aim.log" "$(PLIST)"
	plutil -replace StandardErrorPath -string "$(HOME)/Library/Logs/aim.log" "$(PLIST)"
	if "$(PREFIX)/bin/aim" status | grep -q '^Running'; then "$(PREFIX)/bin/aim" restart; fi

skills:
	mkdir -p "$(CLAUDE_DIR)/skills/aim"
	install -m 644 skills/aim/SKILL.md "$(CLAUDE_DIR)/skills/aim/SKILL.md"
	mkdir -p "$(AGY_CONFIG_DIR)/skills/aim"
	install -m 644 skills/aim/SKILL.md "$(AGY_CONFIG_DIR)/skills/aim/SKILL.md"
	mkdir -p "$(JCODE_DIR)/skills/aim"
	install -m 644 skills/aim/SKILL.md "$(JCODE_DIR)/skills/aim/SKILL.md"
	mkdir -p "$(OMP_DIR)/skills/aim"
	install -m 644 skills/aim/SKILL.md "$(OMP_DIR)/skills/aim/SKILL.md"
# Only for users of tprint, which is optional.
	if command -v tprint >/dev/null; then \
		mkdir -p "$(CLAUDE_DIR)/skills/aim-tprint" "$(AGY_CONFIG_DIR)/skills/aim-tprint" "$(JCODE_DIR)/skills/aim-tprint" "$(OMP_DIR)/skills/aim-tprint" && \
		install -m 644 skills/aim-tprint/SKILL.md "$(CLAUDE_DIR)/skills/aim-tprint/SKILL.md" && \
		install -m 644 skills/aim-tprint/SKILL.md "$(AGY_CONFIG_DIR)/skills/aim-tprint/SKILL.md" && \
		install -m 644 skills/aim-tprint/SKILL.md "$(JCODE_DIR)/skills/aim-tprint/SKILL.md" && \
		install -m 644 skills/aim-tprint/SKILL.md "$(OMP_DIR)/skills/aim-tprint/SKILL.md"; \
	fi
