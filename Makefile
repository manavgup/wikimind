# WikiMind — Development Workflow
# Usage: make <target>

SHELL := /bin/bash
.DEFAULT_GOAL := help
VENV := .venv
BIN := $(VENV)/bin
PYTHON := $(BIN)/python
PIP := $(BIN)/pip

# Build-time overrides (container runtime, compose command).
# Create .env.make from .env.make.example to customize.
-include .env.make
-include .env
COMPOSE_CMD ?= docker compose
COMPOSE_PROD_FILE ?= docker-compose.prod.yml

# ══════════════════════════════════════════════════════════════════════════════

.PHONY: help
help: ## Show this help
	@echo ""
	@echo "🧠 WIKIMIND  (Personal LLM Knowledge OS)"
	@awk 'BEGIN {FS = ":.*## "} \
		/^##@/ { printf "\n\033[1m%s\033[0m\n", substr($$0, 5); next } \
		/^[a-zA-Z_-]+:.*## / { printf "  \033[36m%-22s\033[0m %s\n", $$1, $$2 }' $(MAKEFILE_LIST)
	@echo ""

##@ 🌱 VIRTUAL ENVIRONMENT & INSTALLATION

.PHONY: venv
venv: ## Create Python virtual environment
	@echo "🌱  Creating virtual environment..."
	@python3 -m venv $(VENV)
	@$(PIP) install --upgrade pip > /dev/null
	@echo "✅  Created .venv — run 'make install-dev' next"

.PHONY: ensure-venv
ensure-venv:
	@test -d $(VENV) || (echo "🌱  No .venv found — creating..." && python3 -m venv $(VENV) && $(PIP) install --upgrade pip > /dev/null)

.PHONY: install
install: ensure-venv ## Install production dependencies (pinned by uv.lock)
	@echo "📦  Installing production dependencies..."
	@uv sync --frozen > /dev/null
	@echo "✅  Install complete."

.PHONY: install-dev
install-dev: ensure-venv setup-git-mergedrivers ## Install all dev/test/lint dependencies (pinned by uv.lock)
	@echo "📦  Installing dev dependencies..."
	@uv sync --frozen --extra dev > /dev/null
	@echo "✅  Install complete."

.PHONY: setup-git-mergedrivers
setup-git-mergedrivers: ## Configure custom git merge drivers (secrets baseline)
	@git config merge.secrets-baseline.name "Auto-regenerate secrets baseline"
	@git config merge.secrets-baseline.driver 'detect-secrets scan --baseline %A'

# Path to the editable install marker file inside the venv. We use this to
# detect when an agent worktree has hijacked the root venv (issue #66).
EDITABLE_PTH := $(firstword $(wildcard $(VENV)/lib/python3.*/site-packages/__editable__.wikimind-0.1.0.pth))
EXPECTED_SRC := $(abspath src)

.PHONY: check-venv
check-venv: ## Verify the venv editable install points at this checkout's src/
	@test -d $(VENV) || (echo "❌  No .venv found — run 'make venv' first" && exit 1)
	@test -f $(EDITABLE_PTH) || (echo "❌  No editable install — run 'make install-dev' or 'make repair-venv'" && exit 1)
	@actual=$$(cat $(EDITABLE_PTH) 2>/dev/null); \
	if [ "$$actual" != "$(EXPECTED_SRC)" ]; then \
	  echo "❌  Venv editable install is hijacked!"; \
	  echo ""; \
	  echo "    Expected: $(EXPECTED_SRC)"; \
	  echo "    Actual:   $$actual"; \
	  echo ""; \
	  echo "    A subagent worktree probably ran 'pip install -e .' inside its"; \
	  echo "    own copy and overwrote the root venv's editable path. The"; \
	  echo "    server would serve stale code from the agent's branch."; \
	  echo ""; \
	  echo "    Fix: run 'make repair-venv'"; \
	  exit 1; \
	fi
	@echo "✓ venv editable path: $(EXPECTED_SRC)"

