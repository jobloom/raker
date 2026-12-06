# Raker: build and install the app, run every test, check the scripts. All of it runs on this
# Mac with nothing fetched: RakerKit's packages are in Packages/Vendor/.
.PHONY: app install test check

# The app, with its command-line tool inside, as build/Raker.app: an optimized build, signed
# with the local identity Scripts/setup-dev-signing.sh makes once, so macOS keeps the folder
# access you gave Raker across rebuilds (Scripts/package-app.sh).
app:
	Scripts/setup-dev-signing.sh
	Scripts/package-app.sh

# Builds the app, quits Raker if it is open, puts the new app in /Applications in place of the
# old one and opens it (Scripts/install.sh).
install:
	Scripts/install.sh

# Every test: RakerKit's test suites (Scripts/test.sh).
test:
	Scripts/test.sh

# The scripts parse: each shell script, and the benchmark's Python.
check:
	for script in Scripts/*.sh; do bash -n "$$script" || exit 1; done
	python3 -c 'import sys; compile(open(sys.argv[1]).read(), sys.argv[1], "exec")' Scripts/benchmark.py
