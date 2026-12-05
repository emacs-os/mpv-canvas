CC         ?= gcc
CFLAGS     ?= -O2 -Wall -Wextra
LDFLAGS    ?=
PKG_CONFIG ?= pkg-config

# Directory holding the emacs-module.h of the Emacs that will load the
# module (Emacs 32 or newer).  Empty means the default include path.
EMACS_INCLUDE ?=
ifneq ($(strip $(EMACS_INCLUDE)),)
CPPFLAGS += -I$(EMACS_INCLUDE)
endif

MPV_CFLAGS ?= $(shell $(PKG_CONFIG) --cflags mpv)
LIBS       ?= $(shell $(PKG_CONFIG) --libs mpv)

TARGET = mpv-canvas.so

all: $(TARGET)

$(TARGET): mpv-canvas.c
	$(CC) $(CPPFLAGS) $(MPV_CFLAGS) $(CFLAGS) -fPIC -o $@ $< -shared $(LDFLAGS) $(LIBS)

clean:
	rm -f $(TARGET)

.PHONY: all clean
