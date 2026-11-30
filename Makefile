EXEC     := dbVoiceAnywhere
CONFIG   := debug

## Build products live OUTSIDE this directory, for the same reason the .app does.
##
## ~/Desktop is iCloud/file-provider synced, and the provider mutates files inside
## .build while the compiler is using them — producing "input file was modified during
## the build" on random object files, and occasionally a wedged swift-frontend stuck at
## 0% CPU. Moving the scratch path to ~/Library/Caches (never synced) removes the race.
SCRATCH  := $(HOME)/Library/Caches/dbVoiceAnywhereBuild/scratch
BUILD    := $(SCRATCH)/$(CONFIG)/$(EXEC)

## The bundle is assembled and signed OUTSIDE this directory on purpose.
##
## This tree lives under ~/Desktop, which is iCloud/file-provider synced. The provider
## stamps com.apple.FinderInfo onto files inside an .app faster than we can strip them,
## and codesign hard-refuses anything carrying them ("resource fork, Finder information,
## or similar detritus not allowed"). `xattr -cr` immediately before signing is not enough
## — the provider re-stamps in between. Staging in ~/Library/Caches sidesteps it entirely.
STAGE    := $(HOME)/Library/Caches/dbVoiceAnywhereBuild
APPNAME  := dbVoiceAnywhere.app
BUNDLE   := $(STAGE)/$(APPNAME)
CONTENTS := $(BUNDLE)/Contents

## The macOS 27 SDK declares SwiftUI's @State as an external macro, but the
## SwiftUIMacros plugin it needs is shipped inside Xcode and not with the
## CommandLineTools. On a CommandLineTools-only install the default SDK therefore
## cannot compile any SwiftUI view at all — the build dies with
##
##     external macro implementation type 'SwiftUIMacros.StateMacro' could not be found
##
## Falling back to the newest installed SDK where @State is still a property wrapper
## keeps `make` working without Xcode. When the plugin is present (an Xcode toolchain),
## the default SDK is used untouched.
SWIFT_PLUGINS := $(shell xcrun -f swift | sed 's|/bin/swift$$|/lib/swift/host/plugins|')
SDK           := $(shell xcrun --show-sdk-path)
ifeq ($(wildcard $(SWIFT_PLUGINS)/libSwiftUIMacros.dylib),)
SDK := $(shell for sdk in $$(ls -d /Library/Developer/CommandLineTools/SDKs/MacOSX[0-9]*.sdk 2>/dev/null); do \
         module="$$sdk/System/Library/Frameworks/SwiftUICore.framework/Versions/A/Modules/SwiftUICore.swiftmodule"; \
         if [ -d "$$module" ] && ! grep -rqs 'type: "StateMacro"' "$$module"; then echo "$$sdk"; fi; \
       done | sort -V | tail -1)
## Swift Testing's `@Test` macro plugin also lives outside the default search path once a
## fallback SDK is forced, so point the compiler at it explicitly.
TESTFLAG := $(if $(wildcard $(SWIFT_PLUGINS)/testing/libTestingMacros.dylib), \
              -Xswiftc -plugin-path -Xswiftc "$(SWIFT_PLUGINS)/testing")
endif
SDKFLAG       := $(if $(SDK),--sdk "$(SDK)")

## TCC keys the Accessibility grant to the code signature, so an ad-hoc signature — which
## changes on every build — makes the user re-grant after every `make`. Signing with a
## stable identity keeps it constant and the grant sticky. A Developer ID is first choice;
## failing that, any valid codesigning identity (a local self-signed cert is enough — TCC
## only needs the requirement to be stable, not Apple-trusted); ad-hoc only as a last
## resort, because its requirement is the cdhash and it breaks on the next build.
SIGN_ID := $(shell security find-identity -v -p codesigning 2>/dev/null \
             | grep "Developer ID Application" | head -1 | sed -E 's/.*"(.*)".*/\1/')
ifeq ($(strip $(SIGN_ID)),)
SIGN_ID := $(shell security find-identity -v -p codesigning 2>/dev/null \
             | grep '"' | head -1 | sed -E 's/.*"(.*)".*/\1/')
endif
ifeq ($(strip $(SIGN_ID)),)
SIGN_ID := -
endif

.PHONY: all build test app run install clean icon release

all: app

build:
	swift build -c $(CONFIG) --scratch-path "$(SCRATCH)" $(SDKFLAG)

## `swift test` builds every target in the package, including the SwiftUI app, so it
## needs the same $(SDKFLAG) workaround as `build`. Prefer this over a bare `swift test`.
test:
	swift test -c $(CONFIG) --scratch-path "$(SCRATCH)" $(SDKFLAG) $(TESTFLAG)