.PHONY: repair-venv
repair-venv: ## Reinstall the editable package so it points at this checkout
	@echo "🔧  Reinstalling editable package..."
	@$(PIP) install -e . --force-reinstall --no-deps > /dev/null
	@echo "✅  Repaired. Restart 'make dev' to pick up changes."

.PHONY: check-env
check-env: check-venv ## Verify Python version, venv hygiene, and required tools
	@$(PYTHON) --version | grep -qE "3\.(11|12|13)" || (echo "ERROR: Python 3.11+ required" && exit 1)
	@echo "✓ Python: $$($(PYTHON) --version)"
	@test -f $(BIN)/ruff && echo "✓ ruff: $$($(BIN)/ruff --version)" || echo "✗ ruff not found (run: make install-dev)"
	@test -f $(BIN)/mypy && echo "✓ mypy: $$($(BIN)/mypy --version)" || echo "✗ mypy not found (run: make install-dev)"
	@test -f $(BIN)/pylint && echo "✓ pylint: $$($(BIN)/pylint --version | head -1)" || echo "✗ pylint not found (run: make install-dev)"
	@test -x node_modules/.bin/basedpyright && echo "✓ basedpyright: $$(./node_modules/.bin/basedpyright --version | head -1)" || echo "✗ basedpyright not found (run: npm install)"
	@test -f $(BIN)/pydocstyle && echo "✓ pydocstyle: $$($(BIN)/pydocstyle --version)" || echo "✗ pydocstyle not found (run: make install-dev)"
	@test -f $(BIN)/pytest && echo "✓ pytest: $$($(BIN)/pytest --version)" || echo "✗ pytest not found (run: make install-dev)"

##@ ▶️  SERVE

.PHONY: dev
dev: check-venv ## Start full local stack: API server + ARQ worker + Redis (via honcho)
	WIKIMIND_ENV=development $(BIN)/honcho start -f Procfile.dev

.PHONY: dev-api
dev-api: check-venv ## Run only the fast-reload API server on :7842 (uvicorn)
	@if lsof -i :7842 -sTCP:LISTEN >/dev/null 2>&1; then \
		echo ""; \
		echo "ERROR: port 7842 is already in use."; \
		echo "  A Docker container or another process may be listening."; \
		echo "  Run: make docker-down  (or: lsof -i :7842 to inspect)"; \
		echo ""; \
		exit 1; \
	fi
	WIKIMIND_ENV=development $(BIN)/uvicorn wikimind.main:app --host 127.0.0.1 --port 7842 --reload --reload-exclude "scripts/*" --reload-exclude "tests/*" --reload-exclude "docs/*"

.PHONY: dev-token
dev-token: ## Generate a JWT API token for dev/testing (uses .env secret)
	@$(BIN)/python -m wikimind.cli.create_token --email $${EMAIL:-dev@wikimind.dev} --name $${NAME:-dev-token} --exp-days $${EXP_DAYS:-30}

.PHONY: serve
serve: ## Run production server on :7842 (gunicorn)
	$(BIN)/gunicorn wikimind.main:app -w 2 -k uvicorn.workers.UvicornWorker --bind 127.0.0.1:7842

DEV_PG_URL := postgresql+asyncpg://wikimind:wikimind@localhost:5433/wikimind
FLY_DB_APP ?= wikimind-db
FLY_PROXY_PORT ?= 6543
FLY_DB_USER ?= wikimind
FLY_DB_PASSWORD ?= $(POSTGRES_PASSWORD)
FLY_DB_NAME ?= $(POSTGRES_DB)
FLY_SCHEMA_SQL ?= /tmp/fly-schema.sql
FLY_DATA_SQL ?= /tmp/fly-data.sql

.PHONY: pg-up
pg-up: ## Start local Postgres (docker-compose.dev.yml, port 5433)
	$(COMPOSE_CMD) -f docker-compose.dev.yml up -d
	@echo "Postgres running on localhost:5433"
	@echo "  WIKIMIND_DATABASE_URL=$(DEV_PG_URL)"

