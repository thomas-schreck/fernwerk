# fernwerk — build without Xcode (Command Line Tools only)
VERSION ?= $(eval VERSION := $(shell scripts/version.sh))$(VERSION)
BUILD   ?= 1
# With uncommitted changes the commit is marked, so a build never claims to
# be a commit it is not (audit D6).
COMMIT  ?= $(shell git rev-parse --short HEAD 2>/dev/null)$(shell test -z "$$(git status --porcelain 2>/dev/null)" || echo -dirty)
# Only release builds update (UPDATES=1 with a rising BUILD number): any
# other build, build number 1, would be replaced by the first release.
UPDATES ?= 0
# The appcast with updates; CI writes it in a step of its own, the only one
# that gets the Sparkle key (APPCAST=0 there).
APPCAST ?= $(UPDATES)
# Sparkle (updates) from the resolved package; `make app` embeds it.
SPARKLE := .build/artifacts/sparkle/Sparkle/Sparkle.xcframework/macos-arm64_x86_64/Sparkle.framework
SPARKLE_B = $(APP)/Contents/Frameworks/Sparkle.framework/Versions/B
APP     := dist/Fernwerk.app
MACOS   := $(APP)/Contents/MacOS
EXT     := $(APP)/Contents/PlugIns/FernwerkProvider.appex
REL     := .build/release
# Every bundle build is signed with the Developer ID (plan 13): File
# Provider and the app group need the Team ID, and without ad-hoc builds no
# weaker code signing requirement exists anywhere. No default on purpose.
SIGN_ID ?=
CODESIGN = codesign --force --timestamp --options runtime --sign "$(SIGN_ID)"
INSTALL_DIR ?= $(HOME)/Applications
# Notarization (`make dist`): a notarytool keychain profile (NOTARY_PROFILE),
# or the App Store Connect API key in NOTARY_KEY_PATH, NOTARY_KEY_ID and
# NOTARY_ISSUER_ID. Without either, nothing is notarized (sibling copy).
NOTARY_PROFILE ?=
export NOTARY_PROFILE
NOTARIZE := $(if $(or $(NOTARY_PROFILE),$(NOTARY_KEY_PATH)),scripts/notarize.sh)

.PHONY: test test-asan build coverage format lint clean app install-app check-sign check-dist dist sbom icon

test:
	swift test

# Tests under the Address Sanitizer (the siblings' required check).
test-asan:
	swift test --sanitize=address

build:
	swift build -c release

# Line coverage per module (scripts/coverage.sh, also in the CI summary).
coverage:
	swift test --enable-code-coverage
	scripts/coverage.sh

# swift-format from the toolchain; config in .swift-format (siblings' copy).
SWIFT_FORMAT ?= swift format
FORMAT_PATHS := Package.swift Sources Tests
format:
	$(SWIFT_FORMAT) format --in-place --recursive --parallel $(FORMAT_PATHS)

lint:
	$(SWIFT_FORMAT) lint --strict --recursive --parallel $(FORMAT_PATHS)

check-sign:
	@test -n "$(SIGN_ID)" || { echo 'make app: set SIGN_ID="Developer ID Application: …" (no ad-hoc builds, plan 13)'; exit 2; }

