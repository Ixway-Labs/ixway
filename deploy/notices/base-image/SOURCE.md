# Source code for the base image's GPL and LGPL packages

This container image is built on packages from Wolfi
(https://github.com/wolfi-dev/os). Some of them are licensed under the GNU
General Public License, version 2 (GPL-2.0.txt), the GNU Lesser General Public
License, version 2.1 (LGPL-2.1.txt), or the GNU General Public License,
version 3, with the GCC Runtime Library Exception (GPL-3.0.txt and
GCC-exception-3.1.txt). Their license texts are in this directory.

## Other packages

Every package in this image has its licence text in this directory, and
LICENSES.tsv maps each package to its files. Each text names the upstream
source and revision it was taken from.

The CA certificate bundle (ca-certificates-bundle,
/etc/ssl/certs/ca-certificates.crt) is Mozilla's certificate data, licensed
under the Mozilla Public License 2.0 (MPL-2.0.txt). MPL-2.0 section 3.2 asks
that recipients of a non-source form be told how to get the source form. That
source is Mozilla NSS's certdata.txt (https://github.com/nss-dev/nss,
lib/ckfw/builtins/certdata.txt), as packaged by Alpine's ca-certificates
(https://gitlab.alpinelinux.org/alpine/ca-certificates, tag 20261020). The
bundle is outside the written offer below, which covers GPL and LGPL packages.

The base layout package (wolfi-baselayout) is licensed under MIT
(wolfi-baselayout-MIT.txt). Its /etc/protocols and /etc/services come from
Debian's netbase and are licensed under the GPL, version 2 (netbase-NOTICE.txt
and GPL-2.0.txt). They are plain-text files, so the image carries their
complete source. netbase-NOTICE.txt names the Wolfi and Debian revisions they
come from.

glibc's companion notices are in glibc-LICENSES.txt. libxcrypt's licensing
inventory is in libxcrypt-LICENSING.txt, and the notices of the BSD-licensed
sources compiled into its library are in libxcrypt-BSD-NOTICES.txt.

## Written offer

For at least three years after Ixway Labs last distributes this image, Ixway
Labs will give any third party, on request, a complete machine-readable copy
of the corresponding source code for every package listed below whose license
is GPL or LGPL, at the exact version shipped in this image. The source is
provided on a medium customarily used for software interchange, or by
download, for a charge no more than the cost of performing the distribution.

To request it, email opensource@ixway.ai and include the image version or
digest (`org.opencontainers.image.version` or the pulled digest).

Each package's build recipe is published in the Wolfi repository, and the
software bill of materials under /var/lib/db/sbom/ names the source each
package was built from.

## Packages in this image

The table below is generated from the image's package database
(/lib/apk/db/installed) when the image is built. "Wolfi commit" is the
recipe revision the package was built from.

| Package | Version | License | Wolfi origin | Wolfi commit | Covered by the offer |
|---|---|---|---|---|---|
