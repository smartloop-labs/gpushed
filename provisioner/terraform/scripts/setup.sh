#!/bin/bash
set -e

# Box setup: NVIDIA driver + CUDA toolkit, plus the everyday toolchain
# (build tools, Homebrew, Python 3.11, Node.js LTS, Rust) so users can start right away.
# Normally baked into the gpushed-cuda image by image/build.sh, so a new box
# skips it; it only runs at boot on a box created from stock Ubuntu.
# A TPU box (/etc/gpushed/tpu, written by startup-wrapper.sh) boots Canonical's
# TPU image, which already has the kernel side of the TPU: it skips the
# NVIDIA driver and CUDA, and gets only the toolchain. Its runtime, libtpu,
# comes with JAX, PyTorch/XLA or vLLM (`pip install "jax[tpu]"`).
# NOTE: rendered by Terraform templatefile(); escape shell vars as $${var}.

LOGFILE="/var/log/setup-script.log"
exec 1> >(tee -a "$LOGFILE")
exec 2>&1

TPU=0
[ -s /etc/gpushed/tpu ] && TPU=1
echo "Starting box setup at $(date) (TPU=$TPU)..."

dpkg --configure -a || echo "WARNING: dpkg configure reported issues, continuing..."

# Retry apt-get, waiting for apt/dpkg locks (unattended-upgrades runs on first boot)
apt_retry() {
  local n=0 max=10 delay=15
  local locks="/var/lib/dpkg/lock-frontend /var/lib/dpkg/lock /var/lib/apt/lists/lock /var/cache/apt/archives/lock"
  until [ "$n" -ge "$max" ]; do
    local waited=0
    while fuser $locks >/dev/null 2>&1 && [ $waited -lt 120 ]; do
      sleep 2
      waited=$((waited + 2))
    done
    if apt-get "$@"; then
      return 0
    fi
    n=$((n + 1))
    echo "apt-get $* failed. Retrying in $delay seconds... ($n/$max)"
    sleep $delay
    delay=$((delay + 5))
  done
  echo "apt-get $* failed after $max attempts."
  return 1
}

# Install packages, downloading them first with a time limit per attempt:
# Ubuntu's mirrors sometimes stall mid-file at a trickle, which apt's own
# timeouts don't catch. Killing a download is safe; the next attempt resumes
# the partial file. Only the (quick) install itself runs without a limit.
apt_install() {
  local n=0 max=6 waited
  local locks="/var/lib/dpkg/lock-frontend /var/lib/dpkg/lock /var/lib/apt/lists/lock /var/cache/apt/archives/lock"
  while :; do
    waited=0
    while fuser $locks >/dev/null 2>&1 && [ $waited -lt 300 ]; do
      sleep 2
      waited=$((waited + 2))
    done
    timeout 600 apt-get install -y --download-only "$@" && break
    n=$((n + 1))
    [ "$n" -lt "$max" ] || { echo "Downloading $* kept failing or stalling."; return 1; }
    echo "Download stalled or failed; retrying ($n/$max)..."
    sleep 10
  done
  apt_retry install -y "$@"
}

export DEBIAN_FRONTEND=noninteractive

# GCE VMs have no IPv6 route; without ForceIPv4 apt tries every IPv6 mirror
# address first and `apt-get update` takes many minutes. Ubuntu's mirrors can
# also stall from GCE: time out fast and retry instead of hanging on one fetch.
cat > /etc/apt/apt.conf.d/99box-network << 'APTCONF'
Acquire::ForceIPv4 "true";
Acquire::Retries "5";
Acquire::http::Timeout "20";
Acquire::https::Timeout "20";
APTCONF

apt_retry update -y
apt_install curl wget ca-certificates gnupg software-properties-common

if [ "$TPU" = 0 ]; then
apt_install "linux-headers-$(uname -r)" dkms

# The NVIDIA module is built for this kernel. Keep unattended-upgrades from
# moving to a new kernel underneath it (security updates still apply).
cat > /etc/apt/apt.conf.d/51box-no-kernel-upgrades << 'UUCONF'
Unattended-Upgrade::Package-Blacklist { "linux-"; };
UUCONF

# NVIDIA driver
echo "Installing NVIDIA driver 535..."
apt_install nvidia-driver-535-server nvidia-utils-535-server

if ! dpkg -l | grep -q "^ii.*nvidia-driver-535-server"; then
  echo "ERROR: NVIDIA driver installation failed"
  exit 1
fi

# Build the module for every installed kernel, not just the running one, so a
# kernel that unattended-upgrades pulled in before the hold above still boots
# with a working driver (this matters most when baking the image).
for k in $(ls /lib/modules); do
  apt_install "linux-headers-$k" || echo "WARNING: no headers for $k"
  dkms autoinstall -k "$k" || echo "WARNING: dkms failed for $k"
