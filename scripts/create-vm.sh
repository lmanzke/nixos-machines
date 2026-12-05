#!/usr/bin/env bash
# Create a Proxmox VM that installs NixOS onto itself, with no Pulumi and no clone template.
#
# Run it from your own computer with --host, and it does its work on the Proxmox host over
# SSH: it uploads the files it needs (the ISO if the host does not have it yet), then runs
# itself there. Without --host it runs on the machine it is started on, which must then be
# the Proxmox host, as root.
#
# The VM gets a blank disk, the installer ISO (installer/ in
# this repository) and a cloud-init drive, and boots disk first, ISO second. On its first boot
# the blank disk does not boot, so the ISO does. The installer reads the VM's name from the
# cloud-init drive, clones this repository, partitions the disk with disko, runs nixos-install
# for the flake output named after the VM, and reboots into the installed system. See README.md.
#
# The script creates one VM and changes nothing else. It refuses to run if the VM id is taken,
# and checks everything it needs before it creates anything.
set -euo pipefail

usage() {
  cat <<'USAGE'
Usage: create-vm.sh --host [USER@]PROXMOX --name NAME --vmid ID --ip CIDR --gateway IP \
         --iso FILE_OR_URL [options]

Required:
  --name NAME          VM name. Also the flake output that gets installed.
  --vmid ID            Proxmox VM id. Must be free.
  --ip CIDR            Static address with prefix, e.g. 192.168.1.50/24.
  --gateway IP         Default gateway.
  --iso FILE_OR_URL    The installer ISO: a path on this computer (uploaded once; a file
                       of the same name already in the ISO storage is reused), the name of
                       a file already in the ISO storage, or an http(s) URL the Proxmox
                       host downloads.

Where to run:
  --host [USER@]HOST   The Proxmox host, reached with ssh. Extra ssh options (-i, -o) go in
                       the SSH_OPTS environment variable. Leave --host out only when
                       running this script on the Proxmox host itself.
  --sudo               With --host: USER is not root, use sudo there (must not ask for a
                       password).

Options:
  --repo URL           Install from another repository than the one the ISO was built
                       for (https://... if public, git@host:owner/repo.git otherwise).
  --ssh-key FILE       Public key file for Proxmox's cloud-init user. The machines in this
                       repository ignore it; their logins are in ssh-keys.nix.
  --branch NAME        Branch to install from (default: main).
  --flake-dir DIR      Directory in the repository that holds flake.nix (default: .).
  --deploy-key FILE    Private SSH key for the clone, for a private repository (SSH URL).
                       It is written to the snippet file on this host, readable by root only.
  --age-key FILE       The machine's age private key (from age-keygen), for sops-nix. The
                       installer puts it at /persist/var/lib/sops-nix/key.txt (without
                       /persist on a machine that has none). It travels in the same
                       snippet file; see the README for removing it afterwards.
  --storage NAME       Storage for the disk and cloud-init drive (default: local-lvm).
  --file-storage NAME  Directory storage for the ISO and the snippet (default: local).
  --bridge NAME        Network bridge (default: vmbr0).
  --vlan ID            VLAN tag for the NIC (default: none).
  --dns IP             DNS server (default: the gateway).
  --user NAME          cloud-init login user (default: nixos).
  --cores N            (default: 2)
  --memory MB          (default: 4096; the install needs about that much)
  --disk GB            (default: 20)
  --cpu TYPE           QEMU CPU type (default: x86-64-v2-AES).
  --no-start           Create the VM but do not start it.
  --dry-run            Run every check, print the commands, create nothing.
  -h, --help           This text.

Exit codes: 0 created (or dry run passed), 1 a check failed and nothing was created,
2 usage error, 3 creation failed part-way (the message says what to remove).
USAGE
}

die_usage() {
  echo "error: $1" >&2
  echo "Try --help." >&2
  exit 2
}

fail() {
  echo "error: $1" >&2
  exit 1
}

NAME="" VMID="" IP="" GATEWAY="" SSH_KEY="" REPO="" ISO=""
BRANCH="main" FLAKE_DIR="." DEPLOY_KEY="" AGE_KEY="" STORAGE="local-lvm" FILE_STORAGE="local"
BRIDGE="vmbr0" VLAN="" DNS="" CI_USER="nixos" CORES=2 MEMORY=4096 DISK=20
CPU="x86-64-v2-AES" START=1 DRY_RUN=0 HOST="" SUDO=0
# Set only by this script when it runs itself on the Proxmox host during a remote dry run:
# the ISO was not uploaded, so its absence there is expected.
ISO_PENDING=0

while [ $# -gt 0 ]; do
  case "$1" in
    -h | --help)
      usage
      exit 0
      ;;
    --no-start)
      START=0
      shift
      continue
      ;;
    --dry-run)
      DRY_RUN=1
      shift
      continue
      ;;
    --sudo)
      SUDO=1
      shift
      continue
      ;;
    --iso-pending)
      ISO_PENDING=1
      shift
      continue
      ;;
  esac
  [ $# -ge 2 ] || die_usage "$1 needs a value"
  case "$1" in
    --host) HOST="$2" ;;
    --name) NAME="$2" ;;
    --vmid) VMID="$2" ;;
    --ip) IP="$2" ;;
    --gateway) GATEWAY="$2" ;;
    --ssh-key) SSH_KEY="$2" ;;
    --repo) REPO="$2" ;;
    --iso) ISO="$2" ;;
    --branch) BRANCH="$2" ;;
    --flake-dir) FLAKE_DIR="$2" ;;
    --deploy-key) DEPLOY_KEY="$2" ;;
    --age-key) AGE_KEY="$2" ;;
    --storage) STORAGE="$2" ;;
    --file-storage) FILE_STORAGE="$2" ;;
    --bridge) BRIDGE="$2" ;;
    --vlan) VLAN="$2" ;;
    --dns) DNS="$2" ;;
    --user) CI_USER="$2" ;;
    --cores) CORES="$2" ;;
    --memory) MEMORY="$2" ;;
    --disk) DISK="$2" ;;
    --cpu) CPU="$2" ;;
    *) die_usage "unknown option $1" ;;
  esac
  shift 2
