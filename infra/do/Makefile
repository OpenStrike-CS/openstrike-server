# cs_server/infra/do: operator entry points.
#
#   make init      download the DO provider (free)
#   make plan      preview, creates nothing (free)
#   make validate  fmt -check + validate (free, no credentials needed)
#   make apply     PROMPTS, prints cost, then creates billable resources
#   make probe     A2S smoke + H5 artifact gate (needs a live droplet)
#   make destroy   tear down every resource the module created
#
# L6 / approval gate (structural):
#   `apply` REFUSES to run when stdin is not a terminal, so a skill, a CI job
#   or a chained shell command cannot invoke it. The operator must type
#   "apply" at the prompt in the session that spends the money.
SHELL := /bin/bash
TF    ?= terraform
PLAN  := tmp/plan.tfplan

.DEFAULT_GOAL := help
.PHONY: help init validate fmt plan apply probe destroy secret-scan

help:
	@grep -E '^#   make' Makefile | sed 's/^#   //'

init:
	@mkdir -p tmp
	$(TF) init -input=false

validate: fmt
	$(TF) validate

fmt:
	$(TF) fmt -recursive -check

plan: init
	$(TF) plan -input=false

# Cost table from digitalocean.com/pricing/droplets (verified 2026-12-06):
# bundled basic plans, per-second billing, monthly cap applies.
apply:
	@set -euo pipefail; \
	if [ ! -t 0 ]; then \
		echo "REFUSED: apply needs an interactive terminal (approval gate, L6)."; \
		echo "         Run 'make plan', review it, then run 'make apply' yourself."; \
		exit 1; \
	fi; \
	if [ -z "$${TF_VAR_do_token:-}" ] && [ -z "$${DIGITALOCEAN_TOKEN:-}" ]; then \
		echo "REFUSED: no DO token. export TF_VAR_do_token=... first."; \
		exit 1; \
	fi; \
	if [ ! -f terraform.tfvars ]; then \
		echo "REFUSED: terraform.tfvars missing (copy terraform.tfvars.example)."; \
		exit 1; \
	fi; \
	mkdir -p tmp; \
	$(TF) init -input=false >/dev/null; \
	echo "== planning =="; \
	$(TF) plan -input=false -out=$(PLAN); \
	echo; \
	echo "== resources to create/change =="; \
	$(TF) show -no-color $(PLAN) | grep -E '^  # ' || echo "  (no changes)"; \
	echo; \
	size=$$($(TF) show -json $(PLAN) | python3 -c 'import json,sys; d=json.load(sys.stdin); rs=[r for r in d.get("planned_values",{}).get("root_module",{}).get("resources",[]) if r.get("type")=="digitalocean_droplet"]; print(rs[0]["values"].get("size","") if rs else "")'); \
	case "$$size" in \
		s-1vcpu-1gb) price=6.00 ;; \
		s-1vcpu-512mb-10gb) price=4.00 ;; \
		s-1vcpu-2gb) price=12.00 ;; \
		s-2vcpu-2gb) price=18.00 ;; \
		s-2vcpu-4gb) price=24.00 ;; \
		s-4vcpu-8gb) price=48.00 ;; \
		*) price="" ;; \
	esac; \
	echo "== estimated cost =="; \
	if [ -n "$$price" ]; then \
		printf '  droplet %s        USD %s / mo  (DO price table, 2026-12-06)\n' "$$size" "$$price"; \
	else \
		echo "  droplet $$size        PRICE UNKNOWN: check digitalocean.com/pricing/droplets"; \
	fi; \
	echo "  reserved IP            USD 0.00 while attached (verify if detached)"; \
	echo "  cloud firewall         USD 0.00"; \
	echo "  project / tags / DNS   USD 0.00"; \
	echo "  backups                +20% of droplet if enable_backups=true"; \
	echo "  bandwidth              1000 GiB/mo included with this plan"; \
	echo "  a full apply->probe->destroy smoke costs cents (per-second billing)"; \
	echo; \
	printf 'Type the word "apply" to create real, billable resources: '; \
	read -r answer < /dev/tty; \
	if [ "$$answer" != "apply" ]; then echo "aborted; nothing was created."; exit 1; fi; \
	$(TF) apply -input=false $(PLAN)

probe:
	@./probe.sh

# Destroy is destructive but not billable: still prompts. Terraform's own
# confirmation is kept (no -auto-approve) and stdin must be a terminal.
destroy:
	@set -euo pipefail; \
	if [ ! -t 0 ]; then echo "REFUSED: destroy needs an interactive terminal."; exit 1; fi; \
	echo "This deletes the droplet, reserved IP, firewall, project entry and DNS record."; \
	$(TF) destroy -input=false

# Grep the tracked tree for token/password patterns (validation gate 2.3).
secret-scan:
	@set -euo pipefail; \
	root="$$(cd ../../.. && pwd)"; \
	echo "secret scan: $$root/cs_server (comments excluded; .terraform/tmp/*.tfstate/*.tfvars skipped)"; \
	hits="$$( grep -rnE 'dop_v1_[0-9a-f]{64}|(do_token|rcon_password|frp_token)[[:space:]]*=[[:space:]]*"[^"]{8,}"' \
		--include='*.tf' --include='*.sh' --include='*.example' --include='Makefile' --include='*.yaml' \
		--exclude-dir=.terraform --exclude-dir=tmp --exclude='*.tfvars' "$$root/cs_server" \
		| grep -vE '^[^:]+:[0-9]+:[[:space:]]*#' || true )"; \
	if [ -n "$$hits" ]; then echo "$$hits"; echo "FAIL: hardcoded secret-looking assignment found"; exit 1; fi; \
	echo "PASS: no hardcoded secret assignments in tracked files"