.PHONY: pg-down
pg-down: ## Stop local Postgres
	$(COMPOSE_CMD) -f docker-compose.dev.yml down

.PHONY: dev-postgres
dev-postgres: check-venv ## Run dev server against local Postgres (make pg-up first)
	WIKIMIND_DATABASE_URL=$${WIKIMIND_DATABASE_URL:-$(DEV_PG_URL)} \
	$(BIN)/python -m alembic upgrade head
	WIKIMIND_DATABASE_URL=$${WIKIMIND_DATABASE_URL:-$(DEV_PG_URL)} \
	$(BIN)/uvicorn wikimind.main:app --host 127.0.0.1 --port 7842 --reload --reload-exclude "scripts/*" --reload-exclude "tests/*" --reload-exclude "docs/*"

.PHONY: test-postgres
test-postgres: ## Run tests against local Postgres (make pg-up first)
	WIKIMIND_DATABASE_URL=$${WIKIMIND_DATABASE_URL:-$(DEV_PG_URL)} \
	$(BIN)/pytest $(ARGS)

.PHONY: dump-fly-migration-fixtures
dump-fly-migration-fixtures: ## Dump Fly Postgres schema + migration-table data for local replay
	@command -v fly >/dev/null 2>&1 || (echo "fly CLI is required" && exit 1)
	@test -n "$(FLY_DB_PASSWORD)" || (echo "set FLY_DB_PASSWORD (or PGPASSWORD) first" && exit 1)
	@set -euo pipefail; \
	rm -f "$(FLY_SCHEMA_SQL)" "$(FLY_DATA_SQL)"; \
	echo "Starting fly proxy on localhost:$(FLY_PROXY_PORT) for app $(FLY_DB_APP)"; \
	fly proxy $(FLY_PROXY_PORT):5432 -a $(FLY_DB_APP) >/tmp/wikimind-fly-proxy.log 2>&1 & \
	proxy_pid=$$!; \
	trap 'kill $$proxy_pid >/dev/null 2>&1 || true' EXIT; \
	ready=; \
	for _ in $$(seq 1 60); do \
		if (echo >/dev/tcp/127.0.0.1/$(FLY_PROXY_PORT)) >/dev/null 2>&1; then \
			ready=1; \
			break; \
		fi; \
		sleep 1; \
	done; \
	test "$$ready" = 1 || (cat /tmp/wikimind-fly-proxy.log; echo "fly proxy did not become ready on localhost:$(FLY_PROXY_PORT)"; exit 1); \
	$(PYTHON) scripts/dump_fly_migration_fixtures.py \
		--host localhost \
		--port $(FLY_PROXY_PORT) \
		--user $(FLY_DB_USER) \
		--password "$(FLY_DB_PASSWORD)" \
		--database $(FLY_DB_NAME) \
		--schema-sql "$(FLY_SCHEMA_SQL)" \
		--data-sql "$(FLY_DATA_SQL)"; \
	kill $$proxy_pid >/dev/null 2>&1 || true; \
	trap - EXIT; \
	echo "Wrote $(FLY_SCHEMA_SQL)"; \
	echo "Wrote $(FLY_DATA_SQL)"

.PHONY: worker
worker: ## Start ARQ background job worker
	$(PYTHON) -m arq wikimind.jobs.worker.WorkerSettings

##@ 🔍 QUALITY

.PHONY: pre-commit
pre-commit: ## Run all pre-commit hooks + mypy + tests (matches CI)
	@uv run pre-commit run --all-files
	$(BIN)/mypy src/wikimind
	$(BIN)/pytest tests/unit -x -q

.PHONY: lint
lint: ## Run ruff linter on src/ and tests/ (includes pylint + pydocstyle rules)
	$(BIN)/ruff check src/ tests/

