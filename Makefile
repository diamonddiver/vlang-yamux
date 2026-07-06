.PHONY: test vet fmt build docker-test docker-build docker-vet

DOCKER_IMAGE ?= vlang-yamux
V_VERSION    ?= 6c94ce05b1820e552aa1369a884d5b089f2177ef

test:
	v test .

vet:
	v vet .

fmt:
	v fmt -w .

build:
	v -shared .

# Run the test+vet stage of the Dockerfile against the pinned V toolchain.
docker-test:
	sudo docker build --build-arg V_VERSION=$(V_VERSION) --target test -t $(DOCKER_IMAGE):test .

# Alias for docker-test: the "test" stage in the Dockerfile already runs
# both `v test .` and `v vet .` inside the container.
docker-vet: docker-test

# Build release artifacts (linux .so + windows .dll) with the pinned V
# toolchain and export them into ./dist via the scratch "artifacts" stage.
docker-build:
	sudo docker build --build-arg V_VERSION=$(V_VERSION) --target artifacts --output type=local,dest=./dist .
