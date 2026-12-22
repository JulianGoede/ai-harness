.PHONY: all clean opencode install gateway-build gateway-up

MAKEFILE_DIR := $(abspath $(dir $(lastword $(MAKEFILE_LIST))))
# Determine container engine (podman or docker)
CONTAINER_ENGINE := $(shell which podman 2>/dev/null || which docker 2>/dev/null)

# UID/GID
HOST_UID := $(shell id -u)
HOST_GID := $(shell id -g)

# Tools to install in to the containers with apt-get
# sqlite3 checks and archives a corrupt OpenCode database. Docker Engine and
# Compose are installed separately from Docker's own apt repository.
LOCAL_TOOLS := "git curl jq ripgrep vim nano make zip unzip ssh-client wget tree imagemagick build-essential python3 python3-pip ca-certificates gnupg procps sqlite3"


# Ensure we have a container engine
ifeq ($(CONTAINER_ENGINE),)
$(error No container engine (podman/docker) found in PATH)
endif

all: opencode install gateway-build

opencode:
	@echo "Building opencode"
	$(CONTAINER_ENGINE) build \
		--build-arg HOST_UID=$(HOST_UID) \
		--build-arg HOST_GID=$(HOST_GID) \
		--build-arg LOCAL_TOOLS=$(LOCAL_TOOLS) \
		-t opencode .

install:
	@echo "Add run_opencode and run_gateway to ~/.local/bin"
	mkdir -p "$(HOME)/.local/bin"
	chmod +x "$(MAKEFILE_DIR)/run_opencode" "$(MAKEFILE_DIR)/run_gateway"
	ln -sfn "$(MAKEFILE_DIR)/run_opencode" "$(HOME)/.local/bin/run_opencode"
	ln -sfn "$(MAKEFILE_DIR)/run_gateway" "$(HOME)/.local/bin/run_gateway"
	mkdir -p "$(HOME)/.config/opencode"
	cp "$(MAKEFILE_DIR)/opencode_template.jsonc" "$(HOME)/.config/opencode/opencode_template.jsonc"
	touch "$(HOME)/.config/opencode/.gitignore"

gateway-build:
	@echo "Building LiteLLM gateway"
	@bash "$(MAKEFILE_DIR)/run_gateway" build

gateway-up:
	@bash "$(MAKEFILE_DIR)/run_gateway"

clean:
	@echo "Removing container images"
	@for image in opencode; do \
		if $(CONTAINER_ENGINE) image inspect $$image > /dev/null 2>&1; then \
			echo "Removing $$image"; \
			$(CONTAINER_ENGINE) rmi -f $$image; \
		else \
			echo "Image $$image does not exist, skipping"; \
		fi; \
	done