## Regenerates AppIcon.icns from Tools/makeicon.swift. Not a dependency of `app` — the
## icon rarely changes and rendering 10 PNGs on every build is wasted time.
icon:
	@swift Tools/makeicon.swift
	@iconutil -c icns Resources/AppIcon.iconset -o Resources/AppIcon.icns
	@echo "wrote Resources/AppIcon.icns"

## Assemble a real .app bundle. TCC (microphone + Accessibility) keys on bundle identity
## and code signature, so the raw SwiftPM binary can't be used directly.
app: build
	@rm -rf "$(BUNDLE)"
	@mkdir -p "$(CONTENTS)/MacOS" "$(CONTENTS)/Resources"
	@cp $(BUILD) "$(CONTENTS)/MacOS/$(EXEC)"
	@cp Resources/Info.plist "$(CONTENTS)/Info.plist"
	@if [ -f Resources/AppIcon.icns ]; then cp Resources/AppIcon.icns "$(CONTENTS)/Resources/"; fi
	@# The photo rotation behind the dictation HUD. Optional — the HUD falls back to plain
	@# material if the folder is absent, so a missing file is not a build failure.
	@if [ -d Resources/DailyPhoto ]; then cp -R Resources/DailyPhoto "$(CONTENTS)/Resources/"; fi
	@printf 'APPL????' > "$(CONTENTS)/PkgInfo"
	@# Belt and braces: the staging dir isn't synced, but the copied binary can still carry
	@# xattrs inherited from the synced .build directory.
	@xattr -cr "$(BUNDLE)"
	@codesign --force --sign "$(SIGN_ID)" \
		--entitlements Resources/$(EXEC).entitlements \
		--options runtime \
		--timestamp=none \
		"$(BUNDLE)"
	@echo "built $(BUNDLE)  [signed: $(SIGN_ID)]"

## Only ever targets the dbVoiceAnywhere executable — never the separate `murmur` app.
run: app
	@pkill -x $(EXEC) 2>/dev/null || true
	@open "$(BUNDLE)"

## Ad-hoc signatures change on every rebuild, which resets the Accessibility grant.
## Installing to /Applications keeps the path stable and makes re-granting a one-click fix.
install: app
	@pkill -x $(EXEC) 2>/dev/null || true
	@# $(BUNDLE) is an absolute staging path — the destination must use $(APPNAME) alone.
	@rm -rf "/Applications/$(APPNAME)"
	@cp -R "$(BUNDLE)" "/Applications/$(APPNAME)"
	@open "/Applications/$(APPNAME)"
	@echo "installed to /Applications/$(APPNAME)"

clean:
	@rm -rf .build "$(STAGE)" "$(SCRATCH)"

# Publish THE release: one per app (tag r<commits>-<sha>), created FIRST and then every
# older release deleted, so .../releases/latest/download/<zip> never 404s mid-release.
# Rule: run after every change pushed to main (AGENTS.md). Built + signed HERE with the
# stable cert, so other Macs keep their privacy grants across updates
# (~/.dotfiles apps/apps-update.sh installs it).
release:
	@git diff --quiet HEAD || { echo "release: commit your changes first"; exit 1; }
	@git push -q origin HEAD
	@$(MAKE) --no-print-directory app
	@rm -f "$(STAGE)/dbVoiceAnywhere.zip" && ditto -c -k --norsrc --keepParent "$(BUNDLE)" "$(STAGE)/dbVoiceAnywhere.zip"
	@tag="r$$(git rev-list --count HEAD)-$$(git rev-parse --short HEAD)"; \
	  if gh release view "$$tag" >/dev/null 2>&1; then gh release upload "$$tag" "$(STAGE)/dbVoiceAnywhere.zip" --clobber; else \
	  gh release create "$$tag" "$(STAGE)/dbVoiceAnywhere.zip" --target "$$(git rev-parse HEAD)" --latest \
	    --title "dbVoiceAnywhere $$(git rev-parse --short HEAD)" \
	    --notes "Built $$(date '+%Y-%m-%d %H:%M %Z') from $$(git rev-parse HEAD). Install/update: apps-update (~/.dotfiles)."; fi && \
	  for t in $$(gh release list --limit 100 --json tagName -q '.[].tagName'); do [ "$$t" = "$$tag" ] || gh release delete "$$t" -y --cleanup-tag; done
	@echo "released dbVoiceAnywhere $$(git rev-parse --short HEAD)"
