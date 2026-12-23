PREFIX ?= $(HOME)/.local

.PHONY: build run install

build:
	zig build

run: build
	./zig-out/bin/aim

install:
	zig build --release=safe
	install -Dm755 zig-out/bin/aim $(DESTDIR)$(PREFIX)/bin/aim
