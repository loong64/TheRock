#!/usr/bin/env bash
set -euo pipefail

case "$GITHUB_REF_TYPE" in
  branch) channel=dev ;;
  tag) channel=stable ;;
  *) exit 1 ;;
esac

deb="${DEB_DIR:?}/deb-official"
rpm="${RPM_DIR:?}/rpm-official/loongarch64"
whl="${WHL_DIR:?}/whl-official/repo/rocm/core/whl-next"
test -s "$deb/dists/stable/Release"
test -s "$rpm/repodata/repomd.xml"
compgen -G "$whl/rocm/*.tar.gz" >/dev/null
compgen -G "$whl/rocm-sdk-core/*.whl" >/dev/null
if [[ $channel == stable ]]; then
  tarballs="${TARBALL_DIR:?}/tarballs-official"
  compgen -G "$tarballs/*.tar.gz" >/dev/null
fi

[[ ${UPLOAD_PATH:?} == /* && $UPLOAD_PATH != / && $UPLOAD_PORT =~ ^[0-9]+$ ]]
umask 077
keys=$(mktemp -d "${RUNNER_TEMP:?}/therock-publish.XXXXXXXX")
export GNUPGHOME="$keys/gnupg"
trap 'gpgconf --kill gpg-agent || true; rm -rf -- "$keys"' EXIT
mkdir "$GNUPGHOME"
printf '%s\n' "${GPG_PRIVATE_KEY:?}" | gpg --batch --quiet --import
unset GPG_PRIVATE_KEY
sign_metadata() {
  gpg --batch --yes --pinentry-mode loopback --passphrase-fd 0 \
    --local-user "${GPG_KEY_ID:?}" --armor --output "$1" "$2" "$3" <<< "$GPG_PASSPHRASE"
}
cp -r "$deb/dists" "$rpm/repodata" "$keys/"
release="$keys/dists/stable/Release"
repomd="$keys/repodata/repomd.xml"
sign_metadata "$release.gpg" --detach-sign "$release"
sign_metadata "$keys/dists/stable/InRelease" --clearsign "$release"
sign_metadata "$repomd.asc" --detach-sign "$repomd"
unset GPG_PASSPHRASE
gpg --batch --verify "$release.gpg" "$release"
gpg --batch --verify "$keys/dists/stable/InRelease"
gpg --batch --verify "$repomd.asc" "$repomd"

printf '%s\n' "${SSH_PRIVATE_KEY:?}" > "$keys/key"
printf '%s\n' "${SSH_KNOWN_HOSTS:?}" > "$keys/known_hosts"
unset SSH_PRIVATE_KEY
export RSYNC_RSH="ssh -i '$keys/key' -p $UPLOAD_PORT -o IdentitiesOnly=yes -o BatchMode=yes -o StrictHostKeyChecking=yes -o UserKnownHostsFile='$keys/known_hosts'"
dest="${UPLOAD_USER:?}@${UPLOAD_HOST:?}:${UPLOAD_PATH%/}/$channel/rocm"
sync_packages() {
  rsync -rt --mkpath --delay-updates --chmod=Du=rwx,Dgo=rx,Fu=rw,Fgo=r "$@"
}

for distro in debian13 ubuntu2604; do
  sync_packages "$deb/pool" "$dest/core/packages/$distro/"
  sync_packages "$keys/dists" "$dest/core/packages/$distro/"
done
for distro in rhel8 rhel9 rhel10; do
  sync_packages "$rpm/"*.rpm "$dest/core/packages/$distro/loongarch64/"
  sync_packages "$keys/repodata" "$dest/core/packages/$distro/loongarch64/"
done
# The repository administrator updates the Python indexes separately.
sync_packages --perms --include='*/' --include='*.whl' --include='*.tar.gz' --include='*.zip' \
  --exclude='*' --prune-empty-dirs "${whl%/core/whl-next}/" "$dest/"
if [[ $channel == stable ]]; then
  sync_packages "$tarballs/"*.tar.gz "$dest/core/tarball/"
fi
