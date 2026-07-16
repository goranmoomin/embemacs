# Linux PGTK/Wayland sample host for embemacs.

EMACS_SOURCE ?= $(abspath $(CURDIR)/../../emacs)
EMACS_BUILD  ?= $(EMACS_SOURCE)/build-pgtk
EMACS_SRC    := $(EMACS_BUILD)/src
LIBEMACS     := $(EMACS_SRC)/libemacs.so

BUILD        := $(CURDIR)/build
COPIED_LIB   := $(BUILD)/libemacs.so
DRIVER       := embemacs_pgtk_driver
HOST         := embemacs_pgtk_host
DRIVER_BIN   := $(BUILD)/$(DRIVER)
HOST_BIN     := $(BUILD)/$(HOST)

CC           ?= cc
GTK_CFLAGS   := $(shell pkg-config --cflags gtk+-3.0)
GTK_LIBS     := $(shell pkg-config --libs gtk+-3.0)
CET_CFLAGS   := $(if $(filter x86_64%,$(shell $(CC) -dumpmachine)),-fcf-protection=none)
CFLAGS       := -I$(EMACS_SOURCE)/src $(GTK_CFLAGS) -Wall -Wextra -g $(CET_CFLAGS)
LDFLAGS      := -L$(EMACS_SRC) -Wl,-rpath,'$$ORIGIN' -lemacs $(GTK_LIBS)

.PHONY: all lib links pdmp run smoke clean

all: $(HOST_BIN) pdmp

lib:
	$(MAKE) -C $(EMACS_SRC) libemacs.so emacs

$(BUILD):
	@mkdir -p $@

$(BUILD)/%.o: %.c | $(BUILD)
	$(CC) $(CFLAGS) -c $< -o $@

$(DRIVER_BIN): $(BUILD)/$(DRIVER).o $(LIBEMACS)
	$(CC) -o $@ $(BUILD)/$(DRIVER).o $(LDFLAGS)

$(HOST_BIN): $(BUILD)/$(HOST).o $(LIBEMACS)
	$(CC) -o $@ $(BUILD)/$(HOST).o $(LDFLAGS)

$(COPIED_LIB): $(LIBEMACS) | $(BUILD)
	@cp $(LIBEMACS) $@.tmp
	@mv $@.tmp $@

links:
	@ln -sfn $(EMACS_BUILD)/etc etc
	@ln -sfn $(EMACS_SOURCE)/lisp lisp
	@ln -sfn $(EMACS_BUILD)/lib-src lib-src

pdmp: $(BUILD)/$(DRIVER).pdmp $(BUILD)/$(HOST).pdmp

$(BUILD)/$(DRIVER).pdmp: $(DRIVER_BIN) $(COPIED_LIB) | links
	@mkdir -p $(BUILD)
	@cp $(DRIVER_BIN) $(BUILD)/emacs
	@echo "  DUMP  $(DRIVER).pdmp"
	@cd $(BUILD) && rm -f *.pdmp && \
	  LD_LIBRARY_PATH=. LC_ALL=C ./emacs --temacs=pdump --batch -l loadup
	@mv $(BUILD)/emacs.pdmp $@
	@rm -f $(BUILD)/emacs $(BUILD)/emacs-*

$(BUILD)/$(HOST).pdmp: $(BUILD)/$(DRIVER).pdmp
	@ln -f $< $@ || cp -p $< $@

run: all
	@cd $(BUILD) && GDK_BACKEND=wayland ./$(HOST)

smoke: all
	dbus-run-session -- ./smoke_test.sh

clean:
	rm -rf $(BUILD) etc lisp lib-src
