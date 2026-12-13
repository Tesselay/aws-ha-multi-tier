# AWS HA Multitier

AWS HA Multitier stack that can be imported as a submodule or cloned directly for a quick setup of containerized application on AWS in a High Availability environment.

Deploys a Load Balancer and Auto Scaling using ECS on EC2 instances. Deploys secrets and a ECR repository with immutable images and alerts on a wide selection of metrics. Images can be signed and verified using cosign with keys on AWS KMS.

Provides tests for general availablity, high availability and configurations. Most key variables can be set inside the Makefile or via data files inside the `data/` path. The example defaults of the Makefile can be overwritten ad-hoc, e.g. via a Makefile.

Take a look at [https://github.com/Tesselay/aws-ha-multi-tier-example](aws-ha-multi-tier-example) for a simple implementation example.

Do note that a HA setup can be costly; 2 AZs with a NAT Gateway, Auto Scaling Group of at least 2 instances, Load Balancer and alerts with all of it running constantly runs up around 100$ per month.

## Requirements 

### AWS Account
The deployment requires the invoking user to be authenticated to AWS with `aws login`. For now the deployment requires administrator access.

### Application Environment Variables & Secrets

Currently app environment and secret variable references still need to be provided inside the service stack manually as CloudFormation currently provides no easy way to read in files dynamically (e.g. ForEach can't produce lists). Later this may be provided by Terraform or via a custom, small renderer.

The input data files are kept inside the path specified via `DATA_PATH` in the Makefile.

### Testing

Most of the tests are AWS side, since that is the only surface this project can realistically verify. While basic smoke test endpoints can be provided via the `READINESS_PATH` and `HEALTH_PATH` variables through the Makefile, extensive application testing should happen app-side.

For that purpose the URL can be exported via `make $(INGRESS_EXPORT)`, which will generate a JSON export at the variables path, including the application URL as `LoadBalancerDNSName`.

#### Fault Injection

One part of the availability tests (see [test-availability.sh](test-availability.sh)) requires a token added to [secrets.dev.json](secrets.dev.json). This token allows triggering runtime failures.

This implements really specific app-side logic, of which an example can be seen at [https://github.com/Tesselay/aws-ha-multi-tier-example](aws-ha-multi-tier-example). The test can be skipped by just not providing a token.

### Image Registry

Container images are uploaded to a private ECR repository with immutability and signing/verification provided by cosign.

The repository is deployed as a template which will be triggered on upload, pull through caching of image import and replication.

### Secrets

Secrets are deployed separately from the CloudFormation template since their confidentality can't be kept otherwise. Further they are only referenced by their SecretsManager ARN and name.

The file used for inputting the secrets should be kept encrypted or the secrets provided through the AWS Management Console manually.

## Usage

A manual is included with the Makfile and can be output with `make` or `make help`. Running `make init` will also run a tool checker for used CLI tools.

## Going Further
- [ ] Use ForEach loops for other dynamic locations (e.g. for AvailabilityZones and their respective content).
- [ ] Add pull through cache (ECR::PullThroughCache).
- [ ] Use TerraForm or custom renderer for providing env vars to service stack.
- [ ] Use a CloudFormation service role with a permission boundary.