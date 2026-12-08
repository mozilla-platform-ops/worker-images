#!/bin/bash

# RELOPS-2608: linux-gcp 7.0 kernels before 7.0.0-1017.19~24.04.1 lack the
# cleanup_offline_cgwb() fix (CVE-2026-98538). Removing files written from a
# deleted cgroup, such as `docker rm`, can then take many minutes.

set -euxo pipefail

min_fixed_version="7.0.0-1017.19~24.04.1"
kernel_release=$(uname -r)
kernel_package="linux-image-${kernel_release}"
kernel_package_version=$(dpkg-query -W -f='${Version}' "$kernel_package")

case "$kernel_release" in
  7.0.*-gcp)
    if dpkg --compare-versions "$kernel_package_version" lt "$min_fixed_version"; then
      echo "${kernel_package} ${kernel_package_version} is older than ${min_fixed_version}" >&2
      exit 1
    fi
    ;;
esac

modinfo -F vermagic v4l2loopback | grep -F "${kernel_release} "
modprobe v4l2loopback
