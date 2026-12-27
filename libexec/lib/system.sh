#!/usr/bin/env bash
# Small host-introspection helpers with no dependencies on the rest of the
# library. Sourced, never executed; must not change the caller's shell options.

# Check if a command exists
command_exists() {
  command -v "$1" &>/dev/null
}

# Function to detect the operating system
detect_os() {
  local ID="" ID_LIKE="" UBUNTU_CODENAME="" VERSION_ID=""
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
        # Match whole family names; an explicitly supported ID takes priority.
        case "$ID" in
          ubuntu) OS="Ubuntu" ;;
          debian) OS="Debian" ;;
          arch | cachyos) OS="Arch" ;;
          azurelinux)
            case "$VERSION_ID" in
              3 | 3.*) OS="AzureLinux" ;;
              *) OS="Unsupported" ;;
            esac
            ;;
          linuxmint)
            # Preserve the Ubuntu-based Mint check (not Mint's Debian edition).
            if [[ -n "$UBUNTU_CODENAME" ]]; then OS="Ubuntu"; else OS="Unsupported"; fi
            ;;
          *)
            case " $ID_LIKE " in
              *' arch '*) OS="Arch" ;;
              *' ubuntu '*) OS="Ubuntu" ;;
              *' debian '*) OS="Debian" ;;
              *) OS="Unsupported" ;;
            esac
            ;;
        esac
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
