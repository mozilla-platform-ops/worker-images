#!/bin/bash

# Check if use_keyvault environment variable is set to true
if [[ "${use_keyvault:-false}" == "true" ]]; then
    # Validate that cotkey is provided
    if [[ -z "${cotkey}" ]]; then
        echo "Error: cotkey environment variable is required when use_keyvault is true" >&2
        exit 1
    fi
    # Write the cotkey content to the ed25519_key file. generic-worker refuses
    # to start unless the key is a root-owned regular file with no group/other
    # permissions, so replace any existing key and create it private.
    rm -f /etc/generic-worker/ed25519_key
    (umask 077 && echo "${cotkey}" > /etc/generic-worker/ed25519_key)
    chown root:root /etc/generic-worker/ed25519_key
    chmod 600 /etc/generic-worker/ed25519_key

    echo "use_keyvault is true, wrote COT key to /etc/generic-worker/ed25519_key"
    exit 0
else
    echo "use_keyvault is not set to true, no action taken"
    exit 0
fi