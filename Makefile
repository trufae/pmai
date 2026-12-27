PROJECT = PocketMai.xcodeproj
SCHEME = PocketMai
CONFIG ?= Debug
DESTINATION ?= generic/platform=iOS Simulator
TEST_DESTINATION ?=
TEST_RESULT_BUNDLE ?= build/TestResults.xcresult
DERIVED_DATA ?= build/DerivedData
XCODE_PACKAGE_FLAGS ?= -skipPackagePluginValidation -skipPackageUpdates
# Command-line builds skip indexing and coverage. Keep the same settings for
# build, test and run so they can reuse compilation outputs.
XCODE_BUILD_FLAGS ?= -parallelizeTargets COMPILATION_CACHE_ENABLE_CACHING=YES COMPILER_INDEX_STORE_ENABLE=NO ENABLE_CODE_COVERAGE=NO
SWIFT ?= swift
PEBBLE ?= pebble
# The shared lockfile also pins Apple-only packages; fetch only the active graph.
SWIFT_BUILD_FLAGS ?= --disable-index-store --disable-prefetching
# Keep installs incremental and unoptimized, without generating debug information.
REPL_INSTALL_FLAGS = $(SWIFT_BUILD_FLAGS) -c debug -debug-info-format none
# A generic Simulator destination has no active device, so Xcode otherwise
# compiles both architectures even with ONLY_ACTIVE_ARCH enabled.
ifeq ($(CONFIG),Debug)
ifneq ($(findstring generic/platform=iOS Simulator,$(DESTINATION)),)
XCODE_ARCH_FLAGS ?= ARCHS=$(shell uname -m)
endif
endif
SUDO ?= sudo
ifeq ($(shell uname),Darwin)
STRIP ?= strip -x
else
STRIP ?= strip -s
endif
DEVICE ?=
BUNDLE_ID = io.github.trufae.mai
APP_BUNDLE ?=
MAC_APP ?= build/pmai.app
MAC_DMG ?= build/pmai.dmg
MAC_SIGN_IDENTITY ?= -
MAC_INSTALL_DIR ?= $(HOME)/Applications
BINDIR ?= $(HOME)/.local/bin

.PHONY: all build test list run uninstall repl repl-build repl-install repl-uninstall repl-musl themeeditor plugin-fixture fmt clean check-shared-tooling aitest-build
.PHONY: repl-metal-toolchain
.PHONY: android android-test android-kotlin android-kotlin-release pebble test-core test-unit test-cli
.PHONY: mac mac-dmg mac-install mac-run
.PHONY: gnome gnome-run
GNOME_JOBS ?= 1
GNOME_BUILD_FLAGS = --package-path MaiGNOME --scratch-path MaiCore/.build \
	--build-system native $(SWIFT_BUILD_FLAGS) -c debug -j $(GNOME_JOBS)
TEST_PROFILE ?= platform
TEST_ARGS ?=

all: build

mac:
	CONFIG='$(CONFIG)' SWIFT='$(SWIFT)' MAC_APP='$(MAC_APP)' MAC_SIGN_IDENTITY='$(MAC_SIGN_IDENTITY)' sh sys/build-mac-app.sh

# Distribution builds are optimized unless CONFIG is explicitly overridden.
mac-dmg: CONFIG = Release
mac-dmg: mac
	MAC_APP='$(MAC_APP)' MAC_DMG='$(MAC_DMG)' MAC_SIGN_IDENTITY='$(MAC_SIGN_IDENTITY)' sh sys/package-mac-dmg.sh

mac-install: mac
	mkdir -p '$(MAC_INSTALL_DIR)/pmai.app'
	rsync -a --delete '$(MAC_APP)/' '$(MAC_INSTALL_DIR)/pmai.app/'

mac-run: mac
	open '$(MAC_APP)'

gnome:
	$(SWIFT) build $(GNOME_BUILD_FLAGS) --product pmai-gnome

gnome-run: gnome
	"$$($(SWIFT) build $(GNOME_BUILD_FLAGS) --show-bin-path)/pmai-gnome" $(ARGS)

test-core:
	python3 test/run-tests.py core $(TEST_ARGS)

