# exlog / exctl - build in hw-cxx:1 on the build VM (node 0), static so they run on oldgamer:
#   docker run --rm --cpuset-cpus=0-13 --cpuset-mems=0 -u $(id -u):$(id -g) -v $PWD/..:/w -w /w/host hw-cxx:1 make
CXX      ?= g++
CXXFLAGS ?= -O2 -g -std=c++17 -Wall -Wextra -Wno-missing-field-initializers
LDFLAGS  ?= -static

all: build/exlog build/exctl

build/exlog: exlog.cpp fpgalog.h ../include/trading_proto.h
	mkdir -p build
	$(CXX) $(CXXFLAGS) $(LDFLAGS) -o $@ $<

build/exctl: exctl.cpp fpgactl.h fpgalog.h ../include/trading_proto.h
	mkdir -p build
	$(CXX) $(CXXFLAGS) $(LDFLAGS) -o $@ $<

test: build/exlog build/exctl
	./test_fake.sh build/exlog
	./test_exctl.sh build/exctl

clean:
	rm -rf build

.PHONY: all test clean
