# practice-pha infrastructure: a thin wrapper around the CloudFormation stacks and
# cosign. Requires an AWS login with a configured region. Most is configured here but
# requires some env variables that are provided automatically when invoking via the
# root Makefile.
#
# Stacks are deployed in order. Each imports only from stacks to its left, so tear down from right to left. 
#
#   make init					Sets up ECR registry, notifications via SNS and puts 	
#									secrets into Secrets Manager
#   make infrastructure			Sets up networking and ECS cluster
#   make release               	Deploys ECS tasks and dashboard - application updates
#									take this path
#   make secrets        	   	Pushes secrets into Secrets Manager
#   make sign				   	Signs image in ECR registry
#   make verify				   	Verifies image in ECR registry
#   make test				   	Workflow: Run smoke tests, acceptance tests and #							  		availability test
#   make test-smoke				Workflow: Run smoke tests
#   make test-acceptance		Workflow: Run acceptance (network configuration) tests
#   make test-availability		Workflow: Run HA tests
#   make $(META_ENV_PATH)      	Exports key data of stacks
#   make $(COSIGN_PUB)         	Exports public key locally
#   make deploy-*			   	Deploy different stacks
#
#
# Needs AWS CLI v2, jq and cosign.

# ----- Configuration ------------------------------------------------------------------
# --- Init
APP_NAME			:= example
APP_ENV_PATH		:= 
ENV					:= dev
DATA_PATH           := data/

# --- AWS
AWS_CLI_PATH        := .aws/
AWS_PROFILE         := default
AWS_PROFILE_IAM     := default

export AWS_PROFILE

# Stacks are split by scope and deployment stage
REGISTRY_CF         := cf-registry.yaml
REGISTRY_STACK      := $(APP_NAME)-registry
REGISTRY_EXPORT     := export-registry.json

SECRETS_CF          := cf-secrets.yaml
SECRETS_STACK       := $(APP_NAME)-$(ENV)-secrets
SECRETS_EXPORT      := export-secrets.json
SECRETS_ID          := $(APP_NAME)/$(ENV)/env

ALERTS_CF           := cf-alerts.yaml
ALERTS_STACK		:= $(APP_NAME)-alerts
ALERTS_EXPORT       := export-alerts.json
ALERTS_PARAMS       := cf-alerts.params.json

NETWORK_CF          := cf-network.yaml
NETWORK_STACK       := $(APP_NAME)-network
NETWORK_EXPORT      := export-network.json

INGRESS_CF          := cf-ingress.yaml
INGRESS_STACK       := $(APP_NAME)-ingress
INGRESS_EXPORT      := export-ingress.json

CLUSTER_CF          := cf-cluster.yaml
CLUSTER_STACK       := $(APP_NAME)-cluster
CLUSTER_EXPORT      := export-cluster.json

SERVICE_CF          := cf-service.yaml
SERVICE_STACK       := $(APP_NAME)-$(ENV)-service
SERVICE_EXPORT      := export-service.json

DASHBOARD_CF        := cf-dashboard.yaml
DASHBOARD_STACK     := $(APP_NAME)-dashboard
DASHBOARD_EXPORT    := export-dashboard.json

# --- App
REPOSITORY_NAME     := $(ENV)/$(APP_NAME)
IMAGE_TAG			:= $(shell git rev-parse --short HEAD)

COSIGN_PUB          := cosign.pub

APP_URI             ?= http://$(shell aws cloudformation describe-stacks \
        					--stack-name $(INGRESS_STACK) \
        					--query "Stacks[0].Outputs[?OutputKey=='LoadBalancerDNSName'].OutputValue" \
        					--output text)
ELB                 ?= $(shell aws cloudformation describe-stacks \
                            --stack-name $(INGRESS_STACK) \
                            --query "Stacks[0].Outputs[?OutputKey=='LoadBalancerDNSName'].OutputValue" \
                            --output text)

SHELL               := /bin/bash
.SHELLFLAGS         := -eu -o pipefail -c
.DELETE_ON_ERROR:
.FORCE:

# --- Helper
upper 	   = $(shell echo '$(1)' | tr a-z A-Z)
stack_name = $(or $($(call upper,$(1))_STACK),$(error No $(call upper,$(1))_STACK variable export for export-$(1).json))

