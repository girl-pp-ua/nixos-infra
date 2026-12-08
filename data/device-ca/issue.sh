# Issues a client cert from the device CA.
#   device-cert <name>          -> <name>.p12 (asks for an export password)
#   device-cert --pem <name>    -> <name>.pem + <name>.key, for services
# Then add the printed fingerprint to data/device-ca/devices.nix.

pem=0
if [ "${1:-}" = "--pem" ]; then
  pem=1
  shift
fi
name=${1:?usage: device-cert [--pem] <name> [days]}
days=${2:-730}

root=$(git rev-parse --show-toplevel)
ca_cert="$root/data/device-ca/ca.pem"
ca_key_age="$root/submodules/secrets/device-ca/key.age"

umask 077
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

age -d -i "$HOME/.ssh/nixos_infra" "$ca_key_age" > "$tmp/ca.key"

openssl req -new -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes \
  -keyout "$tmp/device.key" -subj "/CN=$name" -out "$tmp/device.csr" 2> /dev/null

cat > "$tmp/ext" << EOF
basicConstraints = critical, CA:FALSE
keyUsage = critical, digitalSignature
extendedKeyUsage = clientAuth
EOF

openssl x509 -req -in "$tmp/device.csr" -CA "$ca_cert" -CAkey "$tmp/ca.key" \
  -set_serial "0x$(openssl rand -hex 16)" -days "$days" -extfile "$tmp/ext" \
  -out "$tmp/device.pem" 2> /dev/null

if [ "$pem" = 1 ]; then
  cp "$tmp/device.pem" "$name.pem"
  cp "$tmp/device.key" "$name.key"
  echo "wrote $name.pem and $name.key" >&2
else
  # old android keystores only take the legacy p12 ciphers, set P12_LEGACY=1 for those
  openssl pkcs12 -export ${P12_LEGACY:+-legacy} ${P12_PASS:+-passout env:P12_PASS} -name "$name" \
    -inkey "$tmp/device.key" -in "$tmp/device.pem" -certfile "$ca_cert" -out "$name.p12"
  echo "wrote $name.p12" >&2
fi

# same format as caddy's {http.request.tls.client.fingerprint}
fingerprint=$(openssl x509 -in "$tmp/device.pem" -outform DER | sha256sum | cut -d' ' -f1)
echo "  $name = \"$fingerprint\";"
