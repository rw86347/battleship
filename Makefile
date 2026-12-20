APP_NAME := Battleship Radar.app
BUILT_APP := build/$(APP_NAME)
INSTALLED_APP := /Applications/$(APP_NAME)

.PHONY: all build install clean

all: build

build:
	./build.sh

install: build
	rm -rf "$(INSTALLED_APP)"
	ditto "$(BUILT_APP)" "$(INSTALLED_APP)"
	codesign --verify --deep --strict "$(INSTALLED_APP)"
	@echo "installed $(INSTALLED_APP)"

clean:
	rm -rf build build-obj
