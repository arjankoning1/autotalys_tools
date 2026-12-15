#!/usr/bin/env bash

set -euo pipefail

# Determine the AUTOTALYS_TOOLS installation directory independently
# of where the script is called from.

autotalys_tools_dir=$(cd "$(dirname "$0")" && pwd)
source_dir="$autotalys_tools_dir/source"
bin_dir="$autotalys_tools_dir/bin"

#
# Default compiler and compiler options.
#
FC=${FC:-gfortran}
FFLAGS=${FFLAGS:-"-w -O3"}

###############################################################################
# Command-line options
###############################################################################

for arg in "$@"; do
  case "$arg" in
    FC=*)
      FC=${arg#*=}
      ;;
    FFLAGS=*)
      FFLAGS=${arg#*=}
      ;;
    DATA_ROOT=*)
      echo "WARNING: DATA_ROOT is obsolete; set AUTOTALYS_HOME/TALYS_DIR/LIBRARIES_DIR at runtime." >&2
      ;;
    -h|--help)
      echo "Usage:"
      echo
      echo "  ./install_autotalys_tools.bash [FC=compiler] [FFLAGS=\"flags\"]"
      echo
      echo "Examples:"
      echo
      echo "  ./install_autotalys_tools.bash"
      echo "  ./install_autotalys_tools.bash FC=gfortran FFLAGS=\"-w -O3 -ffp-contract=off\""
      echo
      exit 0
      ;;
    *)
      echo "AUTOTALYS_TOOLS installation error: unknown argument:" >&2
      echo "  $arg" >&2
      exit 1
      ;;
  esac
done


###############################################################################
# Check installation
###############################################################################

if [[ ! -d "$source_dir" ]]; then
  echo "AUTOTALYS_TOOLS installation error: source directory not found:" >&2
  echo "  $source_dir" >&2
  exit 1
fi

if ! command -v "$FC" >/dev/null 2>&1; then
  echo "AUTOTALYS_TOOLS installation error: Fortran compiler not found:" >&2
  echo "  $FC" >&2
  exit 1
fi

###############################################################################
# Source files
###############################################################################

codes_f90=(
  ZAres
  driplist
  extrema
  globalCE
  interCE
  psycheCE
  naturaltables
)

codes_f=(
  njoycovx
)

#
# Check that all expected source files are present.
#
for code in "${codes_f90[@]}"; do
  if [[ ! -f "$source_dir/$code.f90" ]]; then
    echo "AUTOTALYS_TOOLS installation error: source file not found:" >&2
    echo "  $source_dir/$code.f90" >&2
    exit 1
  fi
done

for code in "${codes_f[@]}"; do
  if [[ ! -f "$source_dir/$code.f" ]]; then
    echo "AUTOTALYS_TOOLS installation error: source file not found:" >&2
    echo "  $source_dir/$code.f" >&2
    exit 1
  fi
done


###############################################################################
# Installation
###############################################################################

echo
echo "Installing AUTOTALYS_TOOLS"
echo "Installation directory: $autotalys_tools_dir"
echo "Fortran compiler:       $FC"
echo "Compiler options:       $FFLAGS"
echo

mkdir -p "$bin_dir"

#
# Split whitespace-separated compiler flags into an array (no shell evaluation).
#
flags=()
if [[ -n "$FFLAGS" ]]; then read -r -a flags <<< "$FFLAGS"; fi

#
# Build temporary executables; replace bin/ files only after all builds pass.
# Runtime paths are read by the programs from environment variables.
#
build_dir=$(mktemp -d "${TMPDIR:-/tmp}/autotalys_tools.XXXXXX")

trap 'rm -rf "$build_dir"' EXIT


###############################################################################
# Compile free-form Fortran 90 programs
###############################################################################

for code in "${codes_f90[@]}"; do

  echo "Compiling $code"

  "$FC" \
    ${flags[@]+"${flags[@]}"} \
    "$source_dir/$code.f90" \
    -o "$build_dir/$code"

  if [[ ! -x "$build_dir/$code" ]]; then
    echo "AUTOTALYS_TOOLS installation error: executable not created:" >&2
    echo "  $code" >&2
    exit 1
  fi

done


###############################################################################
# Compile fixed-form Fortran programs
###############################################################################

for code in "${codes_f[@]}"; do

  echo "Compiling $code"

  "$FC" \
    ${flags[@]+"${flags[@]}"} \
    "$source_dir/$code.f" \
    -o "$build_dir/$code"

  if [[ ! -x "$build_dir/$code" ]]; then
    echo "AUTOTALYS_TOOLS installation error: executable not created:" >&2
    echo "  $code" >&2
    exit 1
  fi

done


###############################################################################
# Install executables
###############################################################################

#
# Only replace the executables compiled above. Other scripts already present
# in bin/, such as autotalys, plot, plotall and run-errorj, are left untouched.
#

for code in "${codes_f90[@]}" "${codes_f[@]}"; do
  cp "$build_dir/$code" "$bin_dir/$code"
done
