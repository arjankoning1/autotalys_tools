#!/usr/bin/env bash
# AUTOTALYS installer. Core build failures stop; optional failures are reported.
set -euo pipefail

# Resolve copies, the root symlink, and bin/install_autotalys.bash alike.
source_file="${BASH_SOURCE[0]}"
while [[ -L "$source_file" ]]; do
  link_dir="$(cd -P "$(dirname "$source_file")" && pwd)"
  target="$(readlink "$source_file")"
  case "$target" in /*) source_file="$target";; *) source_file="$link_dir/$target";; esac
done
script_dir="$(cd -P "$(dirname "$source_file")" && pwd)"
if [[ -d "$script_dir/talys" && -d "$script_dir/autotalys_tools" ]]; then
  autotalys="$script_dir"
elif [[ -d "$script_dir/../../talys" && -d "$script_dir/../source" ]]; then
  autotalys="$(cd "$script_dir/../.." && pwd -P)"
else
  echo "ERROR: Cannot find the AUTOTALYS installation root from $source_file" >&2
  exit 1
fi
bin="$autotalys/bin"
export autotalys bin
export FC="${FC:-gfortran}"
export FFLAGS="${FFLAGS:--w -O3 -ffp-contract=off}"
export JOBS="${JOBS:-8}"
export PREPRO_GRAPHICS="${PREPRO_GRAPHICS:-yes}"
# All processors/checkers are enabled by default and can be disabled independently.
export INSTALL_BNL="${INSTALL_BNL:-1}"
export INSTALL_PREPRO="${INSTALL_PREPRO:-1}"
export INSTALL_NJOY="${INSTALL_NJOY:-1}"
export INSTALL_FUDGE="${INSTALL_FUDGE:-1}"
export INSTALL_KIKA="${INSTALL_KIKA:-1}"
export INSTALL_OPENMC="${INSTALL_OPENMC:-1}"
export INSTALL_FNS="${INSTALL_FNS:-1}"
for name in INSTALL_BNL INSTALL_PREPRO INSTALL_NJOY INSTALL_FUDGE INSTALL_KIKA INSTALL_OPENMC INSTALL_FNS; do
  case "${!name}" in 0|1) ;; *) echo "ERROR: $name must be 0 or 1" >&2; exit 2;; esac
done
case "$JOBS" in ''|*[!0-9]*|0) echo 'ERROR: JOBS must be a positive integer' >&2; exit 2;; esac
case "$PREPRO_GRAPHICS" in yes|no) ;; *) echo 'ERROR: PREPRO_GRAPHICS must be yes or no' >&2; exit 2;; esac
mkdir -p "$bin" "$autotalys/logs/install"
cd "$autotalys"

link_executable() {
  local executable="$1" name
  [[ -f "$executable" && -x "$executable" ]] || return 0
  name="$(basename "$executable")"
  # The root installer is already exposed at the top level, not on PATH.
  [[ "$name" != install_autotalys.bash ]] || return 0
  if [[ -e "$bin/$name" && ! -L "$bin/$name" ]]; then
    echo "ERROR: Refusing to replace regular file: $bin/$name" >&2
    return 1
  fi
  ln -sfn "../${executable#"$autotalys/"}" "$bin/$name"
}
link_package() {
  local executable
  for executable in "$1"/*; do link_executable "$executable"; done
}

# Build core packages in their own shell: their errexit remains active.
for code in talys tefal tasman endftables autonorm autotalys_tools; do
  echo "***** Installing $code"
  installer="$autotalys/$code/install_${code}.bash"
  [[ -f "$installer" ]] || { echo "ERROR: Missing $installer" >&2; exit 1; }
  bash "$installer"
  [[ -d "$autotalys/$code/bin" ]] || { echo "ERROR: Missing $code/bin" >&2; exit 1; }
  link_package "$autotalys/$code/bin"
done
# AUTOENDF is scripts-only; absence is still an installation error.
[[ -d "$autotalys/autoendf/bin" ]] || { echo 'ERROR: Missing autoendf/bin' >&2; exit 1; }
link_package "$autotalys/autoendf/bin"
# Remove only the obsolete installer alias, never a user-created regular file.
if [[ -L "$bin/install_autotalys.bash" ]]; then rm "$bin/install_autotalys.bash"; fi

install_bnl() {
  local code
  cd "$autotalys/ENDF-utility-codes"
  mkdir -p bin
  for code in checkr fizcon psyche inter; do
    make -C "$code" clean
    # Force rebuilding: some upstream clean targets remove only object files.
    make -B -C "$code" FC="$FC" FFLAGS="$FFLAGS"
    test -x "$code/$code"
    mv "$code/$code" "bin/$code"
  done
  link_package "$autotalys/ENDF-utility-codes/bin"
}
install_prepro() {
  local source="$autotalys/PREPRO/source" executable
  # Override both core and graphics flags; do not edit upstream Makefiles.
  make -C "$source" clean
  make -C "$source" FORT="$FC" FC="$FC" FLAGS="$FFLAGS" FFLAGS="$FFLAGS" graphics="$PREPRO_GRAPHICS"
  make -C "$source" install FORT="$FC" FC="$FC" FLAGS="$FFLAGS" FFLAGS="$FFLAGS" graphics="$PREPRO_GRAPHICS"
  for executable in activate linear sigma1; do test -x "$source/../bin/$executable"; done
  if [[ "$PREPRO_GRAPHICS" == yes ]]; then
    test -x "$source/../bin/evalplot"
    test -x "$source/../bin/complot"
  fi
  link_package "$autotalys/PREPRO/bin"
}
install_njoy() {
  cd "$autotalys/NJOY2016"
  cmake -S . -B build -DCMAKE_BUILD_TYPE=Release -DCMAKE_Fortran_COMPILER="$FC"
  cmake --build build --parallel "$JOBS"
  test -x build/njoy
  link_executable "$autotalys/NJOY2016/build/njoy"
}
python311() {
  local candidate prefix version
  if [[ -n "${PYTHON311:-}" ]]; then
    "$PYTHON311" -c 'import sys; assert sys.version_info[:2] == (3,11)'
    printf '%s\n' "$PYTHON311"
    return
  fi
  if command -v python3.11 >/dev/null 2>&1 && python3.11 --version >/dev/null 2>&1; then
    command -v python3.11
    return
  fi
  if command -v pyenv >/dev/null 2>&1; then
    while IFS= read -r version; do
      case "$version" in 3.11.*)
        prefix="$(PYENV_VERSION="$version" pyenv prefix)"
        candidate="$prefix/bin/python3.11"
        if [[ -x "$candidate" ]] && "$candidate" --version >/dev/null 2>&1; then
          printf '%s\n' "$candidate"; return
        fi ;;
      esac
    done < <(pyenv versions --bare)
  fi
  echo 'ERROR: Working Python 3.11 not found; set PYTHON311=/path/to/python3.11' >&2
  return 1
}
install_fudge() {
  local python_exe executable
  cd "$autotalys/fudge"
  if [[ ! -x .venv/bin/python ]] || ! .venv/bin/python --version >/dev/null 2>&1; then
    python_exe="$(python311)"
    "$python_exe" -m venv .venv
  fi
  .venv/bin/python -m pip install --upgrade pip setuptools wheel
  if [[ "$(uname -s)" == Darwin ]]; then
    export CC="${CC:-/usr/bin/clang}"
    export CXX="${CXX:-/usr/bin/clang++}"
    export MAKEFLAGS="${MAKEFLAGS:+$MAKEFLAGS }CC=$CC CXX=$CXX"
  fi
  .venv/bin/python -m pip install .
  for executable in endf2gnds.py gnds2endf.py checkGNDS.py; do test -x ".venv/bin/$executable"; done
  # Import outside the source directory to verify the installed package.
  cd "$autotalys"
  "$autotalys/fudge/.venv/bin/python" -c 'import fudge, brownies'
}
install_kika() {
  local env_dir="$autotalys/.venvs/kika" python_exe
  if [[ ! -x "$env_dir/bin/python" ]] ||
     ! "$env_dir/bin/python" -c \
       'import sys; sys.exit(not ((3, 12) <= sys.version_info[:2] < (4, 0)))'
  then
    python_exe="${KIKA_PYTHON:-$HOME/.pyenv/versions/3.14.6/bin/python3}"
    "$python_exe" -c \
  'import sys; assert (3, 12) <= sys.version_info[:2] < (4, 0), "Kika requires Python >=3.12 and <4"'
    "$python_exe" -m venv "$env_dir"
  fi
  "$env_dir/bin/python" -m pip install --upgrade pip
  "$env_dir/bin/python" -m pip install "${KIKA_PACKAGE:-kika-nd}"
  "$env_dir/bin/kika" --help >/dev/null
  link_executable "$env_dir/bin/kika"
}
install_openmc() (
  local conda_exe="${OPENMC_CONDA:-}"
  local env_name="${OPENMC_ENV:-openmc}"
  local candidate=""

  if [[ -n "$conda_exe" ]]; then
    # An override may be an absolute path or a command on PATH.
    conda_exe="$(command -v "$conda_exe" || true)"
  else
    conda_exe="$(command -v conda || true)"
    [[ -z "$conda_exe" || -x "$conda_exe" ]] || conda_exe=""
    if [[ -z "$conda_exe" && -n "${CONDA_EXE:-}" && -x "$CONDA_EXE" ]]; then
      conda_exe="$CONDA_EXE"
    fi
    if [[ -z "$conda_exe" ]]; then
      for candidate in "$HOME/miniforge3/bin/conda" \
                       "$HOME/miniconda3/bin/conda" \
                       "$HOME/anaconda3/bin/conda"; do
        if [[ -x "$candidate" ]]; then
          conda_exe="$candidate"
          break
        fi
      done
    fi
  fi

  if [[ -z "$conda_exe" || ! -x "$conda_exe" ]]; then
    echo "WARNING: OpenMC is enabled by default, but Conda was not found. Install Miniforge, set OPENMC_CONDA, or rerun with INSTALL_OPENMC=0 to skip OpenMC."
    return 1
  fi

  echo "Using Conda: $conda_exe"
  echo "OpenMC environment: $env_name"

  if ! "$conda_exe" run -n "$env_name" python -c \
    'import openmc, matplotlib, numpy, shutil; assert shutil.which("openmc")' \
    >/dev/null 2>&1; then
    if "$conda_exe" env list | awk -v name="$env_name" '$1 == name { found = 1 } END { exit !found }'; then
      "$conda_exe" install -y -n "$env_name" -c conda-forge \
        openmc matplotlib numpy || return 1
    else
      "$conda_exe" create -y -n "$env_name" -c conda-forge \
        openmc matplotlib numpy || return 1
    fi
  fi

  if ! "$conda_exe" run -n "$env_name" python -c \
    'import openmc, matplotlib, numpy, shutil; assert shutil.which("openmc")' \
    >/dev/null 2>&1; then
    echo "WARNING: OpenMC verification failed in Conda environment $env_name."
    return 1
  fi

  # Record the selected conda environment for autoopenmc.
  # This file can be read by the autoopenmc wrapper.
  mkdir -p "$autotalys/config"

  printf 'OPENMC_CONDA=%q\nOPENMC_ENV=%q\n' \
    "$conda_exe" "$env_name" \
    > "$autotalys/config/openmc.conf.tmp"
  mv "$autotalys/config/openmc.conf.tmp" "$autotalys/config/openmc.conf"

  echo "OpenMC configuration written to config/openmc.conf"
)


# The FNS source data are independent of OpenMC installation.
install_fns() (
  python3 "$autotalys/autotalys_tools/bin/install_fns.py" \
    "$autotalys/benchmarks/open-benchmarks"
)

# Launch each optional component in a fresh Bash process. Testing a function
# directly with `if function` disables errexit within that function in Bash.
# A separate process preserves strict failure handling inside every build.
summary="$autotalys/logs/install/summary.txt"
printf 'Core packages: OK\n' > "$summary"
failed=0
for component in bnl prepro njoy fudge kika openmc fns; do
  setting="INSTALL_$(printf '%s' "$component" | tr '[:lower:]' '[:upper:]')"
  if [[ "${!setting}" == 0 ]]; then
    printf '%s: SKIPPED\n' "$component" | tee -a "$summary"
    continue
  fi
  log="$autotalys/logs/install/$component.log"
  echo "***** Installing/checking $component (log: $log)"
  if bash -euo pipefail -c "$(declare -f); \"\$1\"" _ "install_$component" > "$log" 2>&1; then
    printf '%s: OK\n' "$component" | tee -a "$summary"
  else
    rc=$?
    printf '%s: FAILED (exit %s; see %s)\n' "$component" "$rc" "$log" | tee -a "$summary"
    failed=$((failed + 1))
  fi
done
# Report dangling links; never delete links or other user data automatically.
for executable in "$bin"/*; do
  if [[ -L "$executable" && ! -e "$executable" ]]; then
    printf 'WARNING: broken link: %s\n' "$executable" | tee -a "$summary"
  fi
done
cat "$summary"
if [[ "$failed" -gt 0 ]]; then
  echo 'Core installation completed with optional failures. See logs/install/summary.txt.'
  echo 'At runtime, disable unavailable checks explicitly (-nofudge, -nokika, etc.).'
  [[ "${STRICT_OPTIONAL:-0}" != 1 ]] || exit 1
else
  echo 'AUTOTALYS installation completed.'
fi

