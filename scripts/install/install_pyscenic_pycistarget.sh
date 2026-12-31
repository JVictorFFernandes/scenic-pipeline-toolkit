#!/bin/bash
#
# Installs everything needed to run pySCENIC + pycistarget on a clean Ubuntu
# server. Idempotent: can be run again without breaking anything already
# installed (each step checks before acting).
#
# IMPORTANT: pyscenic and pycistarget have incompatible transitive
# dependencies (e.g. pycistarget pulls in pyranges, which requires
# pandas<2.0; the dask used by pyscenic requires pandas>=2.0). That's why
# they're installed in TWO separate conda environments, not the same one.
# The scripts in scripts/run_pyscenic_*.sh only need the "$ENV_PYSCENIC"
# environment (they don't use pycistarget).
#
# Usage:
#   bash scripts/install/install_pyscenic_pycistarget.sh
#
# After running, validate with:
#   bash scripts/install/verify_installation.sh
#
set -euo pipefail

ENV_PYSCENIC="scenic"
ENV_PYCISTARGET="pycistarget"
PYTHON_VERSION_PYSCENIC="3.10"
PYTHON_VERSION_PYCISTARGET="3.11"
MINIFORGE_DIR="$HOME/miniforge3"
PYCISTARGET_REF="v1.1"  # GitHub tag (not on PyPI, see installation below)
# setuptools>=82 removed the pkg_resources module, which ctxcore and
# pycistarget (older packages) still import directly. We pin it below 82.
SETUPTOOLS_SPEC="setuptools<82"
# Exact versions of everything in the '$ENV_PYSCENIC' environment, so results
# are comparable across machines. Why some are held back:
#
# pyscenic 0.12.1 uses np.object/np.bool/np.int directly in its source code
# — aliases that NumPy removed in version 1.24 (Dec/2022). Without pinning
# an older version, pip installs the latest numpy available and pyscenic
# breaks. numba==0.56.4 is the version compatible with numpy 1.18-1.23
# (official numba support matrix), and llvmlite==0.39.1 is the one that
# pairs with that numba.
#
# arboreto 0.1.6 (used by "pyscenic grn") calls dask.dataframe.from_delayed
# with an EMPTY list by default (include_meta=False) — this was always
# tolerated by "classic" dask, but since version 2024.03.0 the new
# dask-expr backend started raising an error in this case ("Must supply at
# least one delayed object"). We pin dask/distributed to a version before
# that change.
REQUIREMENTS_PYSCENIC="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/requirements-scenic.txt"

LIBSTDCXX_HOOK="libstdcxx_preload.sh"

log() { echo -e "\n=== $* ==="; }

# require_complete_env <prefix>
# An installation interrupted while conda was creating the environment leaves
# a folder that exists but doesn't work. Stop instead of building on top of it.
require_complete_env() {
    if ! "$1/bin/python" -c "import pip, setuptools, wheel" >/dev/null 2>&1; then
        echo
        echo "ERROR: $1 exists but is incomplete, probably because a previous"
        echo "installation was interrupted. Remove it, then run this script again:"
        echo "    rm -rf \"$1\""
        exit 1
    fi
}

# ---------------------------------------------------------------------------
# 1) System dependencies (apt)
# ---------------------------------------------------------------------------
log "1/6 System dependencies (apt)"
if [ "$(id -u)" -eq 0 ]; then
    SUDO=""
else
    SUDO="sudo"
fi

$SUDO apt-get update -y
$SUDO apt-get install -y --no-install-recommends \
    build-essential \
    git \
    curl \
    wget \
    ca-certificates \
    python3-dev \
    libhdf5-dev \
    pkg-config \
    zlib1g-dev

# ---------------------------------------------------------------------------
# 2) Conda/Mamba (Miniforge)
# ---------------------------------------------------------------------------
log "2/6 Conda/Mamba (Miniforge)"
if command -v mamba >/dev/null 2>&1; then
    echo "mamba is already installed, skipping Miniforge installation."
elif command -v conda >/dev/null 2>&1; then
    echo "conda is already installed, skipping Miniforge installation (will install mamba into it)."
