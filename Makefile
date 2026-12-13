# Make Infrastructure: a wrapper around the CloudFormation stacks, image repository and 
# cosign. Requires an AWS login with a configured region. All can be configured here or # overwritten by invoking the Makefile with parameter overrides.
#
# Stacks are deployed in order. Each imports only from stacks to its left, so tear down # from right to left. 
#
#   make init					Sets up ECR registry, notifications via SNS and puts 	
#									secrets into Secrets Manager
#   make infrastructure			Sets up networking and ECS cluster
#   make release               	Deploys ECS tasks and dashboard - application updates
#									take this path
#   make post-secrets        	Pushes secrets into Secrets Manager
#   make sign				   	Signs image in ECR registry
#   make verify				   	Verifies image in ECR registry
#   make test				   	Workflow: Run smoke tests, acceptance tests and #							  		availability test
#   make test-smoke				Workflow: Run smoke tests
#   make test-acceptance		Workflow: Run acceptance (network configuration) tests
#   make test-availability		Workflow: Run HA tests
#   make $(META_ENV_PATH)      	Exports key data of stacks
#   make $(COSIGN_PUB)         	Exports public key locally
#   make deploy-*			   	Deploy different stacks, depends on *_STACK variable
#   make export-*               Export different stacks, depends on *_STACK variable
#
#
# Needs AWS CLI v2, jq and cosign.


# ----- Configuration ------------------------------------------------------------------
# --- Make
SHELL               := /bin/bash
.SHELLFLAGS         := -eu -o pipefail -c
.DELETE_ON_ERROR:
.FORCE:

# --- Init
APP_NAME			:= example
ENV					:= dev
REPOSITORY_NAME     := $(ENV)/$(APP_NAME)
IMAGE_TAG			:= $(shell git rev-parse --short HEAD)
READINESS_PATH      := /readyz
HEALTH_PATH			:= /healthz

DATA_DIR           	:= data
EXPORT_DIR          := export
TEMPLATE_DIR        := cloudformation-templates
APP_ENV_PATH		:= $(DATA_DIR)/.$(ENV).env
APP_SECRETS_PATH    := $(DATA_DIR)/secrets.$(ENV).json
ALERTS_PARAMS       := $(DATA_DIR)/cf-alerts-params.$(ENV).json
COSIGN_PUB          := $(EXPORT_DIR)/cosign.pub

# --- AWS
AWS_PROFILE         := default
AWS_PROFILE_IAM     := default

export AWS_PROFILE

# Stacks are split by scope and deployment stage
# Exports as own variables so they can be referred more concisely
REGISTRY_CF         := $(TEMPLATE_DIR)/cf-registry.yaml
REGISTRY_STACK      := $(APP_NAME)-registry
REGISTRY_EXPORT     := $(EXPORT_DIR)/registry.json

SECRETS_CF          := $(TEMPLATE_DIR)/cf-secrets.yaml
SECRETS_STACK       := $(APP_NAME)-$(ENV)-secrets
SECRETS_EXPORT      := $(EXPORT_DIR)/secrets.json

ALERTS_CF           := $(TEMPLATE_DIR)/cf-alerts.yaml
ALERTS_STACK		:= $(APP_NAME)-alerts
ALERTS_EXPORT       := $(EXPORT_DIR)/alerts.json

NETWORK_CF          := $(TEMPLATE_DIR)/cf-network.yaml
NETWORK_STACK       := $(APP_NAME)-network
NETWORK_EXPORT      := $(EXPORT_DIR)/network.json

INGRESS_CF          := $(TEMPLATE_DIR)/cf-ingress.yaml
INGRESS_STACK       := $(APP_NAME)-ingress
INGRESS_EXPORT      := $(EXPORT_DIR)/ingress.json

CLUSTER_CF          := $(TEMPLATE_DIR)/cf-cluster.yaml
CLUSTER_STACK       := $(APP_NAME)-cluster
CLUSTER_EXPORT      := $(EXPORT_DIR)/cluster.json

SERVICE_CF          := $(TEMPLATE_DIR)/cf-service.yaml
SERVICE_STACK       := $(APP_NAME)-$(ENV)-service
SERVICE_EXPORT      := $(EXPORT_DIR)/service.json

