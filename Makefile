SHELL       := /bin/bash
.SHELLFLAGS += -e -u -o pipefail

export REPOSITORY_ROOT := $(CURDIR)
export IMAGE_NAME      ?= mailserver-testing:ci
export NAME            ?= $(IMAGE_NAME)


HPASS				   ?= password
SMTP 				   ?= localhost
FROM				   ?= user3@@example.test
TO					   ?= user3@example.test
MAKEFLAGS              += --no-print-directory
BATS_FLAGS             ?= --timing
BATS_PARALLEL_JOBS     ?= 2

.PHONY: ALWAYS_RUN

# -----------------------------------------------
# --- Generic Targets ---------------------------
# -----------------------------------------------

all: lint build generate-accounts tests clean

build: ALWAYS_RUN
	docker compose -f compose.yaml build
	@ docker build -f Containerfile --tag $(IMAGE_NAME) .

# `docker ps`:  Remove any lingering test containers
# `.gitignore`: Remove `test/duplicate_configs` and files copied via `make generate-accounts`
clean: ALWAYS_RUN
	-@ while read -r LINE; do CONTAINERS+=("$${LINE}"); done < <(docker ps -qaf name='^(dms-test|mail)_.*') ; \
		for CONTAINER in "$${CONTAINERS[@]}"; do docker rm -f "$${CONTAINER}"; done
	-@ while read -r LINE; do [[ $${LINE} =~ test/.+ ]] && FILES+=("/mnt$${LINE#test}"); done < .gitignore ; \
		docker run --rm -v "$(REPOSITORY_ROOT)/test/:/mnt" alpine ash -c "rm -rf $${FILES[@]}"

run-local-instance: ALWAYS_RUN
	bash -c 'sleep 8s ; ./setup.sh email add postmaster@example.test 123' &
	docker run --rm --interactive --tty --name dms-test_example \
		--env DMS_FQDN=mail.example.test \
		--env DMS_POSTFIX_INET_PROTOCOLS=ipv4 \
		--env DMS_DOVECOT_INET_PROTOCOLS=ipv4 \
		--env DMS_ENABLE_CLAMAV=0 \
		--env DMS_ENABLE_AMAVIS=0 \
		--env DMS_ENABLE_RSPAMD=0 \
		--env DMS_ENABLE_OPENDKIM=0 \
		--env DMS_ENABLE_OPENDMARC=0 \
		--env DMS_ENABLE_POLICYD_SPF=0 \
		--env DMS_ENABLE_SPAMASSASSIN=0 \
		--env DMS_SSL_TYPE=none \
		--env DMS_LOG_LEVEL=trace \
		$(IMAGE_NAME)

# -----------------------------------------------
# --- Tests  ------------------------------------
# -----------------------------------------------

generate-accounts: ALWAYS_RUN
	@ cp test/config/templates/postfix-accounts.cf test/config/postfix-accounts.cf
	@ cp test/config/templates/dovecot-masters.cf test/config/dovecot-masters.cf

tests: ALWAYS_RUN
# See https://github.com/docker-mailserver/docker-mailserver/pull/2857#issuecomment-1312724303
# on why `generate-accounts` is run before each set (TODO/FIXME)
	@ for DIR in tests/{serial,parallel/set{1,2,3,4}} ; do $(MAKE) generate-accounts "$${DIR}" ; done

tests/serial: ALWAYS_RUN
	@ shopt -s globstar ; ./test/bats/bin/bats $(BATS_FLAGS) test/$@/*.bats -x --print-output-on-failure

tests/parallel/set%: ALWAYS_RUN
	@ shopt -s globstar ; $(REPOSITORY_ROOT)/test/bats/bin/bats $(BATS_FLAGS) \
		--no-parallelize-within-files \
		--jobs $(BATS_PARALLEL_JOBS) \
		test/$@/**/*.bats -x --print-output-on-failure

test/%: ALWAYS_RUN
	@ shopt -s globstar nullglob ; ./test/bats/bin/bats $(BATS_FLAGS) test/tests/**/{$*,}.bats -x --print-output-on-failure

# -----------------------------------------------
# --- Lints -------------------------------------
# -----------------------------------------------

lint: ALWAYS_RUN
	@ docker run --rm -v "$${REPOSITORY_ROOT}:/tmp:ro" \
		--tmpfs /tmp/docs/site \
		--tmpfs /tmp/.git \
		--tmpfs /tmp/test/bats \
		--tmpfs /tmp/test/duplicate_configs \
		--tmpfs /tmp/test/helper/bats-assert \
		--tmpfs /tmp/test/helper/bats-support \
		--env "CONFIG_FILE_HADOLINT=/tmp/.github/linter/hadolint.yaml" \
		--env "CONFIG_FILE_ZIZMOR=/tmp/.github/linter/zizmor.yaml" \
		--env "FIND_COMMAND_SHELLCHECK=( -name *.sh -or -name *.bash -or -name *.bats -or -path ./rootfs/usr/local/bin/* -not -name *.py )" \
		ghcr.io/georglauterbach/linter:0.6.4
		--tmpfs /tmp/test/helper/bats-support \
		-e "ENABLE_ACTIONLINT=$${ENABLE_ACTIONLINT:-true}" \
		-e "ENABLE_EDITORCONFIG_CHECKER=$${ENABLE_EDITORCONFIG_CHECKER:-true}" \
		-e "ENABLE_HADOLINT=$${ENABLE_HADOLINT:-true}" \
		-e "ENABLE_SHELLCHECK=$${ENABLE_SHELLCHECK:-true}" \
		-e "ENABLE_YAMLLINT=$${ENABLE_YAMLLINT:-false}" \
		-e "ENABLE_ZIZMOR=$${ENABLE_ZIZMOR:-false}" \
		-e "HADOLINT_CONFIG=/tmp/.github/linter/hadolint.yaml" \
		-e "SHELLCHECK_CONFIG=/tmp/.shellcheckrc" \
		ghcr.io/georglauterbach/linter:0.5.0

