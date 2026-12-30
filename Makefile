.DEFAULT_GOAL := help

# Configurable defaults. Override on the command line, e.g.:
#   make migrate-up SERVICE=auth
#   make test PKGS=./internal/wallet TESTFLAGS='-run Transfer'
#   make run-wallet ARGS=-migrate
SERVICE     ?= wallet
DB_URL      ?= postgres://payments:payments@localhost:5432/$(SERVICE)?sslmode=disable
STUDIO_PORT ?= 4000
PKGS        ?= ./...
VERSION     ?= $(shell git describe --always --dirty)
TAG         ?= $(VERSION)
SERVICES    := gateway wallet auth transfer notification webhook

MIGRATE := migrate -path db/$(SERVICE)/migrations -database "$(DB_URL)"
NOTIFICATION_DB_URL := postgres://payments:payments@localhost:5432/notification?sslmode=disable
KUBE_APPLY := --dry-run=client -o yaml | kubectl apply -f -

.PHONY: help \
	db-up db-down db-studio \
	migrate-up migrate-down migrate-version migrate-new \
	generate test test-integration test-race cover \
	run-wallet run-auth run-transfer run-notification run-gateway run-webhook \
	dead-letters replay-dead-letters reconciliation slow-queries sagas \
	keys certs \
	loadtest loadtest-up chaos-up \
	k8s-secrets images deploy

##@ Help

help: ## Show this help message
	@awk 'BEGIN {FS = ":.*##"; printf "\nUsage:\n  make \033[36m<target>\033[0m [VAR=value]\n"} \
		/^[a-zA-Z0-9_-]+:.*?##/ { printf "  \033[36m%-22s\033[0m %s\n", $$1, $$2 } \
		/^##@/ { printf "\n\033[1m%s\033[0m\n", substr($$0, 5) } ' $(MAKEFILE_LIST)
	@printf "\nVariables (defaults):\n"
	@printf "  SERVICE      Target service/database (default: %s)\n" "$(SERVICE)"
	@printf "  DB_URL       Postgres URL for migrations & wallet (default: postgres://payments:payments@localhost:5432/%s?sslmode=disable)\n" "$(SERVICE)"
	@printf "  STUDIO_PORT  Host port for db-studio web UI (default: %s)\n" "$(STUDIO_PORT)"
	@printf "  name         Migration name for migrate-new (required)\n"
	@printf "  PKGS         Go packages for test targets (default: %s)\n" "$(PKGS)"
	@printf "  TESTFLAGS    Extra flags passed to go test\n"
	@printf "  ARGS         Extra flags passed to run-* services\n"
	@printf "  TAG          Image tag for images/deploy (default: git describe)\n\n"

##@ Infrastructure & Database

db-up: ## Start Postgres, Redis, and NATS in Docker and wait until healthy
	@docker compose up -d --wait

db-down: ## Stop and remove Docker containers (keeps database volume)
	@docker compose down

db-studio: ## Open Outerbase Studio Postgres visualizer (default http://localhost:4000)
	@cfg=$$(mktemp --suffix=.json); \
	trap 'rm -f "$$cfg"' EXIT INT TERM; \
	printf '{"driver":"postgres","connection":{"host":"localhost","port":5432,"database":"%s","user":"payments","password":"payments","ssl":false},"port":%s}\n' "$(SERVICE)" "$(STUDIO_PORT)" > "$$cfg"; \
	echo "Starting Outerbase Studio for '$(SERVICE)' at http://localhost:$(STUDIO_PORT) (Ctrl+C to stop)..."; \
	if command -v bunx >/dev/null 2>&1; then \
		bunx @outerbase/studio --config="$$cfg"; \
	elif command -v npx >/dev/null 2>&1; then \
		npx --yes @outerbase/studio --config="$$cfg"; \
	else \
		echo "Error: neither bunx nor npx found in PATH" >&2; exit 1; \
	fi

##@ Database Migrations

migrate-up: ## Apply all pending migrations for SERVICE
	@$(MIGRATE) up

migrate-down: ## Roll back the latest migration for SERVICE
	@$(MIGRATE) down 1

migrate-version: ## Print the current migration version for SERVICE
	@$(MIGRATE) version

migrate-new: ## Create a new SQL migration (requires name=<desc>)
	@test -n "$(name)" || (echo "usage: make migrate-new name=add_something" && exit 1)
	migrate create -ext sql -dir db/$(SERVICE)/migrations -seq $(name)

##@ Codegen & Testing

# Regenerate the Go code for every service's SQL queries, and for our
# protobuf contracts, as long as they pass buf's lint rules.
generate: ## Regenerate sqlc and buf/protobuf code
	@sqlc generate
	@buf lint
	@buf generate

# Unit tests: seconds, and no Docker. Integration tests skip with -short.
test: ## Run unit tests (fast, no Docker)
	@go test -short -count=1 $(TESTFLAGS) $(PKGS)

