#!/usr/bin/env bash
# Small host-introspection helpers with no dependencies on the rest of the
# library. Sourced, never executed; must not change the caller's shell options.

# Check if a command exists
command_exists() {
  command -v "$1" &>/dev/null
}

# Function to detect the operating system
detect_os() {
  local ID="" UBUNTU_CODENAME=""
  case "$(uname)" in
    Darwin)
      OS="macOS"
      ;;
    Linux)
      if grep -qE "(Microsoft|WSL)" /proc/version &>/dev/null; then
        OS="WSL"
      elif [ -f "${OS_RELEASE_FILE:-/etc/os-release}" ]; then
        # shellcheck source=/dev/null
        . "${OS_RELEASE_FILE:-/etc/os-release}"
        # ID is optional in os-release(5), and callers run under set -u — an
        # absent field must mean "Unsupported", not an unbound-variable abort.
        # Mint's Debian edition has no Ubuntu base.
        if [[ "$ID" == ubuntu || ( "$ID" == linuxmint && -n "$UBUNTU_CODENAME" ) ]]; then
          OS="Ubuntu"
        else
          OS="Unsupported"
        fi
      else
        OS="Unsupported"
        #OS="Linux"
      fi
      ;;
    *)
      OS="Unsupported"
      ;;
  esac
  export OS
  # echo "Detected OS: $OS"
}
