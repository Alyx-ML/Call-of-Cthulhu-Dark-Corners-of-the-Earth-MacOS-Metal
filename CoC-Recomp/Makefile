# Call of Cthulhu: Dark Corners of the Earth on Recomp-Framework (win32 target: PE32 i386 -> C -> arm64).
#   ln -s "../Engine/CoCMainWin32.exe" orig.exe
#   make app
FW        = ../Recomp-Framework
GAME_EXE  = orig.exe
APP_NAME  = CoCDCoTE
APP_FILE  = Call of Cthulhu DCoTE
APP_DISPLAY = Call of Cthulhu: Dark Corners of the Earth
APP_SHORT = Call of Cthulhu
BUNDLE_ID = com.nightsight.cocdcote-recomp
GAME_SRC  = game.c enhance.c pad.c launcher.m
PATCHES   = patches.txt
# the Direct3D 9 shaders of the game (make test-shaders)
SHADER_DIR = ../Resources/PC/SHADERS
# MTSR temporal super resolution (the Anti-Aliasing settings MTSR ...): the MTSR package of github.com/Alyx-ML/MTU
MTSR_DIR  = MTSR
# the oldest macOS of the app (LSMinimumSystemVersion, the compile target of the runtime and of the game code)
MACOS_MIN = 26.0
# SDL3 (gamepad input, pad.c): linked from SDL3_PREFIX and bundled in Contents/Frameworks; the binary loads the
# bundled copy (@rpath = @executable_path/../Frameworks, win32.mk)
SDL3_PREFIX ?= /opt/homebrew
SDL3_LIB  = $(SDL3_PREFIX)/lib/libSDL3.0.dylib
LDLIBS    = -L$(SDL3_PREFIX)/lib -lSDL3
POSTLINK  = install_name_tool -change "$$(otool -D $(SDL3_LIB) | tail -1)" @rpath/libSDL3.0.dylib $@ && codesign --force --sign - $@
APP_FLAGS = --lib $(SDL3_LIB) --resource "$(SDL3_PREFIX)/opt/sdl3/LICENSE.txt=licenses/SDL3-zlib.txt"
# the app icon: the 256 x 256 icon of the GOG release in the game folder (the icon of the exe has only 48 x 48)
APP_ICON = $(GAME_DIR)/goggame-1189711155.ico
include $(FW)/win32/win32.mk

# the game folder of the build (it contains Engine/CoCMainWin32.exe and the GOG icon, APP_ICON). The default is the
# folder this project is in. The app does not keep this path: the player chooses the game folder in the launcher.
GAME_DIR ?= $(CURDIR)/..
$(BUILD)/game/pad.o: CFLAGS += -I$(SDL3_PREFIX)/include

# Development: `make app` also puts the game bundle of this build where the app keeps the result of its first-start
# setup (Converted/<conversion ID>/game.bundle in the data folder of game.c). The app on the development Mac then
# starts the game with no setup. The release zip has no game code; a player's app makes the bundle on the first Play.
DEV_DATA = $(HOME)/Library/Application Support/CoCDCoTE-recomp
app: dev-bundle
dev-bundle: $(BUILD)/game.bundle $(BUILD)/conv_id
	d="$(DEV_DATA)/Converted/$$(cat $(BUILD)/conv_id)" && mkdir -p "$$d" && \
	    cp $(BUILD)/game.bundle "$$d/game.bundle.tmp" && mv "$$d/game.bundle.tmp" "$$d/game.bundle"
.PHONY: dev-bundle