else
    if [ -d "$MINIFORGE_DIR" ]; then
        if ! "$MINIFORGE_DIR/bin/conda" --version >/dev/null 2>&1; then
            echo "ERROR: $MINIFORGE_DIR exists but conda doesn't work in it, probably because a"
            echo "previous installation was interrupted. If you don't keep anything of your own"
            echo "there, remove it and run this script again:"
            echo "    rm -rf \"$MINIFORGE_DIR\""
            exit 1
        fi
        echo "Directory $MINIFORGE_DIR already exists, skipping download."
    else
        echo "Downloading and installing Miniforge to $MINIFORGE_DIR ..."
        TMP_INSTALLER=$(mktemp /tmp/miniforge_XXXX.sh)
        curl -fL -o "$TMP_INSTALLER" \
            "https://github.com/conda-forge/miniforge/releases/latest/download/Miniforge3-Linux-x86_64.sh"
        bash "$TMP_INSTALLER" -b -p "$MINIFORGE_DIR"
        rm -f "$TMP_INSTALLER"
    fi
    # shellcheck disable=SC1091
    source "$MINIFORGE_DIR/etc/profile.d/conda.sh"
fi

# Make sure 'conda' is available in this shell session, even if it was
# already installed in a non-standard path detected above.
if ! command -v conda >/dev/null 2>&1; then
    # shellcheck disable=SC1091
    source "$MINIFORGE_DIR/etc/profile.d/conda.sh"
fi

if ! command -v mamba >/dev/null 2>&1; then
    echo "Installing mamba into the base environment..."
    conda install -n base -y -c conda-forge mamba
fi

# shellcheck disable=SC1091
source "$(conda info --base)/etc/profile.d/conda.sh"

# Create/activate environments by an EXPLICIT prefix under the base
# install's own envs/ dir, instead of by name (-n) — on a machine that
# already has conda/mamba configured, a pre-existing .condarc/.mambarc can
# set a custom (sometimes relative) `envs_dirs`, silently putting a
# name-created env somewhere unexpected (e.g. under the current directory)
# and making later name-based `conda activate` fail with
# "EnvironmentNameNotFound" even though the env exists on disk. A prefix
# under the base's own envs/ dir sidesteps that entirely, and is still the
# same place `conda activate <name>` looks first by default afterwards.
CONDA_BASE="$(conda info --base)"
ENV_PYSCENIC_PREFIX="$CONDA_BASE/envs/$ENV_PYSCENIC"
ENV_PYCISTARGET_PREFIX="$CONDA_BASE/envs/$ENV_PYCISTARGET"

# ---------------------------------------------------------------------------
# 3) Conda environment "$ENV_PYSCENIC" (pyscenic only — used by scripts/run_pyscenic_*.sh)
# ---------------------------------------------------------------------------
log "3/6 Conda environment '$ENV_PYSCENIC' (Python $PYTHON_VERSION_PYSCENIC)"
if [ -d "$ENV_PYSCENIC_PREFIX" ]; then
    require_complete_env "$ENV_PYSCENIC_PREFIX"
    echo "Environment '$ENV_PYSCENIC' already exists at $ENV_PYSCENIC_PREFIX, skipping creation."
else
    mamba create -p "$ENV_PYSCENIC_PREFIX" -y -c conda-forge "python=$PYTHON_VERSION_PYSCENIC" pip "$SETUPTOOLS_SPEC" wheel libstdcxx-ng
fi

# pip's numba/llvmlite load the SYSTEM libstdc++ first; where that is older
# than the environment's, ICU (via sqlite3/loompy) then fails to load with
# "CXXABI_1.3.15 not found". Preload the environment's own copy whenever it's
# activated. The run_pyscenic_*.sh scripts also do this by themselves; the
# hook covers calling pyscenic/python by hand.
if [ ! -e "$ENV_PYSCENIC_PREFIX/lib/libstdc++.so.6" ]; then
    mamba install -p "$ENV_PYSCENIC_PREFIX" -y -c conda-forge libstdcxx-ng
fi
mkdir -p "$ENV_PYSCENIC_PREFIX/etc/conda/activate.d" "$ENV_PYSCENIC_PREFIX/etc/conda/deactivate.d"
cat > "$ENV_PYSCENIC_PREFIX/etc/conda/activate.d/$LIBSTDCXX_HOOK" <<'EOF'
export SCENIC_OLD_LD_PRELOAD="${LD_PRELOAD:-}"
export LD_PRELOAD="$CONDA_PREFIX/lib/libstdc++.so.6${LD_PRELOAD:+:$LD_PRELOAD}"
EOF
cat > "$ENV_PYSCENIC_PREFIX/etc/conda/deactivate.d/$LIBSTDCXX_HOOK" <<'EOF'
if [ -n "${SCENIC_OLD_LD_PRELOAD:-}" ]; then
    export LD_PRELOAD="$SCENIC_OLD_LD_PRELOAD"
