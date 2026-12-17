# fernwerk — build without Xcode (Command Line Tools only)
VERSION ?= $(eval VERSION := $(shell scripts/version.sh))$(VERSION)
BUILD   ?= 1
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

.PHONY: test test-asan build coverage format lint clean app install-app check-sign dist

test:
	swift test

# Tests under the Address Sanitizer (the siblings' required check).
test-asan:
	swift test --sanitize=address

build:
	swift build -c release

coverage:
	swift test --enable-code-coverage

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
	mkdir -p $(MACOS) $(APP)/Contents/Helpers $(APP)/Contents/Library/LaunchAgents $(APP)/Contents/Resources
	cp Resources/Info.plist $(APP)/Contents/Info.plist
	/usr/libexec/PlistBuddy -c "Set :CFBundleShortVersionString $(VERSION)" -c "Set :CFBundleVersion $(BUILD)" $(APP)/Contents/Info.plist
	cp Resources/de.schreck-thomas.fernwerk.daemon.plist $(APP)/Contents/Library/LaunchAgents/
	cp $(REL)/FernwerkApp $(MACOS)/Fernwerk
	cp $(REL)/fernwerkd $(REL)/fernwerk-sftp $(MACOS)/
	# Not in MacOS/: "fernwerk" and "Fernwerk" are one name on APFS (D18).
	cp $(REL)/fernwerk $(APP)/Contents/Helpers/
	$(MAKE) provider
	$(CODESIGN) -i de.schreck-thomas.fernwerk.sftp $(MACOS)/fernwerk-sftp
	$(CODESIGN) -i de.schreck-thomas.fernwerk.cli $(APP)/Contents/Helpers/fernwerk
	$(CODESIGN) -i de.schreck-thomas.fernwerk.daemon --entitlements Resources/daemon.entitlements $(MACOS)/fernwerkd
	@if [ -d $(EXT) ]; then $(CODESIGN) --entitlements Resources/provider.entitlements $(EXT); fi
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
	rm -rf $(INSTALL_DIR)/Fernwerk.app
	ditto $(APP) $(INSTALL_DIR)/Fernwerk.app
	# Replacing the bundle unregisters the extension; register it again.
	pluginkit -a $(INSTALL_DIR)/Fernwerk.app/Contents/PlugIns/FernwerkProvider.appex
	open $(INSTALL_DIR)/Fernwerk.app
	-launchctl kickstart -k gui/$$(id -u)/de.schreck-thomas.fernwerk.daemon

# Release artifacts (plan 13): the app notarized and stapled before packing,
# then ZIP and DMG (signed, notarized, stapled) and SHA256SUMS. CI with the
# protected release environment follows once the GitHub repository exists.
dist: app
	@test -n "$(NOTARIZE)" || { echo 'make dist: set NOTARY_PROFILE (notarytool keychain profile)'; exit 2; }
	rm -rf .build/dist && mkdir -p .build/dist/dmg
	rm -f dist/Fernwerk-*.dmg dist/Fernwerk-*.zip dist/SHA256SUMS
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

clean:
	swift package clean
	rm -rf dist
