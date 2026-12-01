# oec - build in the hw-cxx:1 image on the build VM (node 0):
#   docker run --rm --cpuset-cpus=0-13 --cpuset-mems=0 -u $(id -u):$(id -g) -v $PWD:/w -w /w hw-cxx:1 make
# Output: build/oec (static, runs on any x86-64 Linux, e.g. zlab Ubuntu 24.04).
CXX      ?= g++
CXXFLAGS ?= -O2 -g -std=c++17 -Wall -Wextra -Wno-missing-field-initializers -pthread
LDFLAGS  ?= -static
SRC      := $(wildcard src/*.cpp)
OBJ      := $(SRC:src/%.cpp=build/%.o)
TEST_SRC := $(wildcard test/*.cpp)

all: build/oec build/oec-stub

build/%.o: src/%.cpp src/oec.h include/trading_proto.h | build
	$(CXX) $(CXXFLAGS) -c -o $@ $<

build/oec: $(OBJ)
	$(CXX) $(CXXFLAGS) $(LDFLAGS) -o $@ $^

build/oec-stub: test/stub.cpp include/trading_proto.h | build
	$(CXX) $(CXXFLAGS) $(LDFLAGS) -o $@ $<

# Sanitizer build (dynamic; run it inside hw-cxx:1): make asan
build/oec-asan: $(SRC) src/oec.h include/trading_proto.h | build
	$(CXX) -O1 -g -std=c++17 -pthread -fsanitize=address,undefined -fno-omit-frame-pointer -o $@ $(SRC)

asan: build/oec-asan

build:
	mkdir -p build

clean:
	rm -rf build

.PHONY: all clean asan
