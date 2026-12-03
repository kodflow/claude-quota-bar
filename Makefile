APP := QuotaBar.app

.PHONY: build test app clean

build:
	swift build

test:
	swift test

# Assemble QuotaBar.app depuis le binaire release (macOS uniquement).
app:
	@test "$$(uname)" = Darwin || { echo "make app : macOS uniquement" >&2; exit 1; }
	swift build -c release
	rm -rf ./$(APP)
	mkdir -p $(APP)/Contents/MacOS $(APP)/Contents/Resources
	cp "$$(swift build -c release --show-bin-path)/QuotaBar" $(APP)/Contents/MacOS/QuotaBar
	cp Support/Info.plist $(APP)/Contents/Info.plist
	codesign --force --sign - $(APP)

clean:
	swift package clean
	rm -rf ./$(APP)