DASHBOARD_CF        := $(TEMPLATE_DIR)/cf-dashboard.yaml
DASHBOARD_STACK     := $(APP_NAME)-dashboard
DASHBOARD_EXPORT    := $(EXPORT_DIR)/dashboard.json

include $(APP_ENV_PATH)

# --- Helper
upper 	   = $(shell echo '$(1)' | tr a-z A-Z)
stack_name = $(or $($(call upper,$(1))_STACK),$(error No $(call upper,$(1))_STACK variable export for export-$(1).json))

# ----- Phony Targets ------------------------------------------------------------------
.DEFAULT_GOAL := help
.PHONY: help init read post-secrets \
		docker-push docker-login sign verify \
		deploy-secrets deploy-registry deploy-alerts deploy-network deploy-ingress deploy-cluster deploy-service deploy-dashboard \
		test test-smoke test-acceptance test-availability \
		teardown-all teardown-infrastructure teardown-app \
		teardown-service teardown-cluster teardown-ingress teardown-registry teardown-network teardown-secrets teardown-alerts

init: check-commands deploy-registry deploy-secrets post-secrets
infrastructure: deploy-alerts deploy-network deploy-ingress deploy-cluster 
release: docker-push sign deploy-service deploy-dashboard

test: test-smoke test-acceptance test-availability

teardown-app: teardown-service 
teardown-infrastructure: teardown-cluster teardown-ingress teardown-network
teardown-all: teardown-dashboard teardown-app teardown-infrastructure teardown-alerts teardown-registry teardown-secrets


# ----- Recipes ------------------------------------------------------------------------
help:
	@sed -n '1,/^$$/s/^# \{0,1\}//p' $(firstword $(MAKEFILE_LIST))

check-commands:
	source ./commands.sh

$(EXPORT_DIR)/%.json: .FORCE
	@mkdir -p $(@D)
	aws cloudformation describe-stacks \
	    --stack-name $(call stack_name,$*) \
		--query 'Stacks[0].Outputs[]' \
		--output json | jq 'map({(.OutputKey): .OutputValue}) | add' > $@

post-secrets: $(APP_SECRETS_PATH) $(SECRETS_EXPORT)
	SECRETS_ARN=$$(jq -er .SecretsArn $(SECRETS_EXPORT)) && \
	aws secretsmanager put-secret-value \
	    --secret-id $$SECRETS_ARN --secret-string file://$< \
		> /dev/null


# ----- Image --------------------------------------------------------------------------
docker-push: $(REGISTRY_EXPORT) docker-login
	REPOSITORY_URI=$$(jq -er .RepositoryURI $<) && \
	docker tag $(APP_NAME):$(IMAGE_TAG) $$REPOSITORY_URI:$(IMAGE_TAG) && \
	docker push $$REPOSITORY_URI:$(IMAGE_TAG)

docker-login: $(REGISTRY_EXPORT)
	REGISTRY_URI=$$(jq -er .RegistryURI $<) && \
	aws ecr get-login-password \
		| docker login $$REGISTRY_URI --username AWS --password-stdin 

$(COSIGN_PUB): $(REGISTRY_EXPORT)
	COSIGN_KEY=$$(jq -er .CosignKeyURI $<) && \
	cosign public-key --key $$COSIGN_KEY > $@

sign: $(REGISTRY_EXPORT)
	REPOSITORY_URI=$$(jq -er .RepositoryURI $<) && \
	COSIGN_KEY=$$(jq -er .CosignKeyURI $<) && \
	DIGEST=$$(aws ecr describe-images \
	    --repository-name $(REPOSITORY_NAME) --image-ids imageTag=$(IMAGE_TAG) \
		--query 'imageDetails[0].imageDigest' --output text) && \
	cosign sign --yes --key $$COSIGN_KEY $$REPOSITORY_URI@$$DIGEST

verify: $(REGISTRY_EXPORT)
	REPOSITORY_URI=$$(jq -er .RepositoryURI $<) && \
	COSIGN_KEY=$$(jq -er .CosignKeyURI $<) && \
	DIGEST=$$(aws ecr describe-images \
	    --repository-name $(REPOSITORY_NAME) --image-ids imageTag=$(IMAGE_TAG) \
		--query 'imageDetails[0].imageDigest' --output text) && \
	cosign verify --key $$COSIGN_KEY $$REPOSITORY_URI@$$DIGEST


