.PHONY: test vet fmt build

test:
	v test .

vet:
	v vet .

fmt:
	v fmt -w .

build:
	v -shared .
