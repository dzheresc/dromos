# Trader reference model: unit tests, randomized checker, trsim. Build in hw-cxx:1 (the VM has no g++):
#   docker run --rm --cpuset-cpus=14-27 --cpuset-mems=1 -u $(id -u):$(id -g) -v $PWD/..:/w -w /w/model hw-cxx:1 make test
CXX ?= g++
CXXFLAGS ?= -std=c++17 -O2 -g -Wall -Wextra -Werror
OBJ ?= build
MODEL = strategy.cpp strategy.h ../include/trading_proto.h

all: $(OBJ)/test_strategy $(OBJ)/fuzz_strategy $(OBJ)/trsim
$(OBJ)/test_strategy: test_strategy.cpp $(MODEL) | $(OBJ)
	$(CXX) $(CXXFLAGS) -o $@ test_strategy.cpp strategy.cpp
$(OBJ)/fuzz_strategy: fuzz_strategy.cpp $(MODEL) | $(OBJ)
	$(CXX) $(CXXFLAGS) -o $@ fuzz_strategy.cpp strategy.cpp
$(OBJ)/trsim: trsim.cpp $(MODEL) | $(OBJ)
	$(CXX) $(CXXFLAGS) -o $@ trsim.cpp strategy.cpp
$(OBJ):
	mkdir -p $@
test: $(OBJ)/test_strategy $(OBJ)/fuzz_strategy $(OBJ)/trsim
	$(OBJ)/test_strategy
	$(OBJ)/fuzz_strategy -n 2000000 -seed 1
	$(OBJ)/fuzz_strategy -n 1000000 -seed 2 -shrink 1
	./test_trsim.sh $(OBJ)/trsim
clean:
	rm -rf $(OBJ)
.PHONY: all test clean