# ----- Deploy -------------------------------------------------------------------------
deploy-secrets:
	AWS_PROFILE=$(AWS_PROFILE_IAM) aws cloudformation deploy \
		--template-file $(SECRETS_CF) \
		--stack-name $(SECRETS_STACK) \
		--capabilities CAPABILITY_IAM \
		--no-fail-on-empty-changeset \
		--parameter-overrides AppName=$(APP_NAME) Environment=$(ENV) \
		--tags project=$(APP_NAME) app=$(APP_NAME) env=$(ENV)

deploy-registry:
	AWS_PROFILE=$(AWS_PROFILE_IAM) aws cloudformation deploy \
		--template-file $(REGISTRY_CF) \
		--stack-name $(REGISTRY_STACK) \
		--capabilities CAPABILITY_IAM \
		--no-fail-on-empty-changeset \
		--parameter-overrides ProjectName=$(APP_NAME) RepositoryName=$(REPOSITORY_NAME) \
		--tags project=$(APP_NAME)

deploy-alerts:
	AWS_PROFILE=$(AWS_PROFILE_IAM) aws cloudformation deploy \
		--template-file $(ALERTS_CF) \
		--stack-name $(ALERTS_STACK) \
		--capabilities CAPABILITY_IAM \
		--no-fail-on-empty-changeset \
		--parameter-overrides ProjectName=$(APP_NAME) \
		--parameter-overrides file://$(ALERTS_PARAMS) \
		--tags project=$(APP_NAME)

deploy-network:
	AWS_PROFILE=$(AWS_PROFILE_IAM) aws cloudformation deploy \
		--template-file $(NETWORK_CF) \
		--stack-name $(NETWORK_STACK) \
		--capabilities CAPABILITY_IAM \
		--no-fail-on-empty-changeset \
		--parameter-overrides ProjectName=$(APP_NAME) \
		--tags project=$(APP_NAME)

deploy-ingress:
	AWS_PROFILE=$(AWS_PROFILE_IAM) aws cloudformation deploy \
		--template-file $(INGRESS_CF) \
		--stack-name $(INGRESS_STACK) \
		--capabilities CAPABILITY_IAM \
		--no-fail-on-empty-changeset \
		--parameter-overrides ProjectName=$(APP_NAME) NetworkStackName=$(NETWORK_STACK) AlertsStackName=$(ALERTS_STACK) \
		--tags project=$(APP_NAME)

deploy-cluster:
	AWS_PROFILE=$(AWS_PROFILE_IAM) aws cloudformation deploy \
		--template-file $(CLUSTER_CF) \
		--stack-name $(CLUSTER_STACK) \
		--capabilities CAPABILITY_IAM \
		--no-fail-on-empty-changeset \
		--parameter-overrides ProjectName=$(APP_NAME) NetworkStackName=$(NETWORK_STACK) AlertsStackName=$(ALERTS_STACK) \
		--tags project=$(APP_NAME)

deploy-service:	$(NETWORK_EXPORT) $(REGISTRY_EXPORT)
	$(eval $@_IMAGE_DIGEST := $(shell aws ecr describe-images \
        --repository-name $(REPOSITORY_NAME) --image-ids imageTag=$(IMAGE_TAG) \
        --query "imageDetails[0].imageDigest" \
		--output text))
	AZs=$$(jq -er .AvailabilityZones $(NETWORK_EXPORT)) && \
	REPOSITORY_URI=$$(jq -er .RepositoryURI $(REGISTRY_EXPORT)) && \
	AWS_PROFILE=$(AWS_PROFILE_IAM) aws cloudformation deploy \
		--template-file $(SERVICE_CF) \
		--stack-name $(SERVICE_STACK) \
		--capabilities CAPABILITY_IAM \
		--no-fail-on-empty-changeset \
		--parameter-overrides ProjectName=$(APP_NAME) NetworkStackName=$(NETWORK_STACK) IngressStackName=$(INGRESS_STACK) ClusterStackName=$(CLUSTER_STACK) SecretsStackName=$(SECRETS_STACK) AlertsStackName=$(ALERTS_STACK) RepositoryURI=$$REPOSITORY_URI ImageDigest=$($@_IMAGE_DIGEST) AvailabilityZones=$$AZs AppPort=$(APP_PORT) \
		--tags project=$(APP_NAME) app=$(APP_NAME) env=$(ENV)

