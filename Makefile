PREFIX ?= $(HOME)/.local
# macOS remembers privacy grants per code signature. Ad-hoc signatures change on
# every build, so each rebuild asks again; sign with a stable identity to avoid it.
SIGN_IDENTITY ?= -
BUNDLE_ID := io.github.kanywst.consigliere

.PHONY: build release install clean

build:
	swift build

# The Info.plist is linked in with -sectcreate, which SwiftPM does not track.
.build/release/consig: Support/Info.plist
	rm -f .build/release/consig

release: .build/release/consig
	swift build -c release
	codesign --force --sign "$(SIGN_IDENTITY)" --identifier $(BUNDLE_ID) .build/release/consig

install: release
	install -d $(PREFIX)/bin
	install .build/release/consig $(PREFIX)/bin/consig

clean:
	rm -rf .build
