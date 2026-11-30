.DEFAULT_GOAL := help
.PHONY: help
.PHONY: build release
.PHONY: compose-up compose-down
.PHONY: test test-all test-functional test-amqp test-redis test-sanitize test-valgrind
.PHONY: quality fmt lint
.PHONY: install
.PHONY: clean

INSTALL_DIR ?= $(HOME)/.local/bin
INTEGRATION_FLAGS ?= -Damqp-integration -Dredis-integration

# Bring up brokers, run a zig build target with integration flags, always tear down.
# Usage: $(call run_with_compose,<zig-build-target>,<extra-flags>)
define run_with_compose
	docker compose up -d --wait rabbitmq redis
	zig build $(1) $(2) --summary all --test-timeout 30s; status=$$?; \
		docker compose down rabbitmq redis; \
		exit $$status
endef

##@ General
help: ## Show available targets
	@printf '%s\n' 'ztick' 'Usage: make [target]'
	@awk -F ':' ' \
		/^##@ / { section = substr($$0, 5) } \
		/^[[:alnum:]_-]+:.*## / { \
			name[++count] = $$1; group[count] = section; \
			sub(/^[^:]+:[^#]*## /, ""); description[count] = $$0; \
			if (length(name[count]) > width) width = length(name[count]); \
		} \
		END { \
			for (i = 1; i <= count; i++) { \
				if (group[i] != group[i-1]) printf "\n%s\n", group[i]; \
				printf "  %-*s  %s\n", width, name[i], description[i]; \
			} \
		}' $(MAKEFILE_LIST)

##@ Build
build: ## Build the server binary (Debug)
	zig build --summary all

release: ## Build optimized binary (safe)
	zig build -Doptimize=safe --summary all

##@ Development
compose-up: ## Start AMQP/Redis brokers for integration tests
	docker compose up -d --wait rabbitmq redis

compose-down: ## Stop AMQP/Redis brokers
	docker compose down rabbitmq redis

##@ Tests
test: ## Run unit tests with integration brokers (boots docker, tears down on exit)
	$(call run_with_compose,test,$(INTEGRATION_FLAGS))

test-all: ## Run all unit and functional tests with integration brokers
	$(call run_with_compose,test-all,$(INTEGRATION_FLAGS))

test-functional: ## Run functional tests with integration brokers (boots docker, tears down on exit)
	$(call run_with_compose,test-functional,$(INTEGRATION_FLAGS))

test-amqp: ## Run AMQP integration tests against a real broker
	$(call run_with_compose,test-infrastructure,-Damqp-integration)

test-redis: ## Run Redis integration tests against a real broker
	$(call run_with_compose,test-infrastructure,-Dredis-integration)

test-sanitize: ## Run all tests with sanitizers and integration brokers
	$(call run_with_compose,test-sanitize,$(INTEGRATION_FLAGS))

test-valgrind: build ## Run binary under valgrind to detect memory leaks
	valgrind --leak-check=full --error-exitcode=1 zig-out/bin/ztick --help

##@ Code quality
quality: lint test test-functional ## Run all checks (lint + unit + functional)

fmt: ## Format source code
	zig fmt build.zig build.zig.zon src

lint: ## Check formatting
	zig fmt --check build.zig build.zig.zon src

##@ Distribution
install: release ## Install optimized binary to $(INSTALL_DIR) (default: ~/.local/bin)
	@mkdir -p $(INSTALL_DIR)
	@install -m 755 zig-out/bin/ztick $(INSTALL_DIR)/ztick
	@echo "ztick installed to $(INSTALL_DIR)/ztick"
	@case ":$$PATH:" in \
		*":$(INSTALL_DIR):"*) ;; \
		*) echo "warning: $(INSTALL_DIR) is not in your PATH"; \
		   echo "  Add to your shell profile: export PATH=\"\$$PATH:$(INSTALL_DIR)\"" ;; \
	esac

##@ Maintenance
clean: ## Remove build artifacts
	rm -rf zig-out .zig-cache