test-unit:
	python3 test/run-tests.py unit $(TEST_ARGS)

test-cli:
	python3 test/run-tests.py $(TEST_PROFILE) $(TEST_ARGS)

android:
	$(MAKE) -C PocketMaiAndroid

android-kotlin:
	$(MAKE) -C PocketMaiKotlin

android-kotlin-release:
	$(MAKE) -C PocketMaiKotlin release

android-test:
	$(MAKE) -C PocketMaiAndroid test

pebble:
	cd PebbleApp && $(PEBBLE) build

build:
	xcodebuild -project $(PROJECT) -scheme $(SCHEME) -configuration $(CONFIG) -destination '$(DESTINATION)' -derivedDataPath $(DERIVED_DATA) $(XCODE_PACKAGE_FLAGS) $(XCODE_BUILD_FLAGS) $(XCODE_ARCH_FLAGS) CODE_SIGNING_ALLOWED=NO build

# Keychain tests need the Simulator app identity. Ad hoc signing embeds it
# without requiring a development certificate on CI.
test:
	TEST_DESTINATION='$(TEST_DESTINATION)' TEST_RESULT_BUNDLE='$(TEST_RESULT_BUNDLE)' \
		bash test/run-ios-tests.sh -project '$(PROJECT)' -scheme '$(SCHEME)' \
		-configuration '$(CONFIG)' -derivedDataPath '$(DERIVED_DATA)' \
		$(XCODE_PACKAGE_FLAGS) $(XCODE_BUILD_FLAGS) CODE_SIGN_IDENTITY=-

list:
	xcrun devicectl list devices

# Builds, installs, and foreground-launches the app on the first connected iOS
# device. Pass DEVICE=<UDID> to choose a device, or APP_BUNDLE=<path> to skip
# the build and install a specific prebuilt app bundle.
run:
	@set -e; \
	device='$(DEVICE)'; \
	app_bundle='$(APP_BUNDLE)'; \
	if [ -z "$$device" ]; then \
		devices_json="$$(mktemp -t pocketmai-devices.XXXXXX)"; \
		trap 'rm -f "$$devices_json"' EXIT; \
		xcrun devicectl list devices --json-output "$$devices_json" >/dev/null; \
		device="$$(jq -r '.result.devices[] | select(.hardwareProperties.platform == "iOS") | .identifier' "$$devices_json" | head -n 1)"; \
	fi; \
	if [ -z "$$device" ] || [ "$$device" = "null" ]; then \
		echo "No connected iOS device found. Pass DEVICE=<UDID> to select one." >&2; \
		exit 1; \
	fi; \
	if [ -z "$$app_bundle" ]; then \
		xcodebuild -project '$(PROJECT)' -scheme '$(SCHEME)' -configuration '$(CONFIG)' \
			-destination "platform=iOS,id=$$device" -derivedDataPath '$(DERIVED_DATA)' \
			$(XCODE_PACKAGE_FLAGS) $(XCODE_BUILD_FLAGS) -allowProvisioningUpdates build; \
		app_bundle='$(DERIVED_DATA)/Build/Products/$(CONFIG)-iphoneos/$(SCHEME).app'; \
	fi; \
	if [ -z "$$app_bundle" ] || [ ! -d "$$app_bundle" ]; then \
		echo "No signed $(CONFIG) device build found at $$app_bundle." >&2; \
		exit 1; \
	fi; \
	xcrun devicectl device install app --device "$$device" "$$app_bundle"; \
	xcrun devicectl device process launch --terminate-existing --device "$$device" "$(BUNDLE_ID)"

uninstall:
	@set -e; \
	device='$(DEVICE)'; \
	if [ -z "$$device" ]; then \
		devices_json="$$(mktemp -t pocketmai-devices.XXXXXX)"; \
		trap 'rm -f "$$devices_json"' EXIT; \
		xcrun devicectl list devices --json-output "$$devices_json" >/dev/null; \
		device="$$(jq -r '.result.devices[] | select(.hardwareProperties.platform == "iOS") | .identifier' "$$devices_json" | head -n 1)"; \
	fi; \
	if [ -z "$$device" ] || [ "$$device" = "null" ]; then \
		echo "No connected iOS device found. Pass DEVICE=<UDID> to select one." >&2; \
		exit 1; \
	fi; \
	xcrun devicectl device uninstall app --device "$$device" "$(BUNDLE_ID)"

