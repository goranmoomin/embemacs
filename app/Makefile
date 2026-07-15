# app/Makefile --- build the embemacs host drivers.
#
# Role of the two drivers:
#   embemacs_driver  = legacy blocking host (also the dump driver for pdump)
#   embemacs_host    = recommended fiber host (owns [NSApp run])

EMACS     := $(abspath $(CURDIR)/../emacs)
SRC       := $(EMACS)/src
DYLIB     := $(SRC)/libemacs.dylib

BUILD     := $(CURDIR)/build
APP       := embemacs.app
APPDIR    := $(CURDIR)/$(APP)
CONTENTS  := $(APPDIR)/Contents
MACOS     := $(CONTENTS)/MacOS
RESOURCES := $(CONTENTS)/Resources

# Binaries are named 1:1 with their sources:
#   embemacs_driver.m  ->  embemacs_driver   (blocking driver / dump driver)
#   embemacs_host.m    ->  embemacs_host     (fiber host)
# The pdump image each binary loads is <argv0-basename>.pdmp (see the
# pdump-discovery code in emacs.c), so the re-dumped images are named
# embemacs_driver.pdmp / embemacs_host.pdmp.
DRIVER    := embemacs_driver
HOST      := embemacs_host
HOSTAPP   := $(HOST).app
HOSTDIR   := $(CURDIR)/$(HOSTAPP)

# Magit as a native app: magit_host.m -> magit_host, bundled as Magit.app
# with the vendored packages and the bundled init from magit/init.el.
MAGIT     := magit_host
MAGITAPP  := Magit.app
MAGITDIR  := $(CURDIR)/$(MAGITAPP)
VENDOR    := $(CURDIR)/vendor/elpa

CC        ?= cc
CFLAGS    := -fobjc-arc -I$(SRC) -Wall -Wextra -g
# libemacs.dylib has install_name @rpath/libemacs.dylib; the binaries sit
# next to it in build/ (and in Contents/MacOS/ in the bundle), so a single
# @executable_path rpath resolves it.  No @loader_path/../Resources needed.
LDFLAGS   := -framework AppKit -framework Foundation \
             -rpath @executable_path

DRIVER_BIN := $(BUILD)/$(DRIVER)
HOST_BIN   := $(BUILD)/$(HOST)
MAGIT_BIN  := $(BUILD)/$(MAGIT)

.PHONY: all bundle host host_bundle driver magit magit_bundle vendor pdmp clean run

all: bundle host

$(BUILD):
	@mkdir -p $@

# All build outputs (.o and binaries) live in build/.
$(BUILD)/%.o: %.m | $(BUILD)
	$(CC) $(CFLAGS) -c $< -o $@

$(DRIVER_BIN): $(BUILD)/$(DRIVER).o $(DYLIB)
	$(CC) $(CFLAGS) -o $@ $(BUILD)/$(DRIVER).o $(DYLIB) $(LDFLAGS)

$(HOST_BIN): $(BUILD)/$(HOST).o $(DYLIB)
	$(CC) $(CFLAGS) -o $@ $(BUILD)/$(HOST).o $(DYLIB) $(LDFLAGS)

$(MAGIT_BIN): $(BUILD)/$(MAGIT).o $(DYLIB)
	$(CC) $(CFLAGS) -o $@ $(BUILD)/$(MAGIT).o $(DYLIB) $(LDFLAGS)

# Convenience aliases for the binaries.
driver: $(DRIVER_BIN)
host: $(HOST_BIN)
magit: $(MAGIT_BIN) $(BUILD)/$(MAGIT).pdmp

# Vendor magit and its dependencies into vendor/elpa with the standalone
# emacs (byte-compiled at install time by package.el).  Network access on
# first run; delete vendor/ to re-vendor.
vendor: $(VENDOR)
$(VENDOR):
	@$(MAKE) -C $(SRC) emacs.pdmp
	@echo "  ELPA  install magit -> vendor/elpa"
	@cd $(SRC) && ./emacs -Q --batch --eval \
	    "(progn (require 'package) \
	            (setq package-user-dir \"$(VENDOR)\") \
	            (add-to-list 'package-archives \
	                         '(\"nongnu\" . \"https://elpa.nongnu.org/nongnu/\")) \
	            (package-initialize) \
	            (package-refresh-contents) \
	            (package-install 'magit))"