.PHONY: lint-fix
lint-fix: ## Auto-fix lint issues where possible
	$(BIN)/ruff check --fix src/ tests/

.PHONY: format
format: ## Format source code with ruff
	$(BIN)/ruff format src/ tests/

.PHONY: format-check
format-check: ## Check formatting without modifying files
	$(BIN)/ruff format --check src/ tests/

.PHONY: typecheck
typecheck: ## Run mypy type checking
	$(BIN)/mypy src/wikimind

.PHONY: pyright
pyright: ## Run basedpyright type checking (requires `npm install` at repo root)
	@./node_modules/.bin/basedpyright src/wikimind

.PHONY: pylint
pylint: ## Run pylint static analysis (fails under 9.0/10)
	$(BIN)/pylint src/wikimind --fail-under=9.0

.PHONY: docstyle
docstyle: ## Run pydocstyle docstring checks
	$(BIN)/pydocstyle src/wikimind

.PHONY: bandit
bandit: ## Run bandit security scanner
	$(BIN)/bandit -r src/wikimind -c pyproject.toml

.PHONY: vulture
vulture: ## Detect dead code (80% confidence)
	$(BIN)/vulture src/wikimind vulture_whitelist.py --min-confidence 80

.PHONY: check-layers
check-layers: ## Detect cross-layer import violations (architecture guardrail)
	$(PYTHON) scripts/check_layer_boundaries.py

.PHONY: deptry
deptry: ## Detect unused/missing/transitive dependencies
	$(BIN)/deptry src/

.PHONY: dead-code
dead-code: vulture ## Alias for vulture

.PHONY: doc-coverage
doc-coverage: ## Measure docstring coverage (fails if below fail-under threshold)
	$(BIN)/interrogate -c pyproject.toml src/wikimind

.PHONY: update-secrets-baseline
update-secrets-baseline: ## Update detect-secrets baseline (keeps line numbers in sync)
	@uv run python scripts/update_secrets_baseline.py

.PHONY: verify
verify: update-secrets-baseline export-openapi check-docs check-doc-sync check-layers lint format-check typecheck pyright docstyle coverage-check desktop-verify extension-verify ## Run the required full-verify suite (Python + desktop + extension + doc-sync)
	# This suite uses mocked external services; keep it separate from coverage-check.
	$(BIN)/pytest tests/e2e/test_ingest_compile_read.py -q

.PHONY: coverage-ci
coverage-ci: ## Run backend CI tests with terminal, HTML, and XML coverage outputs
	$(BIN)/pytest \
		-m "not e2e and not postgres" \
		--cov=wikimind \
		--cov-branch \
		--cov-report=term-missing \
		--cov-report=html:htmlcov \
		--cov-report=xml:coverage.xml \
		-v

.PHONY: coverage-check
coverage-check: ## Run non-E2E tests with coverage (policy is configured in pyproject.toml)
	$(BIN)/pytest -m "not e2e" --cov=wikimind --cov-report=term-missing --cov-report=html --cov-report=xml:coverage.xml

##@ 🌐 FRONTEND (React + Vite)

.PHONY: frontend-install
frontend-install: ## Install frontend dependencies
	cd apps/web && npm install

.PHONY: frontend-dev
frontend-dev: ## Start Vite dev server on :5173
	cd apps/web && npm run dev

.PHONY: frontend-build
frontend-build: ## Build frontend production bundle
	cd apps/web && npm run build

.PHONY: generate-types
generate-types: ## Generate TypeScript types from OpenAPI schema
	cd apps/web && npx openapi-typescript ../../docs/openapi.yaml -o src/types/generated.ts

.PHONY: frontend-verify
frontend-verify: ## Run all frontend quality checks
	cd apps/web && npm run lint && npm run typecheck && npm run build

##@ 🖥️  DESKTOP (Electron shell)

.PHONY: desktop-install
desktop-install: ## Install Electron shell dependencies
	cd apps/desktop && npm install

