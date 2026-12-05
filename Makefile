PREFIX ?= $(HOME)/.local
# macOS remembers privacy grants per code signature. Ad-hoc signatures change on
# every build, so each rebuild asks again; sign with a stable identity to avoid it.
SIGN_IDENTITY ?= -
BUNDLE_ID := io.github.kanywst.consig

# With only the Command Line Tools (no Xcode), Swift Testing lives outside the
# default search paths; the generated test runner needs them too.
CLT_DEV := /Library/Developer/CommandLineTools/Library/Developer
ifneq ($(wildcard $(CLT_DEV)/Frameworks/Testing.framework),)
ifeq ($(wildcard /Applications/Xcode.app),)
TEST_FLAGS := -Xswiftc -F -Xswiftc $(CLT_DEV)/Frameworks \
	-Xlinker -rpath -Xlinker $(CLT_DEV)/Frameworks -Xlinker -rpath -Xlinker $(CLT_DEV)/usr/lib
endif
endif

.PHONY: build release install test clean

build:
	swift build

test:
	swift test $(TEST_FLAGS)

# The Info.plist is linked in with -sectcreate, which SwiftPM does not track.
.build/release/consig: Support/Info.plist
	rm -f .build/release/consig

# Hardened runtime: no injected libraries or debugger attach into the process
# that holds the microphone and system audio grants.
release: .build/release/consig
	swift build -c release
	codesign --force --sign "$(SIGN_IDENTITY)" --identifier $(BUNDLE_ID) \
		--options runtime --entitlements Support/consig.entitlements .build/release/consig

install: release
	install -d $(PREFIX)/bin
	install .build/release/consig $(PREFIX)/bin/consig

clean:
	rm -rf .build