done

modprobe nvidia || true
modprobe nvidia-uvm || true
nvidia-smi || echo "WARNING: nvidia-smi failed. A reboot may be required."

# CUDA toolkit
echo "Installing CUDA Toolkit 12.6..."
wget -q https://developer.download.nvidia.com/compute/cuda/repos/ubuntu2204/x86_64/cuda-keyring_1.1-1_all.deb -O /tmp/cuda-keyring.deb
dpkg -i /tmp/cuda-keyring.deb
apt_retry update -y
apt_install cuda-toolkit-12-6

# CUDA_HOME for every SSH session (pam_env), and nvcc on PATH in login and
# non-login shells alike (VS Code terminals, `gpushed ssh <cmd>`), so CMake
# and cargo builds (llama.cpp, flash-attn, torch extensions) find the toolkit.
grep -q '^CUDA_HOME=' /etc/environment || echo 'CUDA_HOME=/usr/local/cuda' >> /etc/environment
cat > /etc/profile.d/cuda.sh << 'CUDAEOF'
export CUDA_HOME=/usr/local/cuda
case ":$PATH:" in *:/usr/local/cuda/bin:*) ;; *) export PATH=/usr/local/cuda/bin:$PATH ;; esac
case ":$LD_LIBRARY_PATH:" in *:/usr/local/cuda/lib64:*) ;; *) export LD_LIBRARY_PATH=/usr/local/cuda/lib64$${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH} ;; esac
CUDAEOF
chmod 644 /etc/profile.d/cuda.sh
grep -q 'profile.d/cuda.sh' /etc/bash.bashrc 2>/dev/null \
  || sed -i '1i [ -r /etc/profile.d/cuda.sh ] \&\& . /etc/profile.d/cuda.sh # gpushed' /etc/bash.bashrc
fi # TPU = 0

# ---------------------------------------------------------------- dev tools

# Runtime libraries common local-inference apps (llama.cpp/Vulkan builds such
# as docent) link against; the stock image lacks them.
apt_install libfontconfig1 libvulkan1 libgomp1

echo "Installing build tools..."
apt_install build-essential git git-lfs cmake ninja-build pkg-config \
  unzip zip jq htop tmux tree rsync
# clang + libclang for Rust crates that run bindgen (llama-cpp-sys-2 and other
# llama.cpp / C bindings), and fontconfig headers for font-kit (mupdf), so
# `cargo build` of such apps works without an apt-get first.
apt_install clang libclang-dev libfontconfig1-dev

# Terminal descriptions for the terminals people SSH in from (kitty,
# alacritty, tmux-256color, ...), so `watch`, `htop`, `less` and vim open in
# them. A terminal still unknown here (Ghostty, WezTerm, foot) falls back to
# xterm-256color instead of "Error opening terminal".
apt_install kitty-terminfo ncurses-term
cat > /etc/profile.d/term.sh << 'TERMEOF'
if [ -n "$TERM" ] && ! infocmp "$TERM" >/dev/null 2>&1; then
  export TERM=xterm-256color
fi
TERMEOF
chmod 644 /etc/profile.d/term.sh
grep -q 'profile.d/term.sh' /etc/bash.bashrc 2>/dev/null \
  || sed -i '1i [ -r /etc/profile.d/term.sh ] \&\& . /etc/profile.d/term.sh # gpushed' /etc/bash.bashrc

# Homebrew on Linux (brew), in its standard prefix /home/linuxbrew/.linuxbrew,
# installed from a checkout of Homebrew/brew (the installer refuses root).
# The box user only exists once a box boots, so the first login shell hands
# the prefix to them (they have passwordless sudo): brew then runs as its owner.
echo "Installing Homebrew..."
apt_install file procps
id linuxbrew >/dev/null 2>&1 || useradd --system --create-home --home-dir /home/linuxbrew --shell /bin/bash linuxbrew
mkdir -p /home/linuxbrew/.linuxbrew/bin
[ -d /home/linuxbrew/.linuxbrew/Homebrew/.git ] || git clone -q --depth=1 https://github.com/Homebrew/brew /home/linuxbrew/.linuxbrew/Homebrew
ln -sf ../Homebrew/bin/brew /home/linuxbrew/.linuxbrew/bin/brew
chown -R linuxbrew:linuxbrew /home/linuxbrew
chmod 755 /home/linuxbrew
(cd /home/linuxbrew && sudo -u linuxbrew -H env HOMEBREW_NO_ANALYTICS=1 /home/linuxbrew/.linuxbrew/bin/brew update --force --quiet)
rm -rf /home/linuxbrew/.cache
cat > /etc/profile.d/brew.sh << 'BREWEOF'
if [ -x /home/linuxbrew/.linuxbrew/bin/brew ]; then
  if [ "$(id -u)" -ne 0 ] && [ ! -O /home/linuxbrew/.linuxbrew ] && sudo -n true 2>/dev/null; then
    sudo -n chown -R "$(id -un)" /home/linuxbrew/.linuxbrew 2>/dev/null
  fi
  export HOMEBREW_NO_ANALYTICS=1
  eval "$(/home/linuxbrew/.linuxbrew/bin/brew shellenv)"