# Every test, on throwaway Postgres, NATS and Redis containers. Four packages
# at a time: each starts its own, and Docker shouldn't start a dozen at once.
test-integration: ## Run all tests including Docker integration tests
	@go test -count=1 -p 4 $(TESTFLAGS) $(PKGS)

# Every test, under the race detector. CI runs this one.
test-race: ## Run all tests with the race detector
	@go test -race -count=1 -p 4 $(TESTFLAGS) $(PKGS)

# Coverage of every package that has tests, then in total. For a closer look:
# go tool cover -html=cover.out
TESTED = $(shell go list -f '{{if or .TestGoFiles .XTestGoFiles}}{{.ImportPath}}{{end}}' ./...)
cover: ## Run tests with coverage and print total percentage
	@go test -count=1 -p 4 -coverprofile=cover.out $(TESTFLAGS) $(TESTED)
	@go tool cover -func=cover.out | tail -1

##@ Run Services

# Every service sends its traces to Jaeger, over OTLP. Tests don't: without
# the variable, tracing is off.
run-%: export OTEL_EXPORTER_OTLP_ENDPOINT = http://localhost:4318

run-wallet: ## Build and run the wallet service
	@go build -ldflags "-X main.version=$(VERSION)" -o bin/wallet ./cmd/wallet
	@WALLET_DATABASE_URL="$(DB_URL)" \
		WALLET_AUTH_PUBLIC_KEY_FILE=secrets/auth_ed25519.pub.pem ./bin/wallet $(ARGS)

run-auth: ## Build and run the auth service
	@go build -ldflags "-X main.version=$(VERSION)" -o bin/auth ./cmd/auth
	@AUTH_DATABASE_URL="postgres://payments:payments@localhost:5432/auth?sslmode=disable" \
		AUTH_PRIVATE_KEY_FILE=secrets/auth_ed25519.pem ./bin/auth $(ARGS)

run-transfer: ## Build and run the transfer service
	@go build -ldflags "-X main.version=$(VERSION)" -o bin/transfer ./cmd/transfer
	@TRANSFER_DATABASE_URL="postgres://payments:payments@localhost:5432/transfer?sslmode=disable" \
		TRANSFER_AUTH_PUBLIC_KEY_FILE=secrets/auth_ed25519.pub.pem ./bin/transfer $(ARGS)

run-notification: ## Build and run the notification service
	@go build -ldflags "-X main.version=$(VERSION)" -o bin/notification ./cmd/notification
	@NOTIFICATION_DATABASE_URL="$(NOTIFICATION_DB_URL)" ./bin/notification $(ARGS)

# The public API on port 8080, in front of the others.
run-gateway: ## Build and run the gateway API on :8080
	@go build -ldflags "-X main.version=$(VERSION)" -o bin/gateway ./cmd/gateway
	@GATEWAY_AUTH_PUBLIC_KEY_FILE=secrets/auth_ed25519.pub.pem ./bin/gateway $(ARGS)

# Webhooks, on port 8085: our users' servers hear about their transfers.
run-webhook: ## Build and run the webhook service on :8085
	@go build -ldflags "-X main.version=$(VERSION)" -o bin/webhook ./cmd/webhook
	@WEBHOOK_DATABASE_URL="postgres://payments:payments@localhost:5432/webhook?sslmode=disable" \
		WEBHOOK_AUTH_PUBLIC_KEY_FILE=secrets/auth_ed25519.pub.pem ./bin/webhook $(ARGS)

##@ Diagnostics & Ops

# The messages the notification service gave up on, and why.
dead-letters: ## List unreplayed notification dead letters
	@docker compose exec -T postgres psql -U payments -d notification -c \
		"SELECT stream, seq, deliveries, left(error, 70) AS error FROM dead_letters \
		WHERE replayed_at IS NULL"

# Once whatever broke them is fixed, send them again.
replay-dead-letters: ## Replay notification dead letters
	@go build -ldflags "-X main.version=$(VERSION)" -o bin/notification ./cmd/notification
	@NOTIFICATION_DATABASE_URL="$(NOTIFICATION_DB_URL)" ./bin/notification -replay-dead-letters

# What the last reconciliation found: nothing at all, or exactly what's off.
reconciliation: ## Show discrepancies from the latest reconciliation job
	@docker compose exec -T postgres psql -U payments -d wallet -c \
		"SELECT d.* FROM job_runs, jsonb_to_recordset(summary->'discrepancies') \
		AS d(\"check\" text, ref text, currency text, expected bigint, actual bigint) \
		WHERE id = (SELECT max(id) FROM job_runs WHERE job = 'reconcile' AND status = 'succeeded')"

