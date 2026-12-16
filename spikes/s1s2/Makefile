# Spike S1/S2/S3 (throwaway). Builds with the Command Line Tools only.
APP  := build/FernwerkSpike.app
EXT  := $(APP)/Contents/PlugIns/SpikeProvider.appex
SIGN := codesign --force --timestamp --options runtime --sign "Developer ID Application: Thomas Schreck (BZ2FAUGS9B)"
SWIFTC := swiftc -O -swift-version 5 -target arm64-apple-macos27.0

app:
	rm -rf build && mkdir -p $(APP)/Contents/MacOS $(APP)/Contents/Library/LaunchAgents $(EXT)/Contents/MacOS
	$(SWIFTC) -parse-as-library -module-name FernwerkSpike Shared.swift App.swift -o $(APP)/Contents/MacOS/FernwerkSpike
	$(SWIFTC) -parse-as-library -module-name SpikeAgent Shared.swift Agent.swift -o $(APP)/Contents/MacOS/spike-agent
	$(SWIFTC) -parse-as-library -application-extension -module-name SpikeProvider Shared.swift Ext.swift \
		-Xlinker -e -Xlinker _NSExtensionMain -o $(EXT)/Contents/MacOS/SpikeProvider
	cp App-Info.plist $(APP)/Contents/Info.plist
	cp Ext-Info.plist $(EXT)/Contents/Info.plist
	cp agent.plist $(APP)/Contents/Library/LaunchAgents/de.schreck-thomas.fernwerk.spike.agent.plist
	$(SIGN) --entitlements ext.entitlements $(EXT)
	$(SIGN) --entitlements group.entitlements -i de.schreck-thomas.fernwerk.spike.agent $(APP)/Contents/MacOS/spike-agent
	$(SIGN) --entitlements group.entitlements $(APP)
	codesign --verify --deep --strict $(APP) && echo "→ $(APP)"
