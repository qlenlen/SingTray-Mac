APP_NAME := SingTray
CONFIGURATION ?= release
BUILD_DIR := .build/$(CONFIGURATION)
APP_DIR := $(BUILD_DIR)/$(APP_NAME).app
EXECUTABLE := $(BUILD_DIR)/$(APP_NAME)
HELPER := $(BUILD_DIR)/SingTrayHelper
ICONSET_DIR := Resources/$(APP_NAME).iconset
ICON_FILE := Resources/$(APP_NAME).icns
VERSION ?= $(shell git describe --tags --always --dirty 2>/dev/null || echo dev)
ARCH ?= arm64
DIST_DIR := dist
DMG_ROOT := $(DIST_DIR)/dmg-root
ZIP_PATH := $(DIST_DIR)/$(APP_NAME)-$(VERSION)-macos-$(ARCH).zip
DMG_PATH := $(DIST_DIR)/$(APP_NAME)-$(VERSION)-macos-$(ARCH).dmg

.PHONY: build run icon bundle codesign zip dmg dist clean

build:
	swift build -c $(CONFIGURATION)

run: build
	swift run $(APP_NAME)

icon:
	swift Scripts/GenerateAppIcon.swift "$(ICONSET_DIR)" "$(ICON_FILE)"

bundle: build icon
	rm -rf "$(APP_DIR)"
	mkdir -p "$(APP_DIR)/Contents/MacOS"
	mkdir -p "$(APP_DIR)/Contents/Resources"
	mkdir -p "$(APP_DIR)/Contents/Helpers"
	cp "$(EXECUTABLE)" "$(APP_DIR)/Contents/MacOS/$(APP_NAME)"
	cp "$(HELPER)" "$(APP_DIR)/Contents/Helpers/SingTrayHelper"
	cp "Resources/Info.plist" "$(APP_DIR)/Contents/Info.plist"
	cp "$(ICON_FILE)" "$(APP_DIR)/Contents/Resources/$(APP_NAME).icns"
	@echo "$(APP_DIR)"

codesign: bundle
	codesign --force --deep --sign - "$(APP_DIR)"

zip: codesign
	mkdir -p "$(DIST_DIR)"
	rm -f "$(ZIP_PATH)"
	ditto -c -k --keepParent "$(APP_DIR)" "$(ZIP_PATH)"
	@echo "$(ZIP_PATH)"

dmg: codesign
	mkdir -p "$(DIST_DIR)"
	rm -rf "$(DMG_ROOT)"
	mkdir -p "$(DMG_ROOT)"
	cp -R "$(APP_DIR)" "$(DMG_ROOT)/"
	ln -s /Applications "$(DMG_ROOT)/Applications"
	rm -f "$(DMG_PATH)"
	hdiutil create -volname "$(APP_NAME)" -srcfolder "$(DMG_ROOT)" -ov -format UDZO "$(DMG_PATH)"
	@echo "$(DMG_PATH)"

dist: zip dmg

clean:
	swift package clean
	rm -rf "$(DIST_DIR)" "$(ICONSET_DIR)" "$(ICON_FILE)"
