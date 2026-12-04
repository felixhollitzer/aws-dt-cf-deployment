# Throwaway Dependency-Track test environments: one CloudFormation stack (dt-test-<ENV>) each.
# `make help` lists the targets. Works with GNU make 3.81 (macOS) and later.
#
# Variables (on the command line, e.g. `make up ENV=alice CIDRS=203.0.113.0/24`):
#   ENV            environment name (stack dt-test-<ENV>), required by most targets
#   CIDRS          IPv4 ranges allowed to reach port 443, comma-separated (required when creating)
#   TTL            hours until the instance is stopped (default 72; `make up` again to extend)
#   USERS          testers to create, comma-separated (creation only)
#   CI_KEY         true/false: team "ci" with an API key (creation only, default true)
#   INSTANCE_TYPE  t4g.large (default) or t4g.xlarge
#   VOLUME_GB      root volume size (creation only, default 40)
#   PARAMS         parameter file in the format of params.example.json (make variables win)
#   DEBUG=1        keep a failed stack for inspection (--disable-rollback)
#   OWNER          value of the owner tag (default: $USER)
#   NAME           username for `make user`
#   TAIL, SERVICE  for `make logs` (lines per container; apiserver, frontend, postgres or caddy)
#   REGION         AWS region (default eu-central-1); credentials come from the usual AWS CLI settings

REGION ?= eu-central-1
TTL ?= 72

CFN_LINT ?= cfn-lint
CHECKOV ?= checkov
SHELLCHECK ?= shellcheck

export REGION ENV TTL CIDRS USERS CI_KEY INSTANCE_TYPE VOLUME_GB PARAMS DEBUG OWNER NAME TAIL SERVICE DRY_RUN GRACE_HOURS

DT := scripts/dt.sh

.DEFAULT_GOAL := help
.PHONY: help up preview down list info cert admin user ci-key shell logs destroy-expired build lint

help:
	@echo "Environments (one CloudFormation stack each):"
	@echo "  make up ENV=x CIDRS=a.b.c.d/nn[,...] [TTL=72] [USERS=u1,u2] [DEBUG=1]"
	@echo "                              create, or update: extend TTL, change CIDRS or INSTANCE_TYPE"
	@echo "  make preview ENV=x ...      show the change set of 'up' without executing it"
	@echo "  make down ENV=x             delete the environment and all its data"
	@echo "  make list                   all dt-test-* stacks with their expiry"
	@echo "  make info ENV=x             stack outputs, instance state, certificate fingerprint"
	@echo "Access:"
	@echo "  make cert ENV=x             download the certificate to certs/<env>.pem"
	@echo "  make admin ENV=x            password of the break-glass user admin"
	@echo "  make user ENV=x NAME=u      initial password of a tester"
	@echo "  make ci-key ENV=x           API key of team ci"
	@echo "  make shell ENV=x            shell on the instance (Session Manager)"
	@echo "  make logs ENV=x [SERVICE=apiserver] [TAIL=100]"
	@echo "Maintenance:"
	@echo "  make destroy-expired [DRY_RUN=1]   delete all stacks past their expires-at tag"
	@echo "  make build                  embed files/ into template.yaml"
	@echo "  make lint                   embed check, cfn-lint, checkov, shellcheck"

up:
	@$(DT) up

preview:
	@$(DT) preview

down:
	@$(DT) down

list:
	@$(DT) list

info:
	@$(DT) info

cert:
	@$(DT) cert

admin:
	@$(DT) admin

user:
	@$(DT) user

ci-key:
	@$(DT) ci-key

shell:
	@$(DT) shell

logs:
	@$(DT) logs

destroy-expired:
	@scripts/destroy-expired.sh

build:
	@scripts/embed-files.sh template.yaml

lint:
	scripts/embed-files.sh --check template.yaml
	@size=$$(wc -c < template.yaml | tr -d ' '); \
	  if [ "$$size" -ge 51200 ]; then echo "template.yaml has $$size bytes (limit 51,200)"; exit 1; fi; \
	  echo "template.yaml: $$size bytes (limit 51,200)"
	$(CFN_LINT) --regions $(REGION) -- template.yaml
	$(CHECKOV) --quiet --compact --framework cloudformation -f template.yaml
	@if command -v $(SHELLCHECK) >/dev/null 2>&1; then \
	  echo "$(SHELLCHECK) files/*.sh scripts/*.sh"; $(SHELLCHECK) files/*.sh scripts/*.sh; \
	else echo "shellcheck not installed; skipped"; fi