# The slowest queries on average, in every database, since Postgres started:
# SELECT pg_stat_statements_reset() starts the count again.
slow-queries: ## Show top 8 slowest queries via pg_stat_statements
	@docker compose exec -T postgres psql -U payments -c "SELECT calls, round(mean_exec_time) AS mean_ms, \
		left(regexp_replace(query, '\s+', ' ', 'g'), 80) AS query FROM pg_stat_statements \
		ORDER BY mean_exec_time DESC LIMIT 8"

# How long the last load test's sagas took: what people waiting for their
# money feel, after the 202.
sagas: ## Show saga durations from the last load test
	@docker compose exec -T postgres psql -U payments -d transfer < loadtest/sagas.sql

##@ Keys & Certificates

# A new Ed25519 key pair for signing access tokens, readable only by you. The
# auth service gets the private key, every other service the public one.
keys: ## Generate Ed25519 JWT signing keys in secrets/
	@mkdir -p secrets
	@test ! -e secrets/auth_ed25519.pem || (echo "secrets/auth_ed25519.pem exists, keeping it" && exit 1)
	@umask 077 && openssl genpkey -algorithm ed25519 -out secrets/auth_ed25519.pem
	@openssl pkey -in secrets/auth_ed25519.pem -pubout -out secrets/auth_ed25519.pub.pem
	@ls -l secrets

# Certificates for mTLS between our services, from a new development CA: a
# directory each, in secrets/tls, for a week. To renew them, run it again,
# and restart the services.
certs: ## Generate local mTLS development certificates in secrets/tls/
	@go run ./cmd/devca -dir secrets/tls gateway wallet auth transfer notification ops

##@ Load & Chaos Testing

# A load test of transfers through the gateway, with every service running.
# k6 runs from its official image: there's nothing to install.
loadtest: ## Run k6 transfer load test against localhost:8080
	@docker run --rm -t --add-host=host.docker.internal:host-gateway -v ./loadtest:/loadtest \
		-e BASE_URL=http://host.docker.internal:8080 \
		grafana/k6:2.4.0 run /loadtest/transfers.js

# The whole system, from images, set up for a load test: k6 signs up fifty
# users from one address, and each sends far more than the five transfers in
# ten minutes that our velocity limit allows.
loadtest-up: ## Start full app profile configured for load testing
	@GATEWAY_IP_LIMIT=1000 TRANSFER_RISK_MAX_COUNT=1000 docker compose --profile app up -d --build --wait

# Chaos experiments: the whole system, set up for a load test, with Toxiproxy
# in two places: between the gateway and the transfer service, and between
# the transfer service and the wallet. Then: go run ./cmd/chaos
chaos-up: ## Start app + chaos (Toxiproxy) profiles for chaos testing
	@GATEWAY_IP_LIMIT=1000 TRANSFER_RISK_MAX_COUNT=1000 \
		GATEWAY_TRANSFER_URL=http://toxiproxy:18083 TRANSFER_WALLET_ADDR=dns:///toxiproxy:19081 \
		docker compose --profile app --profile chaos up -d --build --wait $(SERVICES) toxiproxy

##@ Kubernetes (kind / helm)

# The cluster's Secrets, from files in secrets/ and the development passwords
# in deploy/postgres: never in git, never in the chart.
k8s-secrets: ## Create/update Kubernetes secrets from secrets/
	@kubectl create secret generic postgres --from-literal=password=payments $(KUBE_APPLY)
	@kubectl create secret generic auth-private-key \
		--from-file=private.pem=secrets/auth_ed25519.pem $(KUBE_APPLY)
	@kubectl create secret generic auth-public-key \
		--from-file=public.pem=secrets/auth_ed25519.pub.pem $(KUBE_APPLY)
	@for s in gateway wallet auth transfer notification; do \
		kubectl create secret generic $$s-tls --from-file=secrets/tls/$$s $(KUBE_APPLY); \
	done
	@for s in wallet auth transfer notification webhook; do \
		kubectl create secret generic $$s-db \
			--from-literal=url=postgres://$${s}_app:$${s}_app@postgres:5432/$$s?sslmode=disable \
			--from-literal=owner-url=postgres://$${s}_owner:$${s}_owner@postgres:5432/$$s?sslmode=disable \
			$(KUBE_APPLY); \
	done

# An image's tag says what's in it: never latest. kind loads our images
# straight into its nodes, so there's no registry to push them to.
images: ## Build service images and load them into kind
	@for s in $(SERVICES); do \
		docker build -q --build-arg SERVICE=$$s --build-arg VERSION=$(TAG) -t payments/$$s:$(TAG) . \
			|| exit 1; \
	done
	@kind load docker-image --name payments $(SERVICES:%=payments/%:$(TAG))

# Our chart, at TAG: installed the first time, upgraded every time after.
deploy: ## Deploy/upgrade the Helm chart to kind at TAG
	@helm upgrade --install payments deploy/helm/payments \
		-f deploy/helm/payments/values-kind.yaml --set image.tag=$(TAG) --wait --timeout 5m
