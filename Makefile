PREFIX ?= $(HOME)/.local
HOST ?= 0.0.0.0
PORT ?= 6969
CLAUDE_DIR ?= $(if $(CLAUDE_CONFIG_DIR),$(CLAUDE_CONFIG_DIR),$(HOME)/.claude)

.PHONY: build run serve install skills

build:
	zig build

run: build
	./zig-out/bin/aim

# Runs the web server in this terminal.
serve:
	zig build run -- serve --host "$(HOST)" --port "$(PORT)"

# Installs the `aim` command and its systemd service, or updates them. The server starts only when it was already
# running.
install:
	zig build --release=safe
	install -Dm755 zig-out/bin/aim "$(DESTDIR)$(PREFIX)/bin/aim"
	mkdir -p "$(DESTDIR)$(PREFIX)/share/systemd/user"
	sed -e 's|@APP@|$(PREFIX)/bin/aim|' -e 's|@HOST@|$(HOST)|' -e 's|@PORT@|$(PORT)|' \
		-e 's|@PATH@|$(subst %,%%,$(PATH))|' \
		scripts/aim.service > "$(DESTDIR)$(PREFIX)/share/systemd/user/aim.service"
	"$(PREFIX)/bin/aim" secret > /dev/null
	systemctl --user daemon-reload
	if systemctl --user --quiet is-active aim; then "$(PREFIX)/bin/aim" restart; fi

skills:
	install -Dm644 skills/aim/SKILL.md $(CLAUDE_DIR)/skills/aim/SKILL.md
