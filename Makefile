.PHONY: check build release audit run install uninstall test probe clean

check:
	./scripts/check_environment.sh

probe:
	clang -fobjc-arc -arch x86_64 scripts/probe_ax.m -framework Foundation -framework AppKit -framework ApplicationServices -o /tmp/chatlingo_ax_probe
	/tmp/chatlingo_ax_probe

build:
	./scripts/build.sh

release:
	BUNDLE_PYTHON_RUNTIME=1 ./scripts/build_release.sh

audit:
	./scripts/audit_bundle.sh dist/ChatLingo.app

run:
	./scripts/run.sh

install:
	./scripts/install.sh

uninstall:
	./scripts/uninstall.sh

test:
	swift test --arch x86_64

clean:
	rm -rf .build dist /tmp/chatlingo_ax_probe
