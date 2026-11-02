# Standalone build for quick iteration (Linux x86-64, needs /dev/kvm).
# The CMake build uses the same sources when JUNCTION_KVM is on.
ROOT := $(abspath ../..)
CXXFLAGS = -std=c++20 -O2 -g -Wall -Wextra -Wno-missing-field-initializers \
           -mfsgsbase -I$(ROOT)

all: kvm_enter_test

kvm_enter_test: kvm_enter_test.cc kvm.cc entry.S kvm.h
	g++ $(CXXFLAGS) -o $@ kvm_enter_test.cc kvm.cc entry.S

run: kvm_enter_test
	./kvm_enter_test

clean:
	rm -f kvm_enter_test

.PHONY: all run clean
