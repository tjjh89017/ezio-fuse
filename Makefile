# require GNU Make

APP ?= ezio-fuse
GO_FLAGS ?=
GOOS ?= $(shell go env GOOS)
GOARCH ?= $(shell go env GOARCH)
PREFIX ?= /usr/local
BINDIR ?= $(PREFIX)/bin

LDFLAGS := -s -w
GO_FLAGS := ${GO_FLAGS} -trimpath -ldflags '${LDFLAGS}'

.PHONY: all
all: clean build

# Without CGO the binary is static and runs on minimal live systems.
.PHONY: build
build:
	CGO_ENABLED=0 GOOS=${GOOS} GOARCH=${GOARCH} go build ${GO_FLAGS} -v -o ${APP} ./cmd/ezio-fuse

.PHONY: clean
clean:
	go clean
	rm -f ${APP}

COVERPROFILE ?= cover.out

# The mounted tests need /dev/fuse; they skip without it, unless CI is set.
.PHONY: test
test:
	go test -race -timeout 3m -covermode=atomic -coverpkg=./... -coverprofile=${COVERPROFILE} ./...

.PHONY: cover
cover: test
	go tool cover -func=${COVERPROFILE}

# A binary that writes coverage data to $$GOCOVERDIR at a normal exit, for
# the end-to-end tests. Releases use the plain build.
.PHONY: build-cover
build-cover:
	CGO_ENABLED=0 GOOS=${GOOS} GOARCH=${GOARCH} go build -cover -covermode=atomic -coverpkg=./... ${GO_FLAGS} -v -o ${APP} ./cmd/ezio-fuse

.PHONY: fmt
fmt:
	go fmt ./...

.PHONY: vet
vet:
	go vet ./...

.PHONY: lint
lint:
	golangci-lint run

.PHONY: install
install: build
	install -d $(BINDIR)
	install -m 755 $(APP) $(BINDIR)/$(APP)

.PHONY: uninstall
uninstall:
	rm -f $(BINDIR)/$(APP)
