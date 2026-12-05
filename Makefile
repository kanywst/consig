PREFIX ?= $(HOME)/.local

.PHONY: build release install clean

build:
	swift build

release:
	swift build -c release

install: release
	install -d $(PREFIX)/bin
	install .build/release/consig $(PREFIX)/bin/consig

clean:
	rm -rf .build