# Inside out: helpers, extension, then the app. Each executable gets its own
# identifier; the XPC requirements (plan 8.1) check exactly these.
app: check-sign
	swift build -c release --product fernwerkd
	swift build -c release --product fernwerk-sftp
	swift build -c release --product fernwerk
	swift build -c release --product FernwerkApp
	rm -rf $(APP)
	# Packed artifacts of an earlier build do not belong to this one (audit D6).
	rm -f dist/Fernwerk-*.dmg dist/Fernwerk-*.zip dist/SHA256SUMS dist/appcast.xml
	mkdir -p $(MACOS) $(APP)/Contents/Helpers $(APP)/Contents/Library/LaunchAgents $(APP)/Contents/Resources
	cp Resources/Info.plist $(APP)/Contents/Info.plist
	/usr/libexec/PlistBuddy -c "Set :CFBundleShortVersionString $(VERSION)" -c "Set :CFBundleVersion $(BUILD)" \
		-c "Add :FernwerkCommit string $(COMMIT)" \
		-c "Add :FernwerkUpdates bool $(if $(filter 1,$(UPDATES)),true,false)" $(APP)/Contents/Info.plist
	cp Resources/de.schreck-thomas.fernwerk.daemon.plist $(APP)/Contents/Library/LaunchAgents/
	cp $(REL)/FernwerkApp $(MACOS)/Fernwerk
	cp $(REL)/fernwerkd $(REL)/fernwerk-sftp $(MACOS)/
	# Not in MacOS/: "fernwerk" and "Fernwerk" are one name on APFS (D18).
	cp $(REL)/fernwerk $(APP)/Contents/Helpers/
	cp LICENSE THIRD_PARTY_NOTICES.md Resources/AppIcon.icns $(APP)/Contents/Resources/
	$(MAKE) provider
	$(CODESIGN) -i de.schreck-thomas.fernwerk.sftp $(MACOS)/fernwerk-sftp
	$(CODESIGN) -i de.schreck-thomas.fernwerk.cli $(APP)/Contents/Helpers/fernwerk
	$(CODESIGN) -i de.schreck-thomas.fernwerk.daemon --entitlements Resources/daemon.entitlements $(MACOS)/fernwerkd
	@if [ -d $(EXT) ]; then $(CODESIGN) --entitlements Resources/provider.entitlements $(EXT); fi
	# Sparkle, re-signed inside out with the same Developer ID (so library
	# validation stays on); the downloader keeps its own entitlements.
	mkdir -p $(APP)/Contents/Frameworks
	ditto $(SPARKLE) $(APP)/Contents/Frameworks/Sparkle.framework
	$(CODESIGN) $(SPARKLE_B)/XPCServices/Installer.xpc
	$(CODESIGN) --preserve-metadata=entitlements $(SPARKLE_B)/XPCServices/Downloader.xpc
	$(CODESIGN) $(SPARKLE_B)/Autoupdate
	$(CODESIGN) $(SPARKLE_B)/Updater.app
	$(CODESIGN) $(APP)/Contents/Frameworks/Sparkle.framework
	$(CODESIGN) $(APP)
	codesign --verify --deep --strict $(APP)
	@echo "→ $(APP) $(VERSION)"

