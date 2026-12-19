# eagent — one rebar3 umbrella (apps/*)
.PHONY: compile run test eunit ct check ci smoke docker-build test-sandbox test-browser sandbox-root clean upgrade code-mcp peer-test

compile:
	rebar3 compile

## Run the node in the foreground (see run.sh for the env vars)
run:
	./run.sh

## Every eunit test of every app
eunit:
	rebar3 eunit

## learn's Common Test suites (mem0 mocked; no services needed)
CT_ARGS = --dir apps/learn/test \
	  --suite learn_mem0_store_SUITE,learn_engine_SUITE \
	  --config apps/learn/test/ct.config
ct:
	rebar3 ct $(CT_ARGS)

test: eunit ct

check: compile test

## What CI runs (.github/workflows/ci.yml): non-ASCII binaries are UTF-8,
## no warnings (code and tests), xref, every test, then the node started as the image starts it
ci:
	python3 ci/check_utf8_binaries.py
	ci/check_examples.sh
	rebar3 as ci compile
	rebar3 as ci xref
	rebar3 as test,ci eunit
	rebar3 as test,ci ct $(CT_ARGS)
	rebar3 compile
	ci/smoke.sh
	ci/core_release.sh

## Start the node (run.sh, what was built) and check that it serves
smoke: compile
	ci/smoke.sh

## The image (docker build); CI builds under another tag (IMAGE=...) so it
## never replaces the one a deployment runs
IMAGE ?= eagent:0.1.0
docker-build:
	docker build -t $(IMAGE) .

## The sandbox's isolation tests, inside the image with the stack's seccomp
## profile (elsewhere they are skipped: runs cannot be confined there)
## The sandbox's runtime root for eagent run from source (the image has its
## own): the Dockerfile's sandbox-root stage, copied out as root inside a
## container so its owners and device nodes are kept; run.sh uses
## _build/sandbox-root when it is there. Needs Docker.
sandbox-root:
	docker build -q --target sandbox-root -t eagent-sandbox-root . > /dev/null
	mkdir -p _build
	docker run --rm -v $(CURDIR)/_build:/out eagent-sandbox-root \
	  sh -c 'rm -rf /out/sandbox-root && cp -a /opt/sandbox/root /out/sandbox-root'
	@echo "sandbox root: _build/sandbox-root (run.sh uses it)"

## The admin pages in a browser (ci/browser): a fresh node from the image, Chromium
test-browser: docker-build
	ci/browser/test.sh $(IMAGE)

test-sandbox: docker-build
	rebar3 eunit --module sandbox_test
	tar c -C _build/test/lib/sandbox/test . | \
	docker run --rm -i --network none --security-opt seccomp=docker/seccomp-sandbox.json \
	  --entrypoint sh $(IMAGE) -c 'mkdir -p /tmp/sandbox-test && tar x -C /tmp/sandbox-test && \
	    cd /app && erl -noshell -pa _build/default/lib/*/ebin \
	    -pa /tmp/sandbox-test -config config/sys -kernel logger_level warning \
	    -eval "halt(case eunit:test(sandbox_test, [verbose]) of ok -> 0; _ -> 1 end)."'

## Update all deps and regenerate rebar.lock — commit the result
upgrade:
	rebar3 upgrade --all
	@echo "rebar.lock updated — commit it now."

## The coding tools as one escript (OTP 27, nothing else): _build/code_mcp
## (apps/tools/src/code_mcp.erl)
code-mcp: compile
	erl -noshell -pa _build/default/lib/tools/ebin -eval 'ok = code_mcp:build("_build/code_mcp"), halt().'

clean:
	rebar3 clean

## The Averato companion's Go tests (tools/peer), in a Go container: no Go needed here
peer-test:
	docker run --rm -u $$(id -u):$$(id -g) -e HOME=/tmp -e GOCACHE=/tmp/gocache -e GOMODCACHE=/tmp/gomod \
	  -v $(CURDIR)/tools/peer:/src -w /src golang:1.24-alpine sh -c 'go vet ./... && go test ./...'