fi
BREWEOF
chmod 644 /etc/profile.d/brew.sh
# Non-login shells (VS Code terminals, `gpushed ssh <cmd>`) read /etc/bash.bashrc.
grep -q 'profile.d/brew.sh' /etc/bash.bashrc 2>/dev/null \
  || sed -i '1i [ -r /etc/profile.d/brew.sh ] \&\& . /etc/profile.d/brew.sh # gpushed' /etc/bash.bashrc

# Python 3.11 (deadsnakes) alongside the system python3 (3.10, which Ubuntu's
# own tools need). `python` and `pip` mean 3.11; uv is there for fast venvs.
echo "Installing Python 3.11..."
add-apt-repository -y ppa:deadsnakes/ppa
apt_retry update -y
# python3-venv too, so `python3 -m venv` (system 3.10) works as well as `python -m venv`.
apt_install python3.11 python3.11-venv python3.11-dev python3-venv
python3.11 -m ensurepip --upgrade
python3.11 -m pip install --no-cache-dir --upgrade pip
update-alternatives --install /usr/bin/python python /usr/bin/python3.11 1
ln -sf /usr/local/bin/pip3.11 /usr/local/bin/pip
curl -LsSf https://astral.sh/uv/install.sh | env UV_INSTALL_DIR=/usr/local/bin UV_NO_MODIFY_PATH=1 sh

# Node.js LTS (NodeSource)
echo "Installing Node.js 24 LTS..."
curl -fsSL https://deb.nodesource.com/setup_24.x | bash -
apt_install nodejs

# Jupyter Notebook, and Playwright with headless Chromium (Python and Node) for
# HTML-to-PDF and browser scripts. Chromium lives in /opt/ms-playwright for
# every user, with the system libraries it needs; NODE_PATH lets a plain
# `node` script require the global playwright without an npm install.
echo "Installing Jupyter and Playwright..."
python -m pip install --no-cache-dir notebook playwright
npm install -g playwright
export PLAYWRIGHT_BROWSERS_PATH=/opt/ms-playwright
python -m playwright install --with-deps chromium
node "$(npm root -g)/playwright/cli.js" install chromium
chmod -R a+rwX /opt/ms-playwright
grep -q '^PLAYWRIGHT_BROWSERS_PATH=' /etc/environment || echo 'PLAYWRIGHT_BROWSERS_PATH=/opt/ms-playwright' >> /etc/environment
grep -q '^NODE_PATH=' /etc/environment || echo "NODE_PATH=$(npm root -g)" >> /etc/environment
npm cache clean --force >/dev/null 2>&1 || true

# Rust (rustup, stable) for every user: toolchains in /opt/rust, each user's
# crates and `cargo install` binaries in their own ~/.cargo.
echo "Installing Rust..."
export RUSTUP_HOME=/opt/rust/rustup CARGO_HOME=/opt/rust/cargo
curl --proto '=https' --tlsv1.2 -sSf https://sh.rustup.rs | sh -s -- -y --no-modify-path --profile default
chmod -R a+rwX /opt/rust/rustup
for bin in /opt/rust/cargo/bin/*; do ln -sf "$bin" /usr/local/bin/; done
unset CARGO_HOME
# pam_env reads /etc/environment for every SSH session, login shell or not.
grep -q '^RUSTUP_HOME=' /etc/environment || echo 'RUSTUP_HOME=/opt/rust/rustup' >> /etc/environment
cat > /etc/profile.d/rust.sh << 'RUSTEOF'
export RUSTUP_HOME=/opt/rust/rustup
export PATH=$HOME/.cargo/bin:$PATH
RUSTEOF
chmod +x /etc/profile.d/rust.sh

if [ "$TPU" = 1 ]; then
  echo "Installed: $(python --version), node $(node --version), $(rustc --version); TPU box, no CUDA"
else
  echo "Installed: $(python --version), node $(node --version), $(rustc --version), $(cd /home/linuxbrew && sudo -u linuxbrew -H /home/linuxbrew/.linuxbrew/bin/brew --version | head -1), $(/usr/local/cuda/bin/nvcc --version | tail -1)"
fi
apt-get clean

echo "$(date): box setup completed successfully" > /var/log/setup-completed
chmod 644 /var/log/setup-completed

echo "Box setup complete at $(date)!"
