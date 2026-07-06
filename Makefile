.PHONY: test vet fmt build docker-test docker-build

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
	sudo docker build --target test -t vlang-yamux:test .

# Build release artifacts (linux .so + windows .dll) with the pinned V
# toolchain and export them into ./dist via the scratch "artifacts" stage.
docker-build:
	sudo docker build --target artifacts --output type=local,dest=dist .