# test-setup: the first start of a player and a later start, headless and muted, with an empty data folder. Each run
# makes a new home folder for these starts (build/test-home.XXXXXX, named in build/test-home.txt); the development
# data folder is not used, and the test deletes nothing.
#   1. The app sets up the game code from the game folder (convert.log: "convert: made"), loads it and creates
#      the Direct3D device ("[d3d9] device on").
#   2. The next start uses that game code. Before it, registry.txt gets the screen size of another display
#      (1000 x 700) and a line that is not a valid value, and Enhancements.cfg gets a line that is not a setting.
#      The app must set the screen size of the main display (the device and registry.txt have the same size, not
#      1000 x 700), skip the registry line and log the setting line.
# make test runs it after the tests of win32.mk.
TEST_APP  = $(BUILD)/$(APP_FILE).app/Contents/MacOS/$(APP_NAME)
TEST_WAIT = 300
TEST_DIRS = T="$$(cat $(BUILD)/test-home.txt)" && D="$$T/Library/Application Support/CoCDCoTE-recomp"
# $(call test_start,<log file>): starts the app and stops it with SIGTERM when the log has the device line, when the
# app ends or after TEST_WAIT seconds; fails without the device line, and when the app does not stop in 10 seconds
# after SIGTERM (then it gets SIGKILL)
define test_start
	$(TEST_DIRS) && { HOME="$$T" RT_HEADLESS=1 RT_MUTE=1 COCDCOTE_GAME_DIR="$(GAME_DIR)" "$(TEST_APP)" > "$(1)" 2>&1 & pid=$$!; \
	    i=0; while [ $$i -lt $(TEST_WAIT) ] && ! grep -q '^\[d3d9\] device on ' "$(1)" && kill -0 $$pid 2>/dev/null; do sleep 1; i=$$((i + 1)); done; \
	    kill $$pid 2>/dev/null; i=0; while [ $$i -lt 10 ] && kill -0 $$pid 2>/dev/null; do sleep 1; i=$$((i + 1)); done; \
	    if kill -0 $$pid 2>/dev/null; then kill -9 $$pid; wait $$pid; echo "test-setup: the app did not stop on SIGTERM"; exit 1; fi; \
	    wait $$pid; }; \
	    grep -q '^\[d3d9\] device on ' "$(1)" || { echo "test-setup: $(1) has no device line"; tail -5 "$(1)"; exit 1; }
endef
test-setup: app
	mktemp -d "$(CURDIR)/$(BUILD)/test-home.XXXXXX" > $(BUILD)/test-home.txt
	$(TEST_DIRS) && mkdir -p "$$D" && echo "test-setup: the home folder of the test is $$T"
	$(call test_start,$(BUILD)/test-setup-1.log)
	$(TEST_DIRS) && grep -q '^convert: made ' "$$D/convert.log" && test -f "$$D/Converted/$$(cat $(BUILD)/conv_id)/game.bundle" || \
	    { echo "test-setup: the first start did not make the game code"; exit 1; }
	$(TEST_DIRS) && r="$$D/registry.txt" && grep -q '	ScreenWidth	4	' "$$r" && \
	    sed -e 's/\(	ScreenWidth	4	\).*/\1e8030000/' -e 's/\(	ScreenHeight	4	\).*/\1bc020000/' "$$r" > "$$r.tmp" && \
	    printf 'HKEY_CURRENT_USER\\Software\\Test\tBroken\t4\tzz000000\n' >> "$$r.tmp" && mv "$$r.tmp" "$$r" && \
	    printf 'not_a_setting=1\n' > "$$D/Enhancements.cfg"
	$(call test_start,$(BUILD)/test-setup-2.log)
	l="$(BUILD)/test-setup-2.log" && ! grep -q '^setting up the game' "$$l" || { echo "test-setup: the second start set up the game again"; exit 1; }
	l="$(BUILD)/test-setup-2.log" && grep -q '^\[reg\] .* is not a valid value; the line is skipped' "$$l" && \
	    grep -q '^\[enh\] .*Enhancements.cfg line 1 is not a valid setting' "$$l" || { echo "test-setup: the damaged lines were not logged"; exit 1; }
	$(TEST_DIRS) && le() { printf '%d' "0x$$(printf '%s' "$$1" | sed 's/\(..\)\(..\)\(..\)\(..\)/\4\3\2\1/')"; } && \
	    w=$$(le "$$(awk -F'\t' '$$2 == "ScreenWidth" { print $$4 }' "$$D/registry.txt")") && \
	    h=$$(le "$$(awk -F'\t' '$$2 == "ScreenHeight" { print $$4 }' "$$D/registry.txt")") && \
	    d=$$(sed -n 's/^\[d3d9\] device on .*: \([0-9]*x[0-9]*\) format.*/\1/p' "$(BUILD)/test-setup-2.log" | head -1) && \
	    echo "test-setup: the registry has $${w}x$${h}, the device $$d" && \
	    [ "$${w}x$${h}" = "$$d" ] && [ "$$d" != 1000x700 ] || { echo "test-setup: the screen size of the main display was not set"; exit 1; }
	@echo "test-setup: the first start set up the game code; the second start used it, set the screen size and skipped the damaged lines"
test: test-setup
.PHONY: test-setup