repl:
	$(MAKE) repl-build
	@set -a; \
	if [ -f ./env.sh ] \
		&& [ -z "$${PMAI_PROVIDER+x}$${MAI_PROVIDER+x}" ] \
		&& [ -z "$${PMAI_MODEL+x}$${MAI_MODEL+x}$${OPENAI_MODEL+x}" ] \
		&& [ -z "$${PMAI_BASE_URL+x}$${MAI_BASE_URL+x}$${OPENAI_BASE_URL+x}" ] \
		&& [ -z "$${PMAI_API_KEY+x}$${MAI_API_KEY+x}$${OPENAI_API_KEY+x}" ]; then \
		. ./env.sh; \
	fi; \
	$(SWIFT) run --package-path MaiCore $(SWIFT_BUILD_FLAGS) pmai $(ARGS)

themeeditor:
	$(SWIFT) run --package-path sys/theme-editor $(SWIFT_BUILD_FLAGS) ThemeEditor $(ARGS)

# Only native Apple silicon builds with MLX need to locate or install shaders.
ifeq ($(shell uname -sm),Darwin arm64)
ifeq ($(origin PMAI_NO_MLX),undefined)
REPL_METAL = 1
endif
endif

repl-metal-toolchain:
ifdef REPL_METAL
	@python3 sys/build-mlx-metal.py --ensure-toolchain
endif

repl-build: repl-metal-toolchain
	$(SWIFT) build --package-path MaiCore $(SWIFT_BUILD_FLAGS) --product pmai
ifdef REPL_METAL
	python3 sys/build-mlx-metal.py --bin-dir "$$($(SWIFT) build --package-path MaiCore $(SWIFT_BUILD_FLAGS) --show-bin-path)"
endif

repl-install: repl-metal-toolchain
	$(SWIFT) build --package-path MaiCore $(REPL_INSTALL_FLAGS) --product pmai
	@set -e; \
		bin_dir="$$($(SWIFT) build --package-path MaiCore $(REPL_INSTALL_FLAGS) --show-bin-path)"; \
		$(if $(REPL_METAL),python3 sys/build-mlx-metal.py --bin-dir "$$bin_dir";) \
		mkdir -p "$(BINDIR)"; \
		cp -f "$$bin_dir/pmai" "$(BINDIR)/pmai"; \
		$(if $(REPL_METAL),cp -f "$$bin_dir/mlx.metallib" "$(BINDIR)/mlx.metallib";) \
		chmod 755 "$(BINDIR)/pmai"; \
		$(STRIP) "$(BINDIR)/pmai"

repl-uninstall:
	rm -f "$(BINDIR)/pmai"

# Fully static Linux build that also runs on musl distributions such as
# Alpine. Needs the Swift Static Linux SDK matching the toolchain.
MUSL_ARCH ?= $(shell uname -m)
repl-musl:
	PMAI_NO_MLX=1 PMAI_FORWIROH_PLATFORM=native $(SWIFT) build --package-path MaiCore $(SWIFT_BUILD_FLAGS) -c release --product pmai \
		--swift-sdk $(MUSL_ARCH)-swift-linux-musl -Xswiftc -Osize

plugin-fixture:
	$(SWIFT) build --package-path MaiCore $(SWIFT_BUILD_FLAGS) --product MaiFixturePlugin

fmt:
	xcrun swift-format format -i -r PocketMai PocketMaiShare Shared SharedWidgetKit MaiCore/Sources MaiCore/Tests MaiCore/Package.swift

check-shared-tooling:
	test "$$(readlink aitest/Sources/aitest/AgentTooling.swift)" = "../../../Shared/AgentTooling.swift"

aitest-build: check-shared-tooling
	PMAI_TEST_PROFILE=core $(SWIFT) build --package-path aitest $(SWIFT_BUILD_FLAGS)

clean:
	xcodebuild -project $(PROJECT) -scheme $(SCHEME) -configuration $(CONFIG) -derivedDataPath $(DERIVED_DATA) clean