.PHONY: desktop
desktop: ## Launch the Electron shell for local dev (requires apps/web/dist + .venv)
	cd apps/desktop && npm run dev

.PHONY: desktop-verify
desktop-verify: ## Run desktop typecheck + build (auto-installs deps if needed)
	@cd apps/desktop && [ -d node_modules ] || npm install
	cd apps/desktop && npm run typecheck && npm run build && npm test

##@ 🌐 BROWSER EXTENSION

.PHONY: extension-install
extension-install: ## Install browser extension dependencies
	cd apps/web-extension && npm install

.PHONY: extension-dev
extension-dev: ## Build extension with watch mode for development
	cd apps/web-extension && npm run dev

.PHONY: extension-build
extension-build: ## Build browser extension for production
	cd apps/web-extension && npm run build

.PHONY: extension-verify
extension-verify: ## Run extension quality checks (typecheck + build)
	@cd apps/web-extension && [ -d node_modules ] || npm install
	cd apps/web-extension && npm run typecheck && npm run build

.PHONY: extension-package
extension-package: extension-build ## Build extension and create submission-ready zip
	@VERSION=$$(jq -r .version apps/web-extension/manifest.json) && \
	cd apps/web-extension/dist && \
	rm -f ../wikimind-extension-v$$VERSION.zip && \
	zip -r ../wikimind-extension-v$$VERSION.zip . && \
	echo "Created apps/web-extension/wikimind-extension-v$$VERSION.zip"

##@ 🐳 DOCKER

.PHONY: docker-build
docker-build: ## Build the dev image used by docker-compose
	$(COMPOSE_CMD) build

.PHONY: docker-up
docker-up: ## Start the dev stack in the background (uses cached image)
	$(COMPOSE_CMD) up -d

.PHONY: docker-up-build
docker-up-build: ## Rebuild the image and start the dev stack in the background
	$(COMPOSE_CMD) up -d --build

.PHONY: docker-logs
docker-logs: ## Tail logs from all dev stack services
	$(COMPOSE_CMD) logs -f

.PHONY: docker-down
docker-down: ## Stop and remove the dev stack
	$(COMPOSE_CMD) down --remove-orphans
	$(COMPOSE_CMD) rm -f 2>/dev/null || true

##@ 🔄 PRODUCTION PARITY

PARITY_DB := postgresql+asyncpg://wikimind:wikimind@localhost:5434/wikimind
PARITY_REDIS := redis://localhost:6380

.PHONY: parity-up
parity-up: ## Start production-parity stack (Postgres + PgBouncer + Redis)
	@docker info >/dev/null 2>&1 || (echo "❌  Docker is not running" && exit 1)
	$(COMPOSE_CMD) -f docker-compose.parity.yml up -d --wait
	@echo "Production-parity stack running:"
	@echo "  Postgres (via PgBouncer): localhost:5434"
	@echo "  Redis: localhost:6380"

.PHONY: parity-down
parity-down: ## Stop production-parity stack
	$(COMPOSE_CMD) -f docker-compose.parity.yml down

.PHONY: parity-reset
parity-reset: ## Stop production-parity stack and wipe all data
	$(COMPOSE_CMD) -f docker-compose.parity.yml down -v

.PHONY: dev-parity
dev-parity: check-venv parity-up ## Run dev server against production-parity stack (PgBouncer + Redis)
	WIKIMIND_DATABASE_URL=$(PARITY_DB) \
	WIKIMIND_REDIS_URL=$(PARITY_REDIS) \
	$(BIN)/python -m alembic upgrade head
	WIKIMIND_DATABASE_URL=$(PARITY_DB) \
	WIKIMIND_REDIS_URL=$(PARITY_REDIS) \
	$(BIN)/honcho start -f Procfile.dev

.PHONY: test-parity
test-parity: parity-up ## Run tests against production-parity stack
	WIKIMIND_DATABASE_URL=$(PARITY_DB) \
	WIKIMIND_TEST_POSTGRES_URL=$(PARITY_DB) \
	WIKIMIND_REDIS_URL=$(PARITY_REDIS) \
	$(BIN)/pytest $(ARGS)

