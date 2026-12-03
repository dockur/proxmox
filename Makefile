IMAGE ?= dockurr/proxmox:latest
VERSION ?= $(shell git describe --tags --always --dirty 2>/dev/null || echo dev)

.PHONY: build clean start stop

build:
	docker build --build-arg VERSION_ARG=$(VERSION) -t $(IMAGE) .

start:
	docker compose up -d

stop:
	docker compose down

# use: sudo make clean
clean:
	rm -rf ./config ./data
