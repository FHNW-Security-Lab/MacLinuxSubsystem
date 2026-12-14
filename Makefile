APP_NAME := MacLinuxSubsystem
APP_BUNDLE := build/$(APP_NAME).app
CLI_BIN := build/mls
GUEST_BIN := guest/bin/mlt-guestd
INSTALL_APP_DIR := /Applications
INSTALL_BIN_DIR := $(HOME)/.local/bin
RUNTIME_DIR := $(HOME)/Library/Application Support/MacLinuxSubsystem/runtime

.PHONY: all swift guest bundle sign install clean

all: guest bundle sign

guest:
	@mkdir -p guest/bin
	cd guest && GOOS=linux GOARCH=arm64 CGO_ENABLED=0 go build -trimpath -ldflags="-s -w" -o bin/mlt-guestd ./cmd/mlt-guestd
	@echo "Built static Linux ARM64 guest daemon: $(GUEST_BIN)"

swift:
	swift build -c release

bundle: swift guest
	@mkdir -p "$(APP_BUNDLE)/Contents/MacOS" "$(APP_BUNDLE)/Contents/Resources" build
	cp .build/release/MacLinuxTerminalHost "$(APP_BUNDLE)/Contents/MacOS/$(APP_NAME)"
	cp .build/release/mlt "$(APP_BUNDLE)/Contents/MacOS/mls"
	cp .build/release/mlt "$(APP_BUNDLE)/Contents/MacOS/mlt"
	cp .build/release/mlt "$(CLI_BIN)"
	cp "$(GUEST_BIN)" "$(APP_BUNDLE)/Contents/Resources/mlt-guestd"
	@if [ -f Resources/AppIcon.icns ]; then cp Resources/AppIcon.icns "$(APP_BUNDLE)/Contents/Resources/AppIcon.icns"; fi
	cp Resources/Info.plist "$(APP_BUNDLE)/Contents/Info.plist"

sign: bundle
	codesign --force --sign - --entitlements entitlements.plist "$(APP_BUNDLE)/Contents/MacOS/$(APP_NAME)"
	codesign --force --sign - "$(APP_BUNDLE)/Contents/MacOS/mls"
	codesign --force --sign - "$(APP_BUNDLE)/Contents/MacOS/mlt"
	codesign --force --sign - "$(CLI_BIN)"
	codesign --force --sign - --entitlements entitlements.plist "$(APP_BUNDLE)"
	@echo "Signed $(APP_BUNDLE) with com.apple.security.virtualization"

install: all
	@mkdir -p "$(INSTALL_APP_DIR)" "$(INSTALL_BIN_DIR)" "$(RUNTIME_DIR)"
	rm -rf "$(INSTALL_APP_DIR)/MacLinuxTerminal.app" "$(INSTALL_APP_DIR)/$(APP_NAME).app"
	cp -R "$(APP_BUNDLE)" "$(INSTALL_APP_DIR)/$(APP_NAME).app"
	ln -sf "$(INSTALL_APP_DIR)/$(APP_NAME).app/Contents/MacOS/mls" "$(INSTALL_BIN_DIR)/mls"
	ln -sf "$(INSTALL_APP_DIR)/$(APP_NAME).app/Contents/MacOS/mls" "$(INSTALL_BIN_DIR)/mlt"
	cp "$(GUEST_BIN)" "$(RUNTIME_DIR)/mlt-guestd"
	@echo "Installed $(INSTALL_APP_DIR)/$(APP_NAME).app and $(INSTALL_BIN_DIR)/mls (alias: mlt)"

clean:
	rm -rf .build build guest/bin