##@ 🚀 DEPLOY

.PHONY: deploy-up
deploy-up: ## Build and start the production stack
	$(COMPOSE_CMD) -f $(COMPOSE_PROD_FILE) up -d --build

.PHONY: deploy-stop
deploy-stop: ## Stop the production stack
	$(COMPOSE_CMD) -f $(COMPOSE_PROD_FILE) down

.PHONY: deploy-logs
deploy-logs: ## Tail logs from the production stack
	$(COMPOSE_CMD) -f $(COMPOSE_PROD_FILE) logs -f

.PHONY: deploy-ps
deploy-ps: ## Show production service status
	$(COMPOSE_CMD) -f $(COMPOSE_PROD_FILE) ps

.PHONY: fly-setup
fly-setup: ## Set up Fly.io infrastructure (app, volume, Postgres, secrets)
	./scripts/fly-setup.sh

##@ 🧪 TESTING

.PHONY: test
test: ## Run unit + integration tests with pytest
	$(BIN)/pytest

.PHONY: test-unit
test-unit: ## Run unit tests only
	$(BIN)/pytest tests/unit -v

.PHONY: test-integration
test-integration: ## Run integration tests only
	$(BIN)/pytest tests/integration -v

.PHONY: test-postgres-ci
test-postgres-ci: ## Run Postgres-only integration tests (requires WIKIMIND_TEST_POSTGRES_URL)
	$(BIN)/pytest tests/integration/test_postgres_integration.py -m postgres -v

.PHONY: test-schema-migration
test-schema-migration: ## Replay schema migration scenarios on local Postgres (use ARGS='fly-replay --schema-sql ...')
	./scripts/test_migration_0010.sh $(ARGS)

.PHONY: test-fly-schema-migration
test-fly-schema-migration: ## Dump current Fly Postgres schema/data and replay migration locally
	@$(MAKE) dump-fly-migration-fixtures
	@$(MAKE) test-schema-migration ARGS="fly-replay --schema-sql $(FLY_SCHEMA_SQL) --data-sql $(FLY_DATA_SQL)"

.PHONY: test-auth-multiuser
test-auth-multiuser: ## Run auth + multi-user isolation regression tests
	$(BIN)/pytest \
		tests/unit/test_auth.py \
		tests/unit/test_endpoint_user_id.py \
		tests/unit/test_linter_user_scoping.py \
		tests/unit/test_wikilink_user_scoping.py \
		tests/unit/test_user_scoping.py \
		tests/unit/test_query_service.py \
		tests/unit/test_services.py \
		tests/integration/test_multiuser_isolation.py \
		-v

.PHONY: coverage
coverage: ## Run tests with coverage report and HTML output
	$(BIN)/pytest --cov=wikimind --cov-report=term-missing --cov-report=html

.PHONY: test-matrix
test-matrix: ## Show how to run the LLM × document type benchmark
	@echo "Run a single matrix entry:"
	@echo "  python scripts/run_test_matrix.py --doc PATH --doc-type LABEL --question TEXT --provider PROVIDER"
	@echo ""
	@echo "See docs/test-matrix-results.md for results template and methodology."
	@echo "See scripts/README.md for full usage."

##@ 📚 DOCUMENTATION

.PHONY: export-openapi
export-openapi: ## Regenerate docs/openapi.yaml from the FastAPI app
	WIKIMIND_DEPLOYMENT_MODE=hosted WIKIMIND_BILLING__LEMON_SQUEEZY_API_KEY=dummy WIKIMIND_BILLING__LEMON_SQUEEZY_STORE_ID=0 WIKIMIND_BILLING__LEMON_SQUEEZY_WEBHOOK_SECRET=dummy uv run python scripts/export_openapi.py