# The File Provider extension (M3): swiftc directly, as SwiftPM cannot build
# an app extension (D1).
provider:
	@if [ -d Sources/FernwerkProvider ]; then \
		mkdir -p $(EXT)/Contents/MacOS && \
		cp Resources/Provider-Info.plist $(EXT)/Contents/Info.plist && \
		/usr/libexec/PlistBuddy -c "Set :CFBundleShortVersionString $(VERSION)" -c "Set :CFBundleVersion $(BUILD)" $(EXT)/Contents/Info.plist && \
		swiftc -O -swift-version 6 -target arm64-apple-macos27.0 -parse-as-library -application-extension \
			-module-name FernwerkProvider Sources/FernwerkCore/*.swift Sources/FernwerkCore/Localization/*.swift \
			Sources/FernwerkProvider/*.swift -lsqlite3 \
			-Xlinker -e -Xlinker _NSExtensionMain -o $(EXT)/Contents/MacOS/FernwerkProvider; \
	fi

# Installs into ~/Applications and starts it through LaunchServices, which
# registers the agent (S2: a process started from a terminal is attributed
# to the terminal).
install-app: app
	mkdir -p $(INSTALL_DIR)
	# A running menu bar app would keep the old code; `open` does not restart it.
	-osascript -e 'quit app id "de.schreck-thomas.fernwerk"'
	rm -rf $(INSTALL_DIR)/Fernwerk.app
	ditto $(APP) $(INSTALL_DIR)/Fernwerk.app
	# Replacing the bundle unregisters the extension; register it again.
	pluginkit -a $(INSTALL_DIR)/Fernwerk.app/Contents/PlugIns/FernwerkProvider.appex
	open $(INSTALL_DIR)/Fernwerk.app
	-launchctl kickstart -k gui/$$(id -u)/de.schreck-thomas.fernwerk.daemon

# Release artifacts (plan 13): the app notarized and stapled before packing,
# then ZIP and DMG (signed, notarized, stapled) and SHA256SUMS. Releases are
# built by .github/workflows/release.yml in the protected release environment.
# Checked before anything is built. A release with updates is exactly its
# tag: nothing uncommitted, HEAD at v$(VERSION). Without UPDATES=1 the result
# is a trial build that never updates; do not publish it (audit D6).
check-dist:
	@test -n "$(NOTARIZE)" || { echo 'make dist: set NOTARY_PROFILE (notarytool keychain profile)'; exit 2; }
	@if [ "$(UPDATES)" = 1 ] && [ "$(BUILD)" = 1 ]; then echo 'make dist UPDATES=1: set BUILD above the last release (Sparkle compares it)'; exit 2; fi
	@if [ "$(UPDATES)" = 1 ]; then \
		test -z "$$(git status --porcelain)" || { echo 'make dist UPDATES=1: uncommitted changes'; exit 2; }; \
		test "$$(git describe --tags --exact-match 2>/dev/null)" = "v$(VERSION)" || { echo 'make dist UPDATES=1: HEAD is not tagged v$(VERSION)'; exit 2; }; \
	fi

dist: check-dist app
	rm -rf .build/dist && mkdir -p .build/dist/dmg
	rm -f dist/Fernwerk-*.dmg dist/Fernwerk-*.zip dist/SHA256SUMS dist/appcast.xml
	$(NOTARIZE) $(APP)
	ditto -c -k --keepParent $(APP) dist/Fernwerk-$(VERSION).zip
	cp -R $(APP) .build/dist/dmg/ && ln -s /Applications .build/dist/dmg/Applications
	hdiutil create -quiet -volname "Fernwerk $(VERSION)" -srcfolder .build/dist/dmg -ov -format UDZO dist/Fernwerk-$(VERSION).dmg
	codesign --force --sign "$(SIGN_ID)" --timestamp dist/Fernwerk-$(VERSION).dmg
	$(NOTARIZE) dist/Fernwerk-$(VERSION).dmg
	spctl --assess --type open --context context:primary-signature -v dist/Fernwerk-$(VERSION).dmg
	spctl --assess --type execute -v $(APP)
	cd dist && shasum -a 256 Fernwerk-$(VERSION).dmg Fernwerk-$(VERSION).zip > SHA256SUMS
	@cat dist/SHA256SUMS
	# Sparkle appcast for the release (attached as appcast.xml; SUFeedURL
	# reads releases/latest/download/appcast.xml).
	$(if $(filter 1,$(APPCAST)),scripts/appcast.sh "$(VERSION)" "$(BUILD)" dist/Fernwerk-$(VERSION).zip \
		"https://github.com/thomas-schreck/fernwerk/releases/download/v$(VERSION)/Fernwerk-$(VERSION).zip" dist/appcast.xml)

# SPDX SBOM of a release (dist/Fernwerk-$(VERSION).spdx.json).
sbom:
	mkdir -p dist
	scripts/sbom.py "$(VERSION)" -o dist/Fernwerk-$(VERSION).spdx.json

# App icon from Resources/icon/logo.swift (as in hexwerk); the result is
# committed, so `make app` does not need it.
icon:
	rm -rf .build/icon && mkdir -p .build/icon/AppIcon.iconset
	swiftc -O Resources/icon/logo.swift -o .build/icon/logo
	for s in 16 32 128 256 512; do \
		.build/icon/logo $$s .build/icon/AppIcon.iconset/icon_$${s}x$${s}.png; \
		.build/icon/logo $$((s*2)) .build/icon/AppIcon.iconset/icon_$${s}x$${s}@2x.png; \
	done
	iconutil -c icns .build/icon/AppIcon.iconset -o Resources/AppIcon.icns
	.build/icon/logo 192 Resources/icon/README-icon.png

clean:
	swift package clean
	rm -rf dist