done

for required in NAME VMID IP GATEWAY ISO; do
  [ -n "${!required}" ] || die_usage "--$(echo "$required" | tr 'A-Z_' 'a-z-') is required"
done
# The installer accepts only this shape, because the name becomes a flake attribute.
[[ "$NAME" =~ ^[a-z0-9][a-z0-9-]*$ ]] || die_usage "--name must be lower-case letters, digits and dashes"
[[ "$VMID" =~ ^[0-9]+$ ]] || die_usage "--vmid must be a number"
[[ "$IP" == */* ]] || die_usage "--ip needs a prefix length, e.g. 192.168.1.50/24"
for number in CORES MEMORY DISK; do
  [[ "${!number}" =~ ^[0-9]+$ ]] || die_usage "--$(echo "$number" | tr 'A-Z' 'a-z') must be a number"
done
[ -z "$VLAN" ] || [[ "$VLAN" =~ ^[0-9]+$ ]] || die_usage "--vlan must be a number"
DNS="${DNS:-$GATEWAY}"
[ "$SUDO" -eq 0 ] || [ -n "$HOST" ] || die_usage "--sudo only makes sense with --host"

# ---- Remote mode: upload what is needed, then run this same script on the Proxmox host. ----
if [ -n "$HOST" ]; then
  [ -z "$SSH_KEY" ] || [ -r "$SSH_KEY" ] || fail "cannot read --ssh-key $SSH_KEY"
  [ -z "$DEPLOY_KEY" ] || [ -r "$DEPLOY_KEY" ] || fail "cannot read --deploy-key $DEPLOY_KEY"
[ -z "$AGE_KEY" ] || [ -r "$AGE_KEY" ] || fail "cannot read --age-key $AGE_KEY"
[ -z "$AGE_KEY" ] || grep -q '^AGE-SECRET-KEY-' "$AGE_KEY" ||
  fail "--age-key $AGE_KEY holds no AGE-SECRET-KEY- line; it must be the private key file"

  # shellcheck disable=SC2206 # SSH_OPTS is a list of options, split on purpose.
  SSH_ARGS=(${SSH_OPTS:-})
  AS_ROOT=()
  [ "$SUDO" -eq 0 ] || AS_ROOT=(sudo)
  # Runs one command on the Proxmox host, each argument quoted for the remote shell.
  remote() {
    ssh "${SSH_ARGS[@]}" "$HOST" "$(printf '%q ' "$@")"
  }
  upload() {
    scp -q "${SSH_ARGS[@]}" "$1" "$HOST:$2"
  }

  REMOTE_TMP=$(remote mktemp -d /tmp/create-vm.XXXXXX) || fail "cannot reach $HOST over ssh"
  # Removes the uploaded copies (the ISO has been copied into its storage by then).
  trap 'remote rm -rf "$REMOTE_TMP" || true' EXIT

  REMOTE_ARGS=(--name "$NAME" --vmid "$VMID" --ip "$IP" --gateway "$GATEWAY"
    --branch "$BRANCH" --flake-dir "$FLAKE_DIR" --storage "$STORAGE"
    --file-storage "$FILE_STORAGE" --bridge "$BRIDGE" --dns "$DNS" --user "$CI_USER"
    --cores "$CORES" --memory "$MEMORY" --disk "$DISK" --cpu "$CPU")
  [ -z "$REPO" ] || REMOTE_ARGS+=(--repo "$REPO")
  [ -z "$VLAN" ] || REMOTE_ARGS+=(--vlan "$VLAN")
  [ "$START" -eq 1 ] || REMOTE_ARGS+=(--no-start)
  [ "$DRY_RUN" -eq 0 ] || REMOTE_ARGS+=(--dry-run)

  if [ -n "$SSH_KEY" ]; then
    upload "$SSH_KEY" "$REMOTE_TMP/ssh-key.pub"
    REMOTE_ARGS+=(--ssh-key "$REMOTE_TMP/ssh-key.pub")
  fi
  if [ -n "$DEPLOY_KEY" ]; then
    upload "$DEPLOY_KEY" "$REMOTE_TMP/deploy-key"
    REMOTE_ARGS+=(--deploy-key "$REMOTE_TMP/deploy-key")
  fi
  if [ -n "$AGE_KEY" ]; then
    upload "$AGE_KEY" "$REMOTE_TMP/age-key"
    REMOTE_ARGS+=(--age-key "$REMOTE_TMP/age-key")
  fi

  case "$ISO" in
    http://* | https://*) REMOTE_ARGS+=(--iso "$ISO") ;;
    */*)
      [ -r "$ISO" ] || fail "cannot read --iso $ISO"
      ISO_BASENAME=$(basename "$ISO")
      # Where the host would keep an ISO of this name; upload only if it is not there.
      REMOTE_ISO=$(remote "${AS_ROOT[@]}" pvesm path "$FILE_STORAGE:iso/$ISO_BASENAME") ||
        fail "storage '$FILE_STORAGE' on $HOST does not hold ISO images (or pvesm is missing there)"
      if remote test -f "$REMOTE_ISO"; then
        echo "ISO $ISO_BASENAME is already on $HOST; not uploading."
        REMOTE_ARGS+=(--iso "$ISO_BASENAME")
      elif [ "$DRY_RUN" -eq 1 ]; then
        echo "Would upload $ISO to $HOST."
        REMOTE_ARGS+=(--iso "$REMOTE_TMP/$ISO_BASENAME" --iso-pending)
      else
        echo "Uploading $ISO to $HOST ..."
        upload "$ISO" "$REMOTE_TMP/$ISO_BASENAME"
        REMOTE_ARGS+=(--iso "$REMOTE_TMP/$ISO_BASENAME")
      fi
      ;;
    *) REMOTE_ARGS+=(--iso "$ISO") ;;
  esac

  # The script itself travels on stdin; nothing is installed on the host.
  REMOTE_STATUS=0
  ssh "${SSH_ARGS[@]}" "$HOST" "$(printf '%q ' "${AS_ROOT[@]}" bash -s -- "${REMOTE_ARGS[@]}")" <"$0" ||
    REMOTE_STATUS=$?
  exit "$REMOTE_STATUS"
