# fernwerk — build without Xcode (Command Line Tools only)
VERSION ?= $(eval VERSION := $(shell scripts/version.sh))$(VERSION)

.PHONY: test test-asan build coverage format lint clean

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

clean:
	swift package clean
	rm -rf dist
