# AWS HA Multitier

## Requirements

### Packages

- make
- docker
- docker-buildx
- aws-cli
- jq
- curl


### Application Environment Variables

#### AWS

The three environment variables are set inside [deploy/AWS/cf-service.yaml](cf-service.yaml) as part of the ECS task definition.

### Testing

One part of the availability testing (see [deploy/AWS/test-availability.sh](test-availability.sh)) procedure requires a token to be generated and added to [.dev.env.json.example](.dev.env.json.example). This token allows triggering runtime failures.

The token implementation is naive, there is no real structure enforced. A simple 16 bit hex token suffices.
```shell
openssl rand -hex 16
```

## Usage

FIX:
- prod
- Variables
- Loops

- [ ] Add pull through cache (ECR::PullThroughCache)
- [ ] Add ForEach for other parts

- ECR Repository deployed as template, not yet own
- Secrets deployed separately from file
- Input app env vars and secrets and alert email in data path
- Env vars and secrets cant be easily provided dynamically for CF templates. ForEach loops can't render list entries. For now they need to be added one by one inside the service stack, later this may be provided by Terraform or via a custom, small renderer.
- Fault injection flow can be skipped - app surface testing ought to be done app side anyhow. The AWS URI can be exported and used app side.