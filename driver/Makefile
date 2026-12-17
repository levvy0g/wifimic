# Universal (x86_64 + arm64) AirMic.driver bundle.
BUNDLE  := build/AirMic.driver
ARCHS   := -arch x86_64 -arch arm64
CFLAGS  := -std=c11 -O2 -Wall -Wextra -mmacosx-version-min=10.13 $(ARCHS)
LDFLAGS := -bundle -framework CoreAudio -framework CoreFoundation
# Signing identity: "-" = ad-hoc. Pass SIGN="Developer ID Application: ..." for distribution.
SIGN    ?= -

.PHONY: all test clean
all: $(BUNDLE)

$(BUNDLE): AirMic.c Info.plist
	rm -rf $@ && mkdir -p $@/Contents/MacOS
	cp Info.plist $@/Contents/Info.plist
	clang $(CFLAGS) $(LDFLAGS) -o $@/Contents/MacOS/AirMic AirMic.c
	codesign --force --sign "$(SIGN)" $(if $(filter-out -,$(SIGN)),--options runtime --timestamp) $@

build/test_driver: test_driver.c
	@mkdir -p build
	clang -std=c11 -O1 -Wall -framework CoreAudio -framework CoreFoundation -o $@ test_driver.c

test: $(BUNDLE) build/test_driver
	./build/test_driver $(BUNDLE)/Contents/MacOS/AirMic

clean:
	rm -rf build
