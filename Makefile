PREFIX ?= /usr/local
BINDIR ?= $(PREFIX)/bin
SWIFTC ?= swiftc
SWIFT_FLAGS ?= -O

.PHONY: all build install uninstall clean

all: build

build:
	@mkdir -p build
	$(SWIFTC) $(SWIFT_FLAGS) src/main.swift -o build/bthq

install: build
	install -d $(DESTDIR)$(BINDIR)
	install -m 755 build/bthq $(DESTDIR)$(BINDIR)/bthq

uninstall:
	rm -f $(DESTDIR)$(BINDIR)/bthq

clean:
	rm -rf build