else
    unset LD_PRELOAD
fi
unset SCENIC_OLD_LD_PRELOAD
EOF

conda activate "$ENV_PYSCENIC_PREFIX"

# If pycistarget was installed by mistake in this environment on a previous
# attempt, it already broke pyscenic's pandas/dask — detect and warn instead
# of proceeding with a contaminated environment.
if python -c "import pycistarget" >/dev/null 2>&1; then
    echo
    echo "ERROR: the '$ENV_PYSCENIC' environment has 'pycistarget' installed in it,"
    echo "which breaks pyscenic's dependencies (pandas version conflict)."
    echo "Run the following to fix it, then run this script again:"
    echo "    conda deactivate"
    echo "    conda env remove -p $ENV_PYSCENIC_PREFIX -y"
    exit 1
fi

log "4/6 pyscenic (pip, environment '$ENV_PYSCENIC')"
python -m pip install --upgrade pip "$SETUPTOOLS_SPEC" wheel

# pip skips whatever is already at the right version, and brings anything
# else (e.g. an environment from before this file existed) to it.
pip install -r "$REQUIREMENTS_PYSCENIC"
# dask-expr (the new backend's package) may be left orphaned from a previous
# attempt with a newer dask — dask 2023.5.0 doesn't use or need it.
if python -c "import dask_expr" >/dev/null 2>&1; then
    pip uninstall -y dask-expr
fi

conda deactivate

# ---------------------------------------------------------------------------
# 5) Conda environment "$ENV_PYCISTARGET" (separate, avoids dependency conflicts)
# ---------------------------------------------------------------------------
log "5/6 Conda environment '$ENV_PYCISTARGET' (Python $PYTHON_VERSION_PYCISTARGET)"
if [ -d "$ENV_PYCISTARGET_PREFIX" ]; then
    require_complete_env "$ENV_PYCISTARGET_PREFIX"
    echo "Environment '$ENV_PYCISTARGET' already exists at $ENV_PYCISTARGET_PREFIX, skipping creation."
else
    mamba create -p "$ENV_PYCISTARGET_PREFIX" -y -c conda-forge "python=$PYTHON_VERSION_PYCISTARGET" pip "$SETUPTOOLS_SPEC" wheel
fi

conda activate "$ENV_PYCISTARGET_PREFIX"
python -m pip install --upgrade pip "$SETUPTOOLS_SPEC" wheel

if python -c "import pycistarget" >/dev/null 2>&1; then
    echo "pycistarget is already installed in '$ENV_PYCISTARGET', skipping."
else
    # pycistarget is NOT published on PyPI (only pyscenic is) — it needs to
    # be installed directly from GitHub.
    pip install "git+https://github.com/aertslab/pycistarget.git@${PYCISTARGET_REF}"
fi
pip install --upgrade "$SETUPTOOLS_SPEC"

conda deactivate

# ---------------------------------------------------------------------------
# 6) Make 'conda' available in new terminal sessions
# ---------------------------------------------------------------------------
# Silent-mode installers (-b) don't touch .bashrc. Without this, a new
# terminal won't find the 'conda' command even though everything is
# installed.
if ! grep -q "conda initialize" "$HOME/.bashrc" 2>/dev/null; then
    log "6/6 Registering conda in ~/.bashrc (conda init bash)"
    "$CONDA_BASE/bin/conda" init bash
else
    echo "~/.bashrc already has the 'conda init' block, skipping."
fi

log "Installation complete"
echo "Environment '$ENV_PYSCENIC'      -> use for 'pyscenic grn' and 'pyscenic ctx' (scripts/run_pyscenic_*.sh)"
echo "Environment '$ENV_PYCISTARGET' -> use for pycistarget analyses"
echo
echo "IMPORTANT: close and reopen your terminal (or run 'source ~/.bashrc')"
echo "for the 'conda' command to start working in new sessions."
echo
echo "After that, in any new session:"
echo "    conda activate $ENV_PYSCENIC       # to run the grn/ctx scripts"
echo "    conda activate $ENV_PYCISTARGET    # to work with pycistarget"
echo
echo "To confirm everything is working, run:"
echo "    bash scripts/install/verify_installation.sh"