# ----- Phony Targets ------------------------------------------------------------------
.DEFAULT_GOAL       := help
.PHONY: help init read secrets \
		docker-push docker-login sign verify \
		deploy-secrets deploy-registry deploy-alerts deploy-network deploy-ingress deploy-cluster deploy-service deploy-dashboard \
		test test-smoke test-acceptance test-availability \
		teardown-all teardown-infrastructure teardown-app \
		teardown-service teardown-cluster teardown-ingress teardown-registry teardown-network teardown-secrets teardown-alerts

init: deploy-registry deploy-secrets secrets $(META_ENV_PATH) deploy-alerts 
infrastructure: deploy-network deploy-ingress deploy-cluster 
release: deploy-service deploy-dashboard

test: test-smoke test-acceptance test-availability

teardown-app: teardown-service 
teardown-infrastructure: teardown-cluster teardown-ingress teardown-network
teardown-all: teardown-dashboard teardown-app teardown-infrastructure teardown-alerts teardown-registry teardown-secrets

help:
	@sed -n '1,/^$$/s/^# \{0,1\}//p' $(firstword $(MAKEFILE_LIST))


# ----- Recipes ------------------------------------------------------------------------
secrets: $(ENV_PATH)
	aws secretsmanager put-secret-value \
	    --secret-id $(SECRETS_ID) --secret-string file://$< \
		> /dev/null
	@echo "Updated $(SECRETS_ID) from $<"

export-%.json: .FORCE
	aws cloudformation describe-stacks \
	    --stack-name --stack-name $(call stack_name,$*) \
		--query 'Stacks[0].Outputs[].[OutputKey,OutputValue]' \
		--output json | jq 'map({(.OutputKey): .OutputValue}) | add' > $(DATA_PATH)$@


# ----- Image --------------------------------------------------------------------------
docker-push: docker-login export-registry.json
	REPOSITORY_URI=$$(jq -er .RepositoryURI $<) && \
	docker tag $(APP):$(IMAGE_TAG) $(REPOSITORY_URI):$(IMAGE_TAG) && \
	docker push $(REPOSITORY_URI):$(IMAGE_TAG)

docker-login: export-registry.json
	REPOSITORY_URI=$$(jq -er .RepositoryURI $<) && \
	aws ecr get-login-password \
		| docker login $(RegistryUri) --username AWS --password-stdin 

$(COSIGN_PUB): export-registry.json
	COSIGN_KEY=$$(jq -er .CosignKeyURI $<) && \
	cosign public-key --key $(COSIGN_KEY) > $@

sign: export-registry.json
	REPOSITORY_URI=$$(jq -er .RepositoryURI $<) && \
	COSIGN_KEY=$$(jq -er .CosignKeyURI $<) && \
	DIGEST=$$(aws ecr describe-images \
	    --repository-name $(REPOSITORY_NAME) --image-ids imageTag=$(IMAGE_TAG) \
		--query 'imageDetails[0].imageDigest' --output text) && \
	cosign sign --yes --key $(COSIGN_KEY) $(REPOSITORY_URI)@$$DIGEST

verify: export-registry.json
	REPOSITORY_URI=$$(jq -er .RepositoryURI $<) && \
	COSIGN_KEY=$$(jq -er .CosignKeyURI $<) && \
	DIGEST=$$(aws ecr describe-images \
	    --repository-name $(REPOSITORY_NAME) --image-ids imageTag=$(IMAGE_TAG) \
		--query 'imageDetails[0].imageDigest' --output text) && \
	cosign verify --key $(COSIGN_KEY) $(REPOSITORY_URI)@$$DIGEST


# ----- Deploy -------------------------------------------------------------------------
deploy-secrets:
	AWS_PROFILE=$(AWS_PROFILE_IAM) aws cloudformation deploy \
		--template-file $(SECRETS_CF) \
		--stack-name $(SECRETS_STACK) \
		--capabilities CAPABILITY_IAM \
		--no-fail-on-empty-changeset \
		--parameter-overrides AppName=$(APP) Environment=$(ENV) \
		--tags project=$(PROJECT) app=$(APP) env=$(ENV)

deploy-registry:
	AWS_PROFILE=$(AWS_PROFILE_IAM) aws cloudformation deploy \
		--template-file $(REGISTRY_CF) \
		--stack-name $(REGISTRY_STACK) \
		--capabilities CAPABILITY_IAM \
		--no-fail-on-empty-changeset \
		--parameter-overrides ProjectName=$(PROJECT) RepositoryName=$(REPOSITORY_NAME) \
		--tags project=$(PROJECT)

