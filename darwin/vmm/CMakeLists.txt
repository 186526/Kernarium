# SPDX-License-Identifier: GPL-2.0-or-later
#
# The HVF monitor is the Rust workspace beside this file. build.sh reduces it
# to one relocatable object, which darwin/emulator embeds, so this directory
# owns a custom target rather than a compiled library.

# The workspace builds one object per tree. The triple and the platform tag
# follow UML_APPLE_PLATFORM, and the floor the object records is the tree's
# deployment target, which cmake/toolchains/Apple.cmake fixes per platform.
if(UML_APPLE_PLATFORM STREQUAL "macos")
    set(_uml_hvf_vmm_triple aarch64-apple-darwin)
    set(_uml_hvf_vmm_platform macos)
elseif(UML_APPLE_PLATFORM MATCHES "^ios($|-16$)")
    set(_uml_hvf_vmm_triple aarch64-apple-ios)
    # ios-16 is the same device slice at a lower floor; build.sh names the
    # slice platform, and the floor travels in --min-version.
    set(_uml_hvf_vmm_platform ios)
else()
    set(_uml_hvf_vmm_triple aarch64-apple-ios-sim)
    set(_uml_hvf_vmm_platform ios-simulator)
endif()

# A custom target is required rather than a custom command: a command's OUTPUT
# in this directory is not a known rule in darwin/emulator, which consumes the
# object. The object is a byproduct a consumer names through the target
# property below.
set(_uml_hvf_vmm_object "${CMAKE_CURRENT_BINARY_DIR}/hvf_vmm.o")
# build.sh derives HVF_SYS_IOS_LIBRARY_DIR from UML_DEPENDENCY_SOURCE_ROOT, so
# the path is resolved there and not a second time here. The variable is
# forwarded only when this configure saw it, which keeps the default in one
# place.
set(_uml_hvf_vmm_environment)
if(DEFINED ENV{UML_DEPENDENCY_SOURCE_ROOT})
    list(APPEND _uml_hvf_vmm_environment
        "${CMAKE_COMMAND}" -E env
        "UML_DEPENDENCY_SOURCE_ROOT=$ENV{UML_DEPENDENCY_SOURCE_ROOT}")
endif()
add_custom_target(uml_hvf_vmm_rust
    COMMAND ${_uml_hvf_vmm_environment}
        "${CMAKE_CURRENT_SOURCE_DIR}/build.sh"
        --target "${_uml_hvf_vmm_triple}"
        --platform "${_uml_hvf_vmm_platform}"
        --min-version "${CMAKE_OSX_DEPLOYMENT_TARGET}"
        --output "${_uml_hvf_vmm_object}"
        --build-dir "${CMAKE_CURRENT_BINARY_DIR}/cargo"
    BYPRODUCTS "${_uml_hvf_vmm_object}"
    COMMENT "Building the HVF virtual machine monitor for ${_uml_hvf_vmm_triple}"
    VERBATIM)
set_target_properties(uml_hvf_vmm_rust PROPERTIES
    UML_HVF_VMM_OBJECT "${_uml_hvf_vmm_object}")
# The folder is under darwin/, so the architecture audit requires this
# declaration; emulator is the layer of the archive the object joins.
uml_declare_architecture_target(uml_hvf_vmm_rust emulator)