fi

# ---- Checks. Nothing is created until all of them pass. ----
command -v qm >/dev/null && command -v pvesm >/dev/null ||
  fail "qm and pvesm not found: run this on the Proxmox host"
[ -z "$SSH_KEY" ] || [ -r "$SSH_KEY" ] || fail "cannot read --ssh-key $SSH_KEY"
[ -z "$DEPLOY_KEY" ] || [ -r "$DEPLOY_KEY" ] || fail "cannot read --deploy-key $DEPLOY_KEY"
[ -z "$AGE_KEY" ] || [ -r "$AGE_KEY" ] || fail "cannot read --age-key $AGE_KEY"
[ -z "$AGE_KEY" ] || grep -q '^AGE-SECRET-KEY-' "$AGE_KEY" ||
  fail "--age-key $AGE_KEY holds no AGE-SECRET-KEY- line; it must be the private key file"

# `qm status` of an id that does not exist exits 2 ("Configuration file ... does not exist");
# of one that does, 0. Measured on pve3 (PVE 9), 2026-12-04.
if qm status "$VMID" >/dev/null 2>&1; then
  fail "VM $VMID already exists; this script only creates"
fi

# `pvesm status --content X` prints a header and one row per storage allowing X.
storage_allows() {
  pvesm status --content "$2" 2>/dev/null | awk 'NR > 1 { print $1 }' | grep -qx "$1"
}
storage_allows "$STORAGE" images || fail "storage '$STORAGE' does not exist or does not allow disk images"
storage_allows "$FILE_STORAGE" iso || fail "storage '$FILE_STORAGE' does not allow ISO images"
storage_allows "$FILE_STORAGE" snippets ||
  fail "storage '$FILE_STORAGE' does not allow snippets. Enable it: pvesm set $FILE_STORAGE --content \$(current list),snippets"

