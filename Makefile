SHELL := /bin/bash
APP_NAME := LiveWallpaper
DIST_DIR := dist
APP_BUNDLE := $(DIST_DIR)/$(APP_NAME).app
INSTALL_APP := /Applications/$(APP_NAME).app
VERSION ?= $(shell git describe --tags --always --dirty 2>/dev/null || echo "dev")

.PHONY: help test test-ci lint build install run package hooks clean

help:
	@echo "LiveWallpaper targets:"
	@echo "  make lint     - Run SwiftLint strictly on Sources/"
	@echo "  make test     - Run Python + Swift tests (including local library decode if present)"
	@echo "  make test-ci  - Run self-contained Python + Swift tests (no local files required)"
	@echo "  make build    - Build & codesign $(APP_BUNDLE)"
	@echo "  make install  - Build & install $(INSTALL_APP)"
	@echo "  make run      - Restart $(INSTALL_APP)"
	@echo "  make package  - Create $(DIST_DIR)/$(APP_NAME)-$(VERSION)-macos-arm64.zip + SHA256SUMS.txt"
	@echo "  make hooks    - Enable repo git hooks (.githooks)"
	@echo "  make clean    - Remove $(DIST_DIR) and temporary artifacts"

lint:
	@command -v swiftlint >/dev/null 2>&1 || { echo "swiftlint is not installed"; exit 1; }
	swiftlint lint --strict Sources

test:
	./test.sh

test-ci:
	CI=true ./test.sh --ci

build:
	mkdir -p $(DIST_DIR)
	APP_DIR="$(APP_BUNDLE)" SKIP_LSREGISTER=1 ./build.sh

install:
	./build.sh

run:
	pkill -x $(APP_NAME) || true
	open -a "$(INSTALL_APP)"

package: build
	ditto -c -k --sequesterRsrc --keepParent "$(APP_BUNDLE)" "$(DIST_DIR)/$(APP_NAME)-$(VERSION)-macos-arm64.zip"
	(cd $(DIST_DIR) && shasum -a 256 "$(APP_NAME)-$(VERSION)-macos-arm64.zip" > SHA256SUMS.txt)
	@ls -lh "$(DIST_DIR)/$(APP_NAME)-$(VERSION)-macos-arm64.zip" "$(DIST_DIR)/SHA256SUMS.txt"

hooks:
	git config core.hooksPath .githooks
	@echo "Git hooks enabled at .githooks"

clean:
	rm -rf $(DIST_DIR) .swiftlint.cache
	find . -name "__pycache__" -type d -prune -exec rm -rf {} +
