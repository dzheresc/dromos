# Reference model: unit tests and the randomized invariant run. Build in hw-cxx:1 (the VM has no g++):
#   docker run --rm --cpuset-cpus=14-27 --cpuset-mems=1 -u $(id -u):$(id -g) -v $PWD/..:/w -w /w/model hw-cxx:1 make test
CXX ?= g++
CXXFLAGS ?= -std=c++17 -O2 -g -Wall -Wextra -Werror
OBJ ?= build
ENGINE = match_engine.cpp match_engine.h md_book.h ../include/trading_proto.h

all: $(OBJ)/test_engine $(OBJ)/fuzz $(OBJ)/exsim
$(OBJ)/test_engine: test_engine.cpp $(ENGINE) | $(OBJ)
	$(CXX) $(CXXFLAGS) -o $@ test_engine.cpp match_engine.cpp
$(OBJ)/fuzz: fuzz.cpp $(ENGINE) | $(OBJ)
	$(CXX) $(CXXFLAGS) -o $@ fuzz.cpp match_engine.cpp
$(OBJ)/exsim: exsim.cpp $(ENGINE) | $(OBJ)
	$(CXX) $(CXXFLAGS) -o $@ exsim.cpp match_engine.cpp
$(OBJ):
	mkdir -p $@
test: $(OBJ)/test_engine $(OBJ)/fuzz
	$(OBJ)/test_engine
	$(OBJ)/fuzz -n 1000000 -seed 1
	$(OBJ)/fuzz -n 200000 -seed 2 -cap 64
clean:
	rm -rf $(OBJ)
.PHONY: all test clean
