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

FIX VARS:
- APP_PORT
- PROJECT vs. APP
- META_ENV_PATH content

FIX:
- prod
- Variables
- Loops