message(STATUS "Building junction kvm (experimental)")

# Runs threads in KVM guest mode at the same addresses (docs/kvm-fork-plan.md).
add_library(junction_kvm
  kvm.cc
  entry.S
)

add_executable(kvm_enter_test
  kvm_enter_test.cc
)
target_compile_options(kvm_enter_test PRIVATE -mfsgsbase)
target_link_libraries(kvm_enter_test junction_kvm)

# Needs read/write access to /dev/kvm (the kvm group).
add_test(
  NAME kvm_enter_test
  COMMAND $<TARGET_FILE:kvm_enter_test>
)
