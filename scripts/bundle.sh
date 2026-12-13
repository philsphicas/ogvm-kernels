# Sourced by import-config.sh and local-build.sh.
#
# verify_bundle BUNDLE WORK verifies one official CM81xx RAUC bundle against
# the pinned Opengear signer and extracts the stock kernel's embedded
# configuration to WORK/stock.config. It sets:
#   bundle_firmware       firmware version from the signed manifest (25.11.9)
#   bundle_release        stock kernel release (6.6.84-og)
#   bundle_version        upstream Linux version (6.6.84)
#   bundle_kernel_sha256  kernel.img digest from the signed manifest
# The checks are the ones ogvm's `make kernel` and `ogvm create` apply.

max_bundle=$((512 * 1024 * 1024)) # maxBundleBytes in ogvm's bundle_cert.go

verify_bundle() {
	local bundle=$1 work=$2
	local tool
	for tool in openssl unsquashfs sha256sum grep zcat od head; do
		command -v "$tool" >/dev/null || { echo "missing tool: $tool" >&2; return 1; }
	done
	# The independently established signer pin, as in `ogvm create` (om2200SignerPin
	# in bundle_cert.go; CM81xx bundles have the same signer). Override with
	# OGVM_SIGNER_SHA256 only with a pin established independently of the bundle.
	local signer_pin=${OGVM_SIGNER_SHA256:-436d5963ef504b8c82b897b8eaec5e8472a9f87b5f2ee782f4ab620170a69a1c}
	signer_pin=$(tr -d ':' <<<"${signer_pin,,}")
	[[ $signer_pin =~ ^[0-9a-f]{64}$ ]] || { echo "OGVM_SIGNER_SHA256 must be 64 hex digits" >&2; return 1; }
	[ -f "$bundle" ] || { echo "bundle not found: $bundle" >&2; return 1; }

	# Everything below reads a private snapshot whose signature has been
	# verified against the pinned signer. The snapshot is copied from one open descriptor that must
	# be a regular file, with the same size bound as `ogvm create`, so a FIFO or
	# growing file cannot hang or fill it.
	exec 8<"$bundle"
	[ "$(LC_ALL=C stat -L -c %F /dev/fd/8)" = "regular file" ] || { exec 8<&-; echo "bundle is not a regular file: $bundle" >&2; return 1; }
	head -c "$((max_bundle + 1))" <&8 >"$work/bundle.raucb"
	exec 8<&-
	local size cms_size
	size=$(stat -c %s "$work/bundle.raucb")
	[ "$size" -gt 0 ] && [ "$size" -le "$max_bundle" ] || { echo "bundle exceeds the supported size" >&2; return 1; }
	chmod 0444 "$work/bundle.raucb"
	cms_size=$(tail -c 8 "$work/bundle.raucb" | od -An -tu8 --endian=big | tr -d ' ')
	# 64 KiB is RAUC's limit on a bundle signature.
	[[ $cms_size =~ ^[0-9]+$ ]] && [ "$cms_size" -gt 0 ] && [ "$cms_size" -le 65536 ] && [ "$cms_size" -lt "$((size - 8))" ] ||
		{ echo "bundle has no valid signature trailer" >&2; return 1; }
	local payload=$((size - 8 - cms_size)) used
	# The SquashFS image (bytes_used, at offset 40) must lie within the signed
	# payload, so unsquashfs reads only signed bytes.
	[ "$(head -c 4 "$work/bundle.raucb")" = hsqs ] || { echo "bundle is not a plain SquashFS RAUC bundle" >&2; return 1; }
	used=$(od -An -tu8 -j 40 -N 8 --endian=little "$work/bundle.raucb" | tr -d ' ')
	[[ $used =~ ^[0-9]+$ ]] && [ "$used" -le "$payload" ] || { echo "SquashFS image extends beyond the signed payload" >&2; return 1; }
	tail -c "$((cms_size + 8))" "$work/bundle.raucb" | head -c "$cms_size" >"$work/bundle.cms"
	rm -f "$work"/signer-*.pem
	openssl pkcs7 -inform DER -in "$work/bundle.cms" -print_certs 2>/dev/null |
		awk -v dir="$work" '/-----BEGIN CERTIFICATE-----/ { n++ } n { print > (dir "/signer-" n ".pem") }'
	local anchor= cert der
	for cert in "$work"/signer-*.pem; do
		[ -f "$cert" ] || continue
		der=$(openssl x509 -in "$cert" -outform DER | sha256sum | cut -d' ' -f1)
		[ "$der" = "$signer_pin" ] && { anchor=$cert; break; }
	done
	[ -n "$anchor" ] || { echo "bundle does not carry the pinned signer certificate" >&2; return 1; }
	# The verification RAUC performs (OpenSSL's CMS_verify of the detached
	# signature over the payload, binary, against the pinned certificate as the
	# only trust anchor, with the default S/MIME signing purpose and the
	# certificate valid now; the system CA store is not loaded), and the signer
	# must be the pinned certificate itself rather than any certificate it could
	# have issued.
	# OpenSSL 1.1.1 has no -no-CAstore (stores came with 3.0); there, -CAfile
	# with -no-CApath already loads no other trust.
	local no_store=() help
	help=$(openssl cms -help 2>&1 || true)
	[[ $help == *-no-CAstore* ]] && no_store=(-no-CAstore)
	rm -f "$work/signer.pem"
	openssl cms -verify -binary -inform DER -in "$work/bundle.cms" -content <(head -c "$payload" "$work/bundle.raucb") \
		-CAfile "$anchor" -no-CApath "${no_store[@]}" -purpose smimesign -signer "$work/signer.pem" -out /dev/null 2>/dev/null ||
		{ echo "official bundle verification failed" >&2; return 1; }
	[ "$(grep -c 'BEGIN CERTIFICATE' "$work/signer.pem")" = 1 ] &&
		[ "$(openssl x509 -in "$work/signer.pem" -outform DER | sha256sum | cut -d' ' -f1)" = "$signer_pin" ] ||
		{ echo "the bundle is not signed by the pinned certificate itself" >&2; return 1; }

	rm -rf "$work/bundle"
	unsquashfs -q -no-progress -d "$work/bundle" "$work/bundle.raucb" manifest.raucm kernel.img >/dev/null
	local manifest=$work/bundle/manifest.raucm
	grep -Eq '^compatible=(.* )?opengear-ogarmada( .*)?$' "$manifest" ||
		{ echo "not a CM81xx (opengear-ogarmada) bundle" >&2; return 1; }
	# The signed manifest records each image's digest. Check the kernel against
	# it, so the payload is authenticated even for bundle formats whose signature
	# covers only the manifest.
	bundle_kernel_sha256=$(awk '/^\[/ { in_kernel = ($0 == "[image.kernel]") } in_kernel && /^sha256=/ { sub(/^sha256=/, ""); print; exit }' "$manifest")
	[[ $bundle_kernel_sha256 =~ ^[0-9a-f]{64}$ ]] || { echo "manifest has no kernel digest" >&2; return 1; }
	echo "$bundle_kernel_sha256  $work/bundle/kernel.img" | sha256sum -c --quiet ||
		{ echo "kernel.img does not match the signed manifest" >&2; return 1; }
	bundle_firmware=$(awk '/^\[/ { in_update = ($0 == "[update]") } in_update && /^version=/ { sub(/^version=/, ""); print; exit }' "$manifest")
	[[ $bundle_firmware =~ ^[0-9]+(\.[0-9]+)+$ ]] || { echo "manifest has no firmware version" >&2; return 1; }

	# The zImage embeds the kernel image as one gzip stream, and the image embeds
	# its configuration (CONFIG_IKCONFIG) as another, between IKCFG_ST and IKCFG_ED.
	local image=$work/Image offset start
	for offset in $(LC_ALL=C grep -obUaP '\x1f\x8b\x08' "$work/bundle/kernel.img" | cut -d: -f1); do
		tail -c "+$((offset + 1))" "$work/bundle/kernel.img" | zcat 2>/dev/null >"$image" || true
		LC_ALL=C grep -qa 'Linux version .*-og (' "$image" && break
	done
	bundle_release=$(LC_ALL=C grep -oaE 'Linux version [0-9]+\.[0-9]+\.[0-9]+-og \(' "$image" | head -1 | cut -d' ' -f3)
	[[ $bundle_release =~ ^([0-9]+\.[0-9]+\.[0-9]+)-og$ ]] || { echo "stock kernel release not found" >&2; return 1; }
	bundle_version=${BASH_REMATCH[1]}
	start=$(LC_ALL=C grep -obUa 'IKCFG_ST' "$image" | head -1 | cut -d: -f1)
	[ -n "$start" ] || { echo "stock kernel has no embedded configuration" >&2; return 1; }
	tail -c "+$((start + 9))" "$image" | zcat 2>/dev/null >"$work/stock.config" || true
	grep -q '^CONFIG_LOCALVERSION="-og"$' "$work/stock.config" || { echo "unexpected stock kernel configuration" >&2; return 1; }
	rm -rf "$work/bundle" "$work/bundle.raucb" "$image"
}

# upstream_sha256 VERSION prints kernel.org's published SHA256 for the tarball.
upstream_sha256() {
	local version=$1 major=${1%%.*} sums
	sums=$(curl -fsSL --proto '=https' --max-filesize 16777216 "https://cdn.kernel.org/pub/linux/kernel/v$major.x/sha256sums.asc") ||
		{ echo "could not download kernel.org checksums" >&2; return 1; }
	awk -v f="linux-$version.tar.xz" '$2 == f { print $1 }' <<<"$sums" | grep -E '^[0-9a-f]{64}$' ||
		{ echo "no published checksum for linux-$version.tar.xz" >&2; return 1; }
}
