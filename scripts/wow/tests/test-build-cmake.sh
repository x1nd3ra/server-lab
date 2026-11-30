#!/usr/bin/env bash
# Exercise both rebuild wrappers against a tiny CMake project with a late module.
set -euo pipefail
admin=$(cd -- "$(dirname -- "$0")/.." && pwd)/acore-admin.bash
root=$(mktemp -d)
trap 'rm -rf -- "$root"' EXIT
ACORE_ROOT="$root/acore"
ACORE_USER=$(id -un)
# shellcheck source=/dev/null
source "$admin"

# The fixture belongs to the test user. Check the sudo invocation and run locally.
sudo() {
    [[ $1 == -u && $2 == "$ACORE_USER" && $3 == -H ]] || return 1
    shift 3
    "$@"
}
pgrep() { return 1; }

src="$ACORE_ROOT/src"
build="$ACORE_ROOT/build"
prefix="$root/custom install"
mkdir -p "$src/modules"
cat > "$src/CMakeLists.txt" <<'CMAKE'
cmake_minimum_required(VERSION 3.16)
project(rebuild_fixture C CXX)
if(NOT SCRIPTS STREQUAL "static" OR NOT MODULES STREQUAL "static")
    message(FATAL_ERROR "Expected static scripts and modules")
endif()
file(GLOB sources "${CMAKE_CURRENT_SOURCE_DIR}/modules/*/*.cpp")
add_library(fixture STATIC core.c ${sources})
install(TARGETS fixture ARCHIVE DESTINATION lib)
CMAKE
printf 'int core(void) { return 1; }\n' > "$src/core.c"
cmake -S "$src" -B "$build" -DCMAKE_INSTALL_PREFIX="$prefix" \
    -DCMAKE_C_COMPILER="$(command -v "${CC:-cc}")" \
    -DCMAKE_CXX_COMPILER="$(command -v "${CXX:-c++}")" -DSCRIPTS=static -DMODULES=static
cache_options() {
    grep -E '^(CMAKE_(C_COMPILER|CXX_COMPILER|INSTALL_PREFIX)|MODULES|SCRIPTS):' "$build/CMakeCache.txt"
}
cache_options > "$root/original"
for cmd in wow-build wow-compile; do
    module=${cmd#wow-}
    mkdir "$src/modules/$module"
    printf 'int %s() { return 1; }\n' "$module" > "$src/modules/$module/$module.cpp"
    # CMake install compares timestamps at second precision. Model an earlier install.
    if [[ -e "$prefix/lib/libfixture.a" ]]; then
        touch -t 200001010000 "$prefix/lib/libfixture.a"
    fi
    "$cmd" 2
    cache_options > "$root/current"
    diff -u "$root/original" "$root/current"
    ar t "$prefix/lib/libfixture.a" > "$root/members"
    grep -Fx "$module.cpp.o" "$root/members"
done
printf 'Both rebuilds installed the new module and preserved the configured options.\n'
