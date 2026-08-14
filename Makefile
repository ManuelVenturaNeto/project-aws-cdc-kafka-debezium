TF := terraform

INFRA    := -chdir=terraform/01-infra
IMAGES   := -chdir=terraform/02-images
PLATFORM := -chdir=terraform/03-platform

.PHONY: apply destroy

apply:
	$(TF) $(INFRA) init
	$(TF) $(INFRA) apply -auto-approve
	$(TF) $(IMAGES) init
	$(TF) $(IMAGES) apply -auto-approve
	$(TF) $(PLATFORM) init
	$(TF) $(PLATFORM) apply -auto-approve

destroy:
	$(TF) $(PLATFORM) destroy -auto-approve
	$(TF) $(IMAGES) destroy -auto-approve
	$(TF) $(INFRA) destroy -auto-approve