# A directory storage keeps ISOs in <path>/template/iso and snippets in <path>/snippets.
FILE_STORAGE_PATH=$(pvesm path "$FILE_STORAGE:snippets/probe" 2>/dev/null | sed 's#/snippets/probe$##')
[ -n "$FILE_STORAGE_PATH" ] && [ -d "$FILE_STORAGE_PATH" ] ||
  fail "cannot find the directory of storage '$FILE_STORAGE'"
ISO_DIR="$FILE_STORAGE_PATH/template/iso"
SNIPPET_DIR="$FILE_STORAGE_PATH/snippets"

ISO_NAME=$(basename "$ISO")
ISO_ACTION="present"
case "$ISO" in
  http://* | https://*) [ -f "$ISO_DIR/$ISO_NAME" ] || ISO_ACTION="download" ;;
  */*)
    [ -r "$ISO" ] || [ "$ISO_PENDING" -eq 1 ] || fail "cannot read --iso $ISO"
    [ -f "$ISO_DIR/$ISO_NAME" ] || ISO_ACTION="copy"
    ;;
  *) [ -f "$ISO_DIR/$ISO_NAME" ] || fail "--iso $ISO is not in $ISO_DIR" ;;
esac

SNIPPET_NAME="self-install-$NAME.yml"
SNIPPET="$SNIPPET_DIR/$SNIPPET_NAME"
NET0="virtio,bridge=$BRIDGE"
[ -z "$VLAN" ] || NET0="$NET0,tag=$VLAN"

# The keys the installer reads from vendor-data (machines/installer/module.nix).
write_snippet() {
  {
    echo "#cloud-config"
    echo "hostname: $NAME"
    [ -z "$REPO" ] || echo "nixos_config_repo: \"$REPO\""
    echo "nixos_config_branch: \"$BRANCH\""
    echo "nixos_config_flake_dir: \"$FLAKE_DIR\""
    if [ -n "$DEPLOY_KEY" ]; then
      echo "nixos_install_deploy_key: |"
      sed 's/^/  /' "$DEPLOY_KEY"
    fi
    if [ -n "$AGE_KEY" ]; then
      echo "nixos_install_age_key: |"
      sed 's/^/  /' "$AGE_KEY"
    fi
  } >"$1"
}

QM_CREATE=(qm create "$VMID"
  --name "$NAME" --ostype l26 --cpu "$CPU" --cores "$CORES" --memory "$MEMORY"
  --agent enabled=1 --scsihw virtio-scsi-pci --scsi0 "$STORAGE:$DISK"
  --net0 "$NET0"
  --ide2 "$STORAGE:cloudinit" --ide3 "$FILE_STORAGE:iso/$ISO_NAME,media=cdrom"
  # Disk first: blank on the first boot, so the ISO boots; bootable ever after.
  --boot "order=scsi0;ide3"
  --ipconfig0 "ip=$IP,gw=$GATEWAY" --nameserver "$DNS"
  --cicustom "vendor=$FILE_STORAGE:snippets/$SNIPPET_NAME")

[ -z "$SSH_KEY" ] || QM_CREATE+=(--ciuser "$CI_USER" --sshkeys "$SSH_KEY")

if [ "$DRY_RUN" -eq 1 ]; then
  echo "All checks passed. Would run:"
  case "$ISO_ACTION" in
    download) echo "  download $ISO -> $ISO_DIR/$ISO_NAME" ;;
    copy) echo "  put the ISO at $ISO_DIR/$ISO_NAME" ;;
    present) echo "  (ISO $ISO_DIR/$ISO_NAME is already there)" ;;
  esac
  echo "  write $SNIPPET (mode 0600):"
  DEPLOY_KEY_REAL="$DEPLOY_KEY" AGE_KEY_REAL="$AGE_KEY"
  # The dry run shows the snippet without the keys.
  DEPLOY_KEY="" AGE_KEY="" write_snippet /dev/stdout | sed 's/^/    /'
  [ -z "$DEPLOY_KEY_REAL" ] || echo "    nixos_install_deploy_key: (contents of $DEPLOY_KEY_REAL)"
  [ -z "$AGE_KEY_REAL" ] || echo "    nixos_install_age_key: (contents of $AGE_KEY_REAL)"
  echo "  $(printf '%q ' "${QM_CREATE[@]}")"
  [ "$START" -eq 0 ] || echo "  qm start $VMID"
  exit 0
fi

# ---- Create. On a failure from here on, say exactly what was left behind. ----
CREATED_ISO="" CREATED_SNIPPET="" CREATED_VM=""
on_error() {
  echo "error: creation failed part-way. Left behind:" >&2
  [ -z "$CREATED_ISO" ] || echo "  ISO:     $CREATED_ISO (harmless; reused by the next run)" >&2
  [ -z "$CREATED_SNIPPET" ] || echo "  snippet: $CREATED_SNIPPET (remove: rm $CREATED_SNIPPET)" >&2
  [ -z "$CREATED_VM" ] || echo "  VM:      $CREATED_VM (remove: qm destroy $CREATED_VM)" >&2
  exit 3
}
trap on_error ERR

case "$ISO_ACTION" in
  download)
    echo "Downloading $ISO ..."
    wget -q -O "$ISO_DIR/$ISO_NAME.part" "$ISO"
    mv "$ISO_DIR/$ISO_NAME.part" "$ISO_DIR/$ISO_NAME"
    CREATED_ISO="$ISO_DIR/$ISO_NAME"
    ;;
  copy)
    cp "$ISO" "$ISO_DIR/$ISO_NAME.part"
    mv "$ISO_DIR/$ISO_NAME.part" "$ISO_DIR/$ISO_NAME"
    CREATED_ISO="$ISO_DIR/$ISO_NAME"
    ;;
esac

(umask 077 && write_snippet "$SNIPPET")
CREATED_SNIPPET="$SNIPPET"

"${QM_CREATE[@]}"
CREATED_VM="$VMID"

if [ "$START" -eq 1 ]; then
  qm start "$VMID"
fi
trap - ERR

echo
echo "VM $VMID ($NAME) created$([ "$START" -eq 1 ] && echo " and started")."
echo "It now installs itself (a few minutes); the VM's console in the web UI shows the progress."
echo "When it has rebooted it answers on ${IP%/*}. The ISO stays attached and is not booted again"
echo "while the disk boots. To reinstall later, see README.md."
