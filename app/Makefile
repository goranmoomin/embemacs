# app/Makefile --- build the embemacs blocking host driver.

EMACS     := $(abspath $(CURDIR)/../emacs)
SRC       := $(EMACS)/src
DYLIB     := $(SRC)/libemacs.dylib

BUILD     := $(CURDIR)/build
APP       := embemacs.app
APPDIR    := $(CURDIR)/$(APP)
CONTENTS  := $(APPDIR)/Contents
MACOS     := $(CONTENTS)/MacOS
RESOURCES := $(CONTENTS)/Resources

DRIVER    := embemacs_driver
DRIVER_BIN := $(BUILD)/$(DRIVER)

CC        ?= cc
CFLAGS    := -fobjc-arc -I$(SRC) -Wall -Wextra -g
LDFLAGS   := -framework AppKit -framework Foundation \
             -rpath @executable_path

.PHONY: all bundle driver pdmp links clean run

all: bundle

$(BUILD):
	@mkdir -p $@

$(BUILD)/%.o: %.m | $(BUILD)
	$(CC) $(CFLAGS) -c $< -o $@

$(DRIVER_BIN): $(BUILD)/$(DRIVER).o $(DYLIB)
	$(CC) $(CFLAGS) -o $@ $(BUILD)/$(DRIVER).o $(DYLIB) $(LDFLAGS)

driver: $(DRIVER_BIN)

bundle: $(DRIVER_BIN) $(BUILD)/$(DRIVER).pdmp
	@rm -rf $(APPDIR)
	@mkdir -p $(MACOS) $(RESOURCES)
	@echo "  COPY  $(DRIVER) + libemacs.dylib + $(DRIVER).pdmp -> MacOS/"
	@cp $(DRIVER_BIN) $(MACOS)/$(DRIVER)
	@cp $(DYLIB) $(MACOS)/libemacs.dylib
	@cp $(BUILD)/$(DRIVER).pdmp $(MACOS)/$(DRIVER).pdmp
	@echo "  COPY  lisp/ etc/ -> Resources/"
	@cp -R $(EMACS)/lisp $(RESOURCES)/lisp
	@cp -R $(EMACS)/etc  $(RESOURCES)/etc
	@echo "  WRITE Info.plist"
	@printf '%s\n' \
	    '<?xml version="1.0" encoding="UTF-8"?>' \
	    '<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">' \
	    '<plist version="1.0"><dict>' \
	    '  <key>CFBundleExecutable</key><string>$(DRIVER)</string>' \
	    '  <key>CFBundleIdentifier</key><string>dev.embemacs</string>' \
	    '  <key>CFBundleName</key><string>embemacs</string>' \
	    '  <key>CFBundlePackageType</key><string>APPL</string>' \
	    '  <key>LSMinimumSystemVersion</key><string>11.0</string>' \
	    '  <key>NSHighResolutionCapable</key><true/>' \
	    '  <key>EmacsExecutable</key><string>Contents/MacOS/$(DRIVER)</string>' \
	    '</dict></plist>' > $(CONTENTS)/Info.plist
	@echo "Built $(APPDIR)"

pdmp: $(BUILD)/$(DRIVER).pdmp

links:
	@ln -sfn ../emacs/etc etc
	@ln -sfn ../emacs/lisp lisp
	@ln -sfn ../emacs/lib-src lib-src

$(BUILD)/$(DRIVER).pdmp: $(DRIVER_BIN) $(DYLIB) | links
	@mkdir -p $(BUILD)
	@echo "  COPY  libemacs.dylib -> build/"
	@cp $(DYLIB) $(BUILD)/libemacs.dylib
	@echo "  COPY  $(DRIVER) -> build/emacs (loadup add-name-to-file workaround)"
	@cp $(DRIVER_BIN) $(BUILD)/emacs
	@echo "  SIGN  copied dylib + emacs workaround copy"
	@codesign -s - -f $(BUILD)/libemacs.dylib $(BUILD)/emacs
	@echo "  DUMP  $(DRIVER).pdmp"
	@cd $(BUILD) && rm -f *.pdmp && \
	    DYLD_LIBRARY_PATH=. LC_ALL=C ./emacs --temacs=pdump --batch -l loadup
	@mv $(BUILD)/emacs.pdmp $(BUILD)/$(DRIVER).pdmp
	@rm -f $(BUILD)/emacs $(BUILD)/emacs-*

run: bundle
	@echo "Launching $(APPDIR) ..."
	@$(MACOS)/$(DRIVER)

clean:
	rm -rf $(APPDIR) $(BUILD)