# Shared recipe for the two .app bundles.  Args:
#   $(1) = bundle dir (APPDIR or HOSTDIR)
#   $(2) = executable name (DRIVER or HOST)
#   $(3) = CFBundleIdentifier
#   $(4) = CFBundleName
#   $(5) = extra Info.plist key line(s), quoted for printf, or empty
# The pdmp is named <exe>.pdmp so argv0-basename discovery finds it.
define make_bundle
	@rm -rf $(1)
	@mkdir -p $(1)/Contents/MacOS $(1)/Contents/Resources
	@echo "  COPY  $(2) + libemacs.dylib + $(2).pdmp -> MacOS/"
	@cp $(BUILD)/$(2) $(1)/Contents/MacOS/$(2)
	@cp $(DYLIB) $(1)/Contents/MacOS/libemacs.dylib
	@cp $(BUILD)/$(2).pdmp $(1)/Contents/MacOS/$(2).pdmp
	@echo "  COPY  lisp/ etc/ -> Resources/"
	@cp -R $(EMACS)/lisp $(1)/Contents/Resources/lisp
	@cp -R $(EMACS)/etc  $(1)/Contents/Resources/etc
	@echo "  WRITE Info.plist"
	@printf '%s\n' \
	    '<?xml version="1.0" encoding="UTF-8"?>' \
	    '<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">' \
	    '<plist version="1.0"><dict>' \
	    '  <key>CFBundleExecutable</key><string>$(2)</string>' \
	    '  <key>CFBundleIdentifier</key><string>$(3)</string>' \
	    '  <key>CFBundleName</key><string>$(4)</string>' \
	    '  <key>CFBundlePackageType</key><string>APPL</string>' \
	    '  <key>LSMinimumSystemVersion</key><string>11.0</string>' \
	    '  <key>NSHighResolutionCapable</key><true/>' \
	    $(5) \
	    '</dict></plist>' > $(1)/Contents/Info.plist
	@echo "Built $(1)"
endef

# Fiber-host bundle (.app).  Includes its re-dumped pdmp so the binary can
# discover it via argv0-basename.pdmp.
host_bundle: $(HOST_BIN) $(BUILD)/$(HOST).pdmp
	$(call make_bundle,$(HOSTDIR),$(HOST),dev.embemacs.host,embemacs host,)

# Magit.app: the fiber host magit_host plus the vendored packages, the
# bundled init, and emacsclient (for with-editor commit flows).  Declares
# a folder document type so repositories can be dropped on the app.
magit_bundle: $(MAGIT_BIN) $(BUILD)/$(MAGIT).pdmp $(VENDOR)
	@$(MAKE) -C $(EMACS)/lib-src emacsclient
	$(call make_bundle,$(MAGITDIR),$(MAGIT),dev.embemacs.magit,Magit,'  <key>CFBundleDocumentTypes</key><array><dict><key>LSItemContentTypes</key><array><string>public.folder</string></array><key>CFBundleTypeRole</key><string>Viewer</string></dict></array>')
	@echo "  COPY  magit-init.el elpa/ emacsclient"
	@cp magit/init.el $(MAGITDIR)/Contents/Resources/magit-init.el
	@cp -R $(VENDOR) $(MAGITDIR)/Contents/Resources/elpa
	@cp $(EMACS)/lib-src/emacsclient $(MAGITDIR)/Contents/MacOS/emacsclient

# Bundle of the blocking driver.  Depends on the driver binary explicitly
# (not just transitively through the pdmp) and on the re-dumped pdmp (NOT
# the standalone emacs.pdmp, whose fingerprint is for the `emacs` executable,
# not libemacs.dylib).
bundle: $(DRIVER_BIN) $(BUILD)/$(DRIVER).pdmp
	$(call make_bundle,$(APPDIR),$(DRIVER),dev.embemacs,embemacs,'  <key>EmacsExecutable</key><string>Contents/MacOS/$(DRIVER)</string>')

# Re-dump the pdmp image for the libemacs.dylib-linked binaries.  The dump
# is produced by running the blocking driver as a temacs; loadup.el's
# add-name-to-file step needs a binary literally named `emacs` in the dump
# directory, so we copy the driver there under that name.
pdmp: $(BUILD)/$(DRIVER).pdmp $(BUILD)/$(HOST).pdmp

# The dump runs from $(BUILD) and opens "../etc/DOC", i.e. app/etc/DOC, so
# it needs an app/etc symlink into the emacs submodule.  The bare host
# binary is also run from $(BUILD); Emacs's installation-directory
# detection (see Vinstallation_directory in emacs/src/emacs.c) treats
# app/ as an uninstalled build tree only when app/{lib-src,etc,lisp} are
# all present, which is how the bare binary resolves its Lisp and etc at
# runtime.  `links` creates the relative symlinks so a fresh clone can
# both dump and run; it is an order-only prerequisite of pdmp.
.PHONY: links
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

# All binaries link the same libemacs.dylib, so they share one fingerprint;
# the host and magit images are hardlinks of the driver image.
$(BUILD)/$(HOST).pdmp: $(BUILD)/$(DRIVER).pdmp
	@ln -f $(BUILD)/$(DRIVER).pdmp $@ || cp -p $(BUILD)/$(DRIVER).pdmp $@

$(BUILD)/$(MAGIT).pdmp: $(BUILD)/$(DRIVER).pdmp
	@ln -f $(BUILD)/$(DRIVER).pdmp $@ || cp -p $(BUILD)/$(DRIVER).pdmp $@

run: bundle
	@echo "Launching $(APPDIR) ..."
	@$(APPDIR)/Contents/MacOS/$(DRIVER)

clean:
	rm -rf $(APPDIR) $(HOSTDIR) $(MAGITDIR) $(BUILD)