deploy-alerts:
	AWS_PROFILE=$(AWS_PROFILE_IAM) aws cloudformation deploy \
		--template-file $(ALERTS_CF) \
		--stack-name $(ALERTS_STACK) \
		--capabilities CAPABILITY_IAM \
		--no-fail-on-empty-changeset \
		--parameter-overrides ProjectName=$(PROJECT) \
		--parameter-overrides file://$(ALERTS_PARAMS) \
		--tags project=$(PROJECT)

deploy-network:
	AWS_PROFILE=$(AWS_PROFILE_IAM) aws cloudformation deploy \
		--template-file $(NETWORK_CF) \
		--stack-name $(NETWORK_STACK) \
		--capabilities CAPABILITY_IAM \
		--no-fail-on-empty-changeset \
		--parameter-overrides ProjectName=$(PROJECT) \
		--tags project=$(PROJECT)

deploy-ingress:
	AWS_PROFILE=$(AWS_PROFILE_IAM) aws cloudformation deploy \
		--template-file $(INGRESS_CF) \
		--stack-name $(INGRESS_STACK) \
		--capabilities CAPABILITY_IAM \
		--no-fail-on-empty-changeset \
		--parameter-overrides ProjectName=$(PROJECT) NetworkStackName=$(NETWORK_STACK) AlertsStackName=$(ALERTS_STACK) \
		--tags project=$(PROJECT)

deploy-cluster:
	AWS_PROFILE=$(AWS_PROFILE_IAM) aws cloudformation deploy \
		--template-file $(CLUSTER_CF) \
		--stack-name $(CLUSTER_STACK) \
		--capabilities CAPABILITY_IAM \
		--no-fail-on-empty-changeset \
		--parameter-overrides ProjectName=$(PROJECT) NetworkStackName=$(NETWORK_STACK) AlertsStackName=$(ALERTS_STACK) \
		--tags project=$(PROJECT)

deploy-service:
	$(eval $@_AZs := $(shell aws cloudformation list-exports \
		--query "Exports[?Name=='$(NETWORK_STACK)-AvailabilityZones'].Value" \
		--output text))
	$(eval $@_IMAGE_DIGEST := $(shell aws ecr describe-images \
        --repository-name $(REPOSITORY_NAME) --image-ids imageTag=$(IMAGE_TAG) \
        --query "imageDetails[0].imageDigest" \
		--output text))
	@echo AZs: $($@_AZs)
	@echo IMAGE_DIGEST: 
	AWS_PROFILE=$(AWS_PROFILE_IAM) aws cloudformation deploy \
		--template-file $(SERVICE_CF) \
		--stack-name $(SERVICE_STACK) \
		--capabilities CAPABILITY_IAM \
		--no-fail-on-empty-changeset \
		--parameter-overrides ProjectName=$(PROJECT) NetworkStackName=$(NETWORK_STACK) IngressStackName=$(INGRESS_STACK) ClusterStackName=$(CLUSTER_STACK) SecretsStackName=$(SECRETS_STACK) AlertsStackName=$(ALERTS_STACK) RepositoryURI=$(REPOSITORY_URI) ImageDigest=$($@_IMAGE_DIGEST) AvailabilityZones=$($@_AZs) AppPort=$(APP_PORT) \
		--tags project=$(PROJECT) app=$(APP) env=$(ENV)

deploy-dashboard:
	AWS_PROFILE=$(AWS_PROFILE_IAM) aws cloudformation deploy \
		--template-file $(DASHBOARD_CF) \
		--stack-name $(DASHBOARD_STACK) \
		--capabilities CAPABILITY_IAM \
		--no-fail-on-empty-changeset \
		--parameter-overrides ProjectName=$(PROJECT) IngressStackName=$(INGRESS_STACK) ServiceStackName=$(SERVICE_STACK) ClusterStackName=$(CLUSTER_STACK) \
		--tags project=$(PROJECT)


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
test-smoke:
	source ./test-smoke.sh "$(APP_URI)" "$(CLUSTER_STACK)" "$(SERVICE_STACK)"

test-acceptance:
	source ./test-reachability.sh "$(SERVICE_STACK)"

test-availability:
	source ./test-availability.sh "$(APP_URI)" "$(CLUSTER_STACK)" $(shell jq ".FAULT_INJECTION_TOKEN" $(ENV_PATH))