testdovecotauth:
	#docker compose exec mailserver bash -c "doveadm auth test h3user@mission.lan $(HPASS)"
	@if res=$$(echo | openssl s_client -connect $(SMTP):465 -crlf 2>&1);  then \
		echo "Test $(SMTP):465 = ok"; \
	else \
		echo "Test $(SMTP):465 = failed: $$res "; \
	fi ;\
	if res=$$(echo | openssl s_client -connect $(SMTP):587 --starttls smtp 2>&1); then \
		echo "Test $(SMTP):587 = ok" ;\
	else \
		echo "Test $(SMTP):587 = failed: $$res ";\
	fi

testswaksdev:
	echo -e "======================\n test from container======================="
	# Testez sur le port 588 (STARTTLS)
	swaks --to $(TO) --from $(FROM) --server $(SMTP):588 --auth LOGIN --auth-user $(TO) --auth-password "$(HPASS)" --tls
	# Testez sur le port 465 (SMTPS)
	swaks --to $(TO) --from $(FROM) --server $(SMTP):466 --auth LOGIN --auth-user $(TO) --auth-password "$(HPASS)" --tls-on-connect
	#echo -e "======================\n test from OS ======================="
	# Test port 588 (STARTTLS)
	swaks --to $(TO) --from $(FROM) --server $(SMTP):588 --auth LOGIN --auth-user $(TO) --auth-password "$(HPASS)" --tls
	#swaks --to $(TO) --from $(FROM) --server $(SMTP):588 --auth SCRAM-SHA-256 --auth-user $(TO) --auth-password "$(HPASS)" --tls
	# Test port 466 (SMTPS)
	swaks --to $(TO) --from $(FROM) --server $(SMTP):466 --auth LOGIN --auth-user $(TO) --auth-password "$(HPASS)" --tls-on-connect
	#swaks --to $(TO) --from $(FROM) --server $(SMTP):466 --auth SCRAM-SHA-256 --auth-user $(TO) --auth-password "$(HPASS)" --tls-on-connect


testswaks:
	echo -e "======================\n test from container======================="
	# Testez sur le port 587 (STARTTLS)
	swaks --to $${TO} --from $${FROM} --server $(SMTP):587 --auth LOGIN --auth-user $${TO} --auth-password "$(HPASS)" --tls
	# Testez sur le port 465 (SMTPS)
	swaks --to $${TO} --from $${FROM} --server $(SMTP):465 --auth LOGIN --auth-user $${TO} --auth-password "$(HPASS)" --tls-on-connect
	#echo -e "======================\n test from OS ======================="
	# Test port 587 (STARTTLS)
	swaks --to $${TO} --from $${FROM} --server $(SMTP):587 --auth LOGIN --auth-user $${TO} --auth-password "$(HPASS)" --tls
	swaks --to $${TO} --from $${FROM} --server $(SMTP):587 --auth SCRAM-SHA-256 --auth-user $${TO} --auth-password "$(HPASS)" --tls
	# Test port 465 (SMTPS)
	swaks --to $${TO} --from $${FROM} --server $(SMTP):465 --auth LOGIN --auth-user $${TO} --auth-password "$(HPASS)" --tls-on-connect
	swaks --to $${TO} --from $${FROM} --server $(SMTP):465 --auth SCRAM-SHA-256 --auth-user $$${TO} --auth-password "$(HPASS)" --tls-on-connect

testmsmtp:
	@rsync -a --chmod=600 msmtprc /tmp/msmtprc ; \
	#echo -e "subject: [phoebe] title\n\nphoebe msg test" | msmtp --host=$(SMTP) --port=587 --user=$(FROM) --password=$(HPASS) --from=$(FROM) --tls=on h3user@mission.lan
	echo -e "Subject: [phoebe] title\n\nphoebe msg test" | msmtp -C /tmp/msmtprc --debug -a phoebe587 $(TO) --auth=login
	echo -e "Subject: [phoebe] title\n\nphoebe msg test" | msmtp -C /tmp/msmtprc --debug -a phoebe587 $(TO) --auth=cram-md5
	echo -e "Subject: [phoebe] title\n\nphoebe msg test" | msmtp -C /tmp/msmtprc --debug -a phoebe465 $(TO)

upload:
	docker buildx build --push --platform linux/amd64,linux/arm64 -t edgd1er/docker-mailserver:edge .