.PHONY: check-openapi
check-openapi: ## Verify docs/openapi.yaml matches the FastAPI app
	WIKIMIND_DEPLOYMENT_MODE=hosted WIKIMIND_BILLING__LEMON_SQUEEZY_API_KEY=dummy WIKIMIND_BILLING__LEMON_SQUEEZY_STORE_ID=0 WIKIMIND_BILLING__LEMON_SQUEEZY_WEBHOOK_SECRET=dummy uv run python scripts/export_openapi.py --check

.PHONY: regenerate-adr-index
regenerate-adr-index: ## Regenerate docs/adr/README.md from ADR files
	uv run python scripts/regenerate_adr_index.py

.PHONY: check-adr-index
check-adr-index: ## Verify docs/adr/README.md is in sync with ADR files
	uv run python scripts/regenerate_adr_index.py --check

.PHONY: regenerate-readme-targets
regenerate-readme-targets: ## Regenerate README make-targets section from Makefile
	uv run python scripts/regenerate_readme_targets.py

.PHONY: check-readme-targets
check-readme-targets: ## Verify README make-targets section is in sync with Makefile
	uv run python scripts/regenerate_readme_targets.py --check

.PHONY: regenerate-docs
regenerate-docs: export-openapi regenerate-adr-index regenerate-readme-targets ## Regenerate all auto-generated docs

.PHONY: check-docs
check-docs: check-openapi check-adr-index check-readme-targets ## Verify all auto-generated docs are in sync

.PHONY: check-doc-sync
check-doc-sync: ## Run the co-change rule engine against the staged diff
	uv run python scripts/check_doc_sync.py

.PHONY: check-alembic
check-alembic: ## Verify Alembic has a single migration head (no branches)
	@HEAD_COUNT=$$(uv run alembic heads | grep -c ' (head)' || true); \
	if [ "$$HEAD_COUNT" -ne 1 ]; then \
		echo "ERROR: Multiple Alembic heads detected:"; \
		uv run alembic heads; \
		exit 1; \
	fi
	@echo "✓ Single Alembic head confirmed"

.PHONY: check-lockfile
check-lockfile: ## Verify uv.lock is in sync with pyproject.toml
	uv lock --check
	@echo "✓ uv.lock is in sync with pyproject.toml"

.PHONY: backfill-images
backfill-images: ## Extract images from existing PDFs that were ingested before image extraction
	$(PYTHON) scripts/backfill_images.py

.PHONY: backfill-images-dry-run
backfill-images-dry-run: ## Show which PDFs would be processed (no changes)
	$(PYTHON) scripts/backfill_images.py --dry-run

##@ 🗄️  DATABASE

.PHONY: db-reset
db-reset: ## Reset local SQLite database (recreated on next startup)
	rm -f ~/.wikimind/db/wikimind.db
	@echo "Database reset. Will be recreated on next startup."

##@ 🧹 CLEANUP

.PHONY: clean
clean: ## Remove caches, build artefacts, coverage files
	@echo "🧹  Cleaning workspace..."
	@echo "    removing __pycache__ directories"
	@find . -type d -name __pycache__ -exec rm -rf {} + 2>/dev/null || true
	@echo "    removing .mypy_cache"
	@find . -type d -name .mypy_cache -exec rm -rf {} + 2>/dev/null || true
	@echo "    removing .ruff_cache"
	@find . -type d -name .ruff_cache -exec rm -rf {} + 2>/dev/null || true
	@echo "    removing .pytest_cache"
	@find . -type d -name .pytest_cache -exec rm -rf {} + 2>/dev/null || true
	@echo "    removing *.egg-info"
	@find . -type d -name "*.egg-info" -exec rm -rf {} + 2>/dev/null || true
	@echo "    removing coverage files"
	@rm -rf htmlcov .coverage
	@echo "✅  Clean complete."

.PHONY: clean-all
clean-all: clean ## Remove everything including .venv
	@echo "🧹  Removing virtual environment..."
	@rm -rf $(VENV)
	@echo "✅  Full clean complete."