deploy-dashboard:
	AWS_PROFILE=$(AWS_PROFILE_IAM) aws cloudformation deploy \
		--template-file $(DASHBOARD_CF) \
		--stack-name $(DASHBOARD_STACK) \
		--capabilities CAPABILITY_IAM \
		--no-fail-on-empty-changeset \
		--parameter-overrides ProjectName=$(APP_NAME) IngressStackName=$(INGRESS_STACK) ServiceStackName=$(SERVICE_STACK) ClusterStackName=$(CLUSTER_STACK) \
		--tags project=$(APP_NAME)


# ----- Teardown -----------------------------------------------------------------------
teardown-secrets:
	AWS_PROFILE=$(AWS_PROFILE_IAM) aws cloudformation delete-stack \
		--stack-name $(SECRETS_STACK)
	AWS_PROFILE=$(AWS_PROFILE_IAM) aws cloudformation wait stack-delete-complete \
		--stack-name $(SECRETS_STACK) \

teardown-registry:
	AWS_PROFILE=$(AWS_PROFILE_IAM) aws cloudformation delete-stack \
		--stack-name $(REGISTRY_STACK)
	AWS_PROFILE=$(AWS_PROFILE_IAM) aws cloudformation wait stack-delete-complete \
		--stack-name $(REGISTRY_STACK)

teardown-alerts:
	AWS_PROFILE=$(AWS_PROFILE_IAM) aws cloudformation delete-stack \
		--stack-name $(ALERTS_STACK)
	AWS_PROFILE=$(AWS_PROFILE_IAM) aws cloudformation wait stack-delete-complete \
		--stack-name $(ALERTS_STACK)

teardown-network:
	AWS_PROFILE=$(AWS_PROFILE_IAM) aws cloudformation delete-stack \
		--stack-name $(NETWORK_STACK)
	AWS_PROFILE=$(AWS_PROFILE_IAM) aws cloudformation wait stack-delete-complete \
		--stack-name $(NETWORK_STACK)

teardown-service:
	AWS_PROFILE=$(AWS_PROFILE_IAM) aws cloudformation delete-stack \
		--stack-name $(SERVICE_STACK)
	AWS_PROFILE=$(AWS_PROFILE_IAM) aws cloudformation wait stack-delete-complete \
		--stack-name $(SERVICE_STACK)

teardown-cluster:
	AWS_PROFILE=$(AWS_PROFILE_IAM) aws cloudformation delete-stack \
		--stack-name $(CLUSTER_STACK)
	AWS_PROFILE=$(AWS_PROFILE_IAM) aws cloudformation wait stack-delete-complete \
		--stack-name $(CLUSTER_STACK)

teardown-ingress:
	AWS_PROFILE=$(AWS_PROFILE_IAM) aws cloudformation delete-stack \
		--stack-name $(INGRESS_STACK)
	AWS_PROFILE=$(AWS_PROFILE_IAM) aws cloudformation wait stack-delete-complete \
		--stack-name $(INGRESS_STACK)

teardown-dashboard:
	AWS_PROFILE=$(AWS_PROFILE_IAM) aws cloudformation delete-stack \
		--stack-name $(DASHBOARD_STACK)
	AWS_PROFILE=$(AWS_PROFILE_IAM) aws cloudformation wait stack-delete-complete \
		--stack-name $(DASHBOARD_STACK)


# ----- Testing ------------------------------------------------------------------------
test-smoke: $(INGRESS_EXPORT)
	APP_URI=$$(jq -er .LoadBalancerDNSName $<) && \
	source ./tests/test-smoke.sh "$$APP_URI" "$(HEALTH_PATH)" "$(CLUSTER_STACK)" "$(SERVICE_STACK)"

test-acceptance:
	source ./tests/test-reachability.sh "$(SERVICE_STACK)"

test-availability: $(INGRESS_EXPORT)
	APP_URI=$$(jq -er .LoadBalancerDNSName $<) && \
	source ./tests/test-availability.sh "$$APP_URI" "$(CLUSTER_STACK)" $(shell jq ".FAULT_INJECTION_TOKEN" $(APP_SECRETS_PATH))
