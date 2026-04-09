#!/usr/bin/env bash
# setup-ca.sh — Test PKI: Root CA + YubiKey-backed Intermediate CA
#
# Usage: ./setup-ca.sh [CA_BASE_DIR]
#   CA_BASE_DIR: optional path for the CA directory.
#                If omitted, checks CA_DIR env var, then prompts.
#
# All configuration can be provided via environment variables.
# Any variable not set will be prompted for interactively.
#
# Environment variables:
#   CA_DIR       Path for the CA directory
#   COUNTRY      2-letter country code              (default: US)
#   STATE        State or province                  (default: California)
#   LOCALITY     Locality / city (optional)         (default: empty)
#   ORG          Organization name                  (default: My Lab PKI)
#   ROOT_CN      Root CA common name                (default: $ORG Root CA)
#   INT_CN       Intermediate CA common name        (default: $ORG Intermediate CA)
#   KEY_ALGO     ec or rsa                          (default: ec)
#   EC_CURVE     P-256 or P-384  (if KEY_ALGO=ec)   (default: P-256)
#   RSA_BITS     2048 or 4096    (if KEY_ALGO=rsa)  (default: 4096)
#   ROOT_DAYS    Root CA validity in days           (default: 7300)
#   INT_DAYS     Intermediate CA validity in days   (default: 3650)
#   CERT_DAYS    End-entity cert validity in days   (default: 398)
#   ROOT_PASS    Root CA key passphrase             (prompted if unset)
#   YUBIKEY_PIN  YubiKey PIV PIN                    (prompted if unset)
#
# Example non-interactive run:
#   KEY_ALGO=rsa RSA_BITS=4096 ORG="Acme Corp" ROOT_PASS="s3cr3t" \
#   YUBIKEY_PIN="123456" ./setup-ca.sh /path/to/ca

set -euo pipefail

# ─── Paths ────────────────────────────────────────────────────────────────────
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# Positional arg takes precedence, then CA_DIR env var, then prompted below
CA_DIR="${1:-${CA_DIR:-}}"

OPENSSL=/opt/homebrew/bin/openssl
YKMAN=/opt/homebrew/bin/ykman
YUBICO_PIV_TOOL=/opt/homebrew/bin/yubico-piv-tool
LIBYKCS11=/opt/homebrew/lib/libykcs11.dylib
PKCS11_PROVIDER=/opt/homebrew/lib/ossl-modules/pkcs11prov.dylib

YUBIKEY_SLOT=9c
INT_KEY_LABEL="Private key for Digital Signature"

# ─── Output helpers ───────────────────────────────────────────────────────────
RED=$'\033[0;31m'; GREEN=$'\033[0;32m'; YELLOW=$'\033[1;33m'
BLUE=$'\033[0;34m'; BOLD=$'\033[1m'; NC=$'\033[0m'

info()    { echo -e "${BLUE}[•]${NC} $*"; }
success() { echo -e "${GREEN}[✓]${NC} $*"; }
warn()    { echo -e "${YELLOW}[!]${NC} $*"; }
die()     { echo -e "${RED}[✗]${NC} $*" >&2; exit 1; }
header()  { echo -e "\n${BOLD}${BLUE}── $* ──${NC}"; }

# Prompt with a default value. Usage: ask "Question" "default" -> echoes answer
ask() {
    local prompt="$1" default="$2" value
    read -r -p "  $prompt [${BOLD}${default}${NC}]: " value
    echo "${value:-$default}"
}

# Build an OpenSSL subject string from the CA identity variables
# Usage: build_subj "Common Name"
build_subj() {
    local cn="$1"
    local subj="/C=$COUNTRY/ST=$STATE"
    [[ -n "${LOCALITY:-}" ]] && subj+="/L=$LOCALITY"
    subj+="/O=$ORG/CN=$cn"
    echo "$subj"
}

# Clean up sensitive env vars on exit (normal or error)
cleanup() { unset ROOT_PASS YUBIKEY_PIN PKCS11_PIN 2>/dev/null || true; }
trap cleanup EXIT

# ─── Preflight ────────────────────────────────────────────────────────────────
header "Preflight"

[[ -x "$OPENSSL" ]]           || die "openssl not found at $OPENSSL\n   Install: brew install openssl@3"
[[ -x "$YKMAN" ]]             || die "ykman not found at $YKMAN\n   Install: brew install ykman"
[[ -x "$YUBICO_PIV_TOOL" ]]   || die "yubico-piv-tool not found at $YUBICO_PIV_TOOL\n   Install: brew install yubico-piv-tool"
[[ -f "$LIBYKCS11" ]]         || die "libykcs11 not found at $LIBYKCS11\n   Install: brew install yubico-piv-tool"
[[ -f "$PKCS11_PROVIDER" ]]   || die "pkcs11 provider not found at $PKCS11_PROVIDER\n   Install: brew install libp11"

YUBIKEY_MODEL=$("$YKMAN" info 2>/dev/null | awk -F': ' '/Device type/{print $2}') \
    || die "No YubiKey detected. Insert your YubiKey and try again."
success "YubiKey detected: $YUBIKEY_MODEL"
success "All tools found"

# ─── CA directory ─────────────────────────────────────────────────────────────
header "CA Directory"

if [[ -z "$CA_DIR" ]]; then
    CA_SUBDIR=$(ask "Subdirectory name for this CA" "ca")
    CA_DIR="$SCRIPT_DIR/$CA_SUBDIR"
fi

echo -e "  Path: ${BOLD}$CA_DIR${NC}"
[[ ! -d "$CA_DIR" ]] || die "CA directory already exists: $CA_DIR\n   Remove it first if you want to start fresh."
success "CA directory: $CA_DIR"

# ─── CA identity ──────────────────────────────────────────────────────────────
header "CA Identity"
echo "  Country, State, and Organization must match between Root and Intermediate CAs."
echo "  Locality is optional. Pre-set values via env vars will not be re-prompted."
echo

COUNTRY="${COUNTRY:-$(ask "Country (2-letter code)       " "US")}"
[[ ${#COUNTRY} -eq 2 ]] || die "Country must be a 2-letter ISO code (e.g. US, GB, DE)."

STATE="${STATE:-$(ask       "State or Province             " "California")}"
LOCALITY="${LOCALITY:-$(ask "Locality / City   (optional) " "")}"
ORG="${ORG:-$(ask           "Organization                  " "My Lab PKI")}"

echo
ROOT_CN="${ROOT_CN:-$(ask   "Root CA Common Name           " "$ORG Root CA")}"
INT_CN="${INT_CN:-$(ask     "Intermediate CA Common Name   " "$ORG Intermediate CA")}"

echo
success "Root CA:         $(build_subj "$ROOT_CN")"
success "Intermediate CA: $(build_subj "$INT_CN")"

# ─── Key configuration ────────────────────────────────────────────────────────
header "Key Configuration"
echo "  Press Enter to accept the recommended defaults (shown in bold)."
echo

# Key algorithm — prompt only if KEY_ALGO not already set
if [[ -z "${KEY_ALGO:-}" ]]; then
    echo "  Key algorithm:"
    echo "    1) EC   — recommended (smaller keys, faster, modern TLS)"
    echo "    2) RSA  — maximum compatibility"
    KEY_ALGO=$(ask "Choice (1/2)" "1")
fi

case "$KEY_ALGO" in
    1|ec|EC)
        KEY_ALGO="ec"
        # EC curve — prompt only if EC_CURVE not already set
        if [[ -z "${EC_CURVE:-}" ]]; then
            echo
            echo "  EC curve:"
            echo "    1) P-256 — recommended (128-bit security, universal support)"
            echo "    2) P-384 — higher security (192-bit), slightly larger/slower"
            EC_CURVE=$(ask "Choice (1/2)" "1")
        fi
        case "$EC_CURVE" in
            1|p-256|P-256) EC_CURVE="P-256"; YKMAN_ALGO="ECCP256" ;;
            2|p-384|P-384) EC_CURVE="P-384"; YKMAN_ALGO="ECCP384" ;;
            *) die "Invalid EC_CURVE: $EC_CURVE (valid: P-256, P-384)" ;;
        esac
        RSA_BITS=""
        KEY_DESC="EC $EC_CURVE"
        ;;
    2|rsa|RSA)
        KEY_ALGO="rsa"
        # RSA key size — prompt only if RSA_BITS not already set
        if [[ -z "${RSA_BITS:-}" ]]; then
            echo
            echo "  RSA key size:"
            echo "    1) 2048 — minimum acceptable"
            echo "    2) 4096 — recommended for CA keys"
            RSA_BITS=$(ask "Choice (1/2)" "2")
        fi
        case "$RSA_BITS" in
            1|2048) RSA_BITS=2048; YKMAN_ALGO="RSA2048" ;;
            2|4096) RSA_BITS=4096; YKMAN_ALGO="RSA4096" ;;
            *) die "Invalid RSA_BITS: $RSA_BITS (valid: 2048, 4096)" ;;
        esac
        EC_CURVE=""
        KEY_DESC="RSA-$RSA_BITS"
        ;;
    *) die "Invalid KEY_ALGO: $KEY_ALGO (valid: ec, rsa)" ;;
esac

success "Key algorithm: $KEY_DESC"

# ─── Certificate validity ─────────────────────────────────────────────────────
header "Certificate Validity"
echo "  Press Enter to accept the recommended defaults (shown in bold)."
echo

ROOT_DAYS="${ROOT_DAYS:-$(ask  "Root CA validity in days      (~20 years)" "7300")}"
INT_DAYS="${INT_DAYS:-$(ask    "Intermediate CA validity days (~10 years)" "3650")}"
CERT_DAYS="${CERT_DAYS:-$(ask  "End-entity cert validity days (~13 months)" "398")}"

[[ "$ROOT_DAYS"  =~ ^[0-9]+$ ]] || die "Root CA days must be a number."
[[ "$INT_DAYS"   =~ ^[0-9]+$ ]] || die "Intermediate CA days must be a number."
[[ "$CERT_DAYS"  =~ ^[0-9]+$ ]] || die "End-entity days must be a number."

echo
success "Root CA:       $ROOT_DAYS days"
success "Intermediate:  $INT_DAYS days"
success "End-entity:    $CERT_DAYS days"

# ─── Credentials (collected once) ─────────────────────────────────────────────
header "Credentials"
echo "  Secrets can be pre-set via ROOT_PASS and YUBIKEY_PIN env vars."
echo

if [[ -z "${ROOT_PASS:-}" ]]; then
    while true; do
        read -r -s -p "  Root CA passphrase: " ROOT_PASS; echo
        read -r -s -p "  Confirm passphrase: " ROOT_PASS2; echo
        [[ "$ROOT_PASS" == "$ROOT_PASS2" ]] && break
        warn "Passphrases do not match, try again."
    done
else
    info "Root CA passphrase: (from environment)"
fi
[[ -n "$ROOT_PASS" ]] || die "Root CA passphrase cannot be empty."

echo
if [[ -z "${YUBIKEY_PIN:-}" ]]; then
    read -r -s -p "  YubiKey PIN: " YUBIKEY_PIN; echo
else
    info "YubiKey PIN: (from environment)"
fi
[[ -n "$YUBIKEY_PIN" ]] || die "YubiKey PIN cannot be empty."

"$YUBICO_PIV_TOOL" --action verify-pin --pin "$YUBIKEY_PIN" &>/dev/null \
    || die "YubiKey PIN verification failed. Check your PIN and try again."
success "YubiKey PIN verified"

# Export for libp11 provider — suppresses PKCS11 PIN prompts for all openssl calls
export PKCS11_PIN="$YUBIKEY_PIN"

# ─── Stage 1: Directory structure ─────────────────────────────────────────────
header "Stage 1/5 — Directories"

mkdir -p "$CA_DIR"/root/{private,certs,crl,newcerts}
mkdir -p "$CA_DIR"/intermediate/{private,certs,crl,newcerts,csr}
chmod 700 "$CA_DIR"/root/private "$CA_DIR"/intermediate/private

touch "$CA_DIR"/root/index.txt "$CA_DIR"/intermediate/index.txt
printf '1000\n' > "$CA_DIR"/root/serial
printf '1000\n' > "$CA_DIR"/intermediate/serial
printf '1000\n' > "$CA_DIR"/root/crlnumber
printf '1000\n' > "$CA_DIR"/intermediate/crlnumber

success "Directory structure created at $CA_DIR"

# ─── Stage 2: Config files ────────────────────────────────────────────────────
header "Stage 2/5 — Config files"

# default_bits is only meaningful for RSA; harmlessly ignored for EC
DEFAULT_BITS="${RSA_BITS:-2048}"

# Optional locality line for req_distinguished_name sections
LOCALITY_LINE=""
LOCALITY_DEFAULT_LINE=""
if [[ -n "${LOCALITY:-}" ]]; then
    LOCALITY_LINE="localityName                   = Locality / City"
    LOCALITY_DEFAULT_LINE="localityName_default           = $LOCALITY"
fi

# Root CA openssl.cnf
cat > "$CA_DIR/root/openssl.cnf" << EOF
# Root CA — OpenSSL Configuration
# Key algorithm: $KEY_DESC
# Key lives on disk (archive offline after use)

[ ca ]
default_ca = CA_default

[ CA_default ]
dir               = $CA_DIR/root
certs             = \$dir/certs
crl_dir           = \$dir/crl
new_certs_dir     = \$dir/newcerts
database          = \$dir/index.txt
serial            = \$dir/serial
RANDFILE          = \$dir/private/.rand

private_key       = \$dir/private/root-ca.key
certificate       = \$dir/certs/root-ca.crt

crlnumber         = \$dir/crlnumber
crl               = \$dir/crl/root-ca.crl
crl_extensions    = crl_ext
default_crl_days  = 30

default_md        = sha256
name_opt          = ca_default
cert_opt          = ca_default
default_days      = 3650
preserve          = no
policy            = policy_strict

[ policy_strict ]
countryName            = match
stateOrProvinceName    = match
organizationName       = match
organizationalUnitName = optional
commonName             = supplied
emailAddress           = optional

[ req ]
default_bits        = $DEFAULT_BITS
distinguished_name  = req_distinguished_name
string_mask         = utf8only
default_md          = sha256
x509_extensions     = v3_ca

[ req_distinguished_name ]
countryName                    = Country (2-letter code)
stateOrProvinceName            = State or Province
$LOCALITY_LINE
organizationName               = Organization
commonName                     = Common Name

countryName_default            = $COUNTRY
stateOrProvinceName_default    = $STATE
$LOCALITY_DEFAULT_LINE
organizationName_default       = $ORG

[ v3_ca ]
subjectKeyIdentifier   = hash
authorityKeyIdentifier = keyid:always, issuer
basicConstraints       = critical, CA:true
keyUsage               = critical, keyCertSign, cRLSign

[ v3_intermediate_ca ]
subjectKeyIdentifier   = hash
authorityKeyIdentifier = keyid:always, issuer
basicConstraints       = critical, CA:true, pathlen:0
keyUsage               = critical, keyCertSign, cRLSign

[ crl_ext ]
authorityKeyIdentifier = keyid:always
EOF

# Intermediate CA openssl.cnf
cat > "$CA_DIR/intermediate/openssl.cnf" << EOF
# Intermediate CA — OpenSSL Configuration
# Key algorithm: $KEY_DESC  (private key on YubiKey slot 9C)
# Set PKCS11_PIN env var to suppress PIN prompt when signing

openssl_conf = openssl_init

[ openssl_init ]
providers = provider_sect

[ provider_sect ]
default = default_sect
pkcs11  = pkcs11_sect

[ default_sect ]
activate = 1

[ pkcs11_sect ]
module        = $PKCS11_PROVIDER
pkcs11_module = $LIBYKCS11
activate      = 1

[ ca ]
default_ca = CA_default

[ CA_default ]
dir               = $CA_DIR/intermediate
certs             = \$dir/certs
crl_dir           = \$dir/crl
new_certs_dir     = \$dir/newcerts
database          = \$dir/index.txt
serial            = \$dir/serial
RANDFILE          = \$dir/private/.rand

private_key       = pkcs11:object=Private key for Digital Signature;type=private
certificate       = \$dir/certs/intermediate-ca.crt

crlnumber         = \$dir/crlnumber
crl               = \$dir/crl/intermediate-ca.crl
crl_extensions    = crl_ext
default_crl_days  = 30

default_md        = sha256
name_opt          = ca_default
cert_opt          = ca_default
default_days      = $CERT_DAYS
preserve          = no
policy            = policy_loose
copy_extensions   = copy

[ policy_loose ]
countryName            = optional
stateOrProvinceName    = optional
localityName           = optional
organizationName       = optional
organizationalUnitName = optional
commonName             = supplied
emailAddress           = optional

[ req ]
default_bits        = $DEFAULT_BITS
distinguished_name  = req_distinguished_name
string_mask         = utf8only
default_md          = sha256

[ req_distinguished_name ]
countryName                    = Country (2-letter code)
stateOrProvinceName            = State or Province
$LOCALITY_LINE
organizationName               = Organization
commonName                     = Common Name

countryName_default            = $COUNTRY
stateOrProvinceName_default    = $STATE
$LOCALITY_DEFAULT_LINE
organizationName_default       = $ORG

# Server certificates — TLS server auth only, not valid for client auth
[ server_cert ]
basicConstraints       = critical, CA:FALSE
subjectKeyIdentifier   = hash
authorityKeyIdentifier = keyid, issuer
keyUsage               = critical, digitalSignature, keyEncipherment
extendedKeyUsage       = serverAuth

# Client certificates — client auth only, not valid for server auth
[ client_cert ]
basicConstraints       = critical, CA:FALSE
subjectKeyIdentifier   = hash
authorityKeyIdentifier = keyid, issuer
keyUsage               = critical, digitalSignature
extendedKeyUsage       = clientAuth

[ crl_ext ]
authorityKeyIdentifier = keyid:always
EOF

success "openssl.cnf files written"

# ─── Stage 3: Root CA key and certificate ─────────────────────────────────────
header "Stage 3/5 — Root CA"

info "Generating Root CA private key ($KEY_DESC, AES-256 encrypted)..."
if [[ "$KEY_ALGO" == "ec" ]]; then
    "$OPENSSL" genpkey \
        -algorithm EC \
        -pkeyopt "ec_paramgen_curve:$EC_CURVE" \
        -aes-256-cbc \
        -pass "pass:$ROOT_PASS" \
        -out "$CA_DIR/root/private/root-ca.key" 2>&1 | grep -v '^$' || true
else
    "$OPENSSL" genrsa \
        -aes256 \
        -passout "pass:$ROOT_PASS" \
        -out "$CA_DIR/root/private/root-ca.key" \
        "$RSA_BITS" 2>&1 | grep -v '^$' || true
fi
chmod 400 "$CA_DIR/root/private/root-ca.key"
success "Root CA key generated ($KEY_DESC)"

info "Generating self-signed Root CA certificate (${ROOT_DAYS} days)..."
"$OPENSSL" req -new -x509 \
    -config "$CA_DIR/root/openssl.cnf" \
    -extensions v3_ca \
    -days "$ROOT_DAYS" \
    -sha256 \
    -passin "pass:$ROOT_PASS" \
    -key "$CA_DIR/root/private/root-ca.key" \
    -out "$CA_DIR/root/certs/root-ca.crt" \
    -subj "$(build_subj "$ROOT_CN")"
success "Root CA certificate created"

# ─── Stage 4: Intermediate CA key on YubiKey ──────────────────────────────────
header "Stage 4/5 — Intermediate CA (YubiKey slot $YUBIKEY_SLOT)"

info "Generating $KEY_DESC key pair on YubiKey slot $YUBIKEY_SLOT (key never leaves device)..."
# --pin-policy once: PIN required once per session, not per signing operation.
# Slot 9c defaults to 'always' which would prompt for PIN on every signature.
"$YKMAN" piv keys generate \
    --pin "$YUBIKEY_PIN" \
    --algorithm "$YKMAN_ALGO" \
    --pin-policy once \
    "$YUBIKEY_SLOT" \
    "$CA_DIR/intermediate/private/intermediate-ca-pub.pem"
success "Intermediate CA key generated on YubiKey ($YKMAN_ALGO)"

info "Generating Intermediate CA CSR (signed by YubiKey)..."
"$OPENSSL" req -new \
    -key "pkcs11:object=$INT_KEY_LABEL;type=private" \
    -config "$CA_DIR/intermediate/openssl.cnf" \
    -out "$CA_DIR/intermediate/csr/intermediate-ca.csr" \
    -subj "$(build_subj "$INT_CN")"
success "Intermediate CA CSR created"

info "Signing Intermediate CA certificate with Root CA (${INT_DAYS} days)..."
"$OPENSSL" ca \
    -config "$CA_DIR/root/openssl.cnf" \
    -extensions v3_intermediate_ca \
    -days "$INT_DAYS" \
    -notext -md sha256 -batch \
    -passin "pass:$ROOT_PASS" \
    -in "$CA_DIR/intermediate/csr/intermediate-ca.csr" \
    -out "$CA_DIR/intermediate/certs/intermediate-ca.crt"
success "Intermediate CA certificate signed"

cat "$CA_DIR/intermediate/certs/intermediate-ca.crt" \
    "$CA_DIR/root/certs/root-ca.crt" \
    > "$CA_DIR/intermediate/certs/chain.crt"

# ─── Stage 5: Verify + import ─────────────────────────────────────────────────
header "Stage 5/5 — Verify and import"

"$OPENSSL" verify \
    -CAfile "$CA_DIR/root/certs/root-ca.crt" \
    "$CA_DIR/intermediate/certs/intermediate-ca.crt"
success "Chain verified: Intermediate CA → Root CA"

info "Importing Intermediate CA certificate into YubiKey slot $YUBIKEY_SLOT..."
info "(--verify confirms the certificate matches the private key in the slot)"
"$YKMAN" piv certificates import \
    --pin "$YUBIKEY_PIN" \
    --verify \
    "$YUBIKEY_SLOT" \
    "$CA_DIR/intermediate/certs/intermediate-ca.crt"
success "Certificate imported to YubiKey slot $YUBIKEY_SLOT"

# ─── Summary ──────────────────────────────────────────────────────────────────
echo
echo -e "${BOLD}${GREEN}PKI setup complete.${NC}"
echo
echo -e "  Root CA:              ${BOLD}$(build_subj "$ROOT_CN")${NC}"
echo -e "  Intermediate CA:      ${BOLD}$(build_subj "$INT_CN")${NC}"
echo -e "  Key algorithm:        ${BOLD}$KEY_DESC${NC}"
echo -e "  Root CA validity:     ${BOLD}$ROOT_DAYS days${NC}"
echo -e "  Intermediate CA:      ${BOLD}$INT_DAYS days${NC}"
echo -e "  End-entity certs:     ${BOLD}$CERT_DAYS days${NC}"
echo
echo -e "  Root CA cert:         ${BOLD}$CA_DIR/root/certs/root-ca.crt${NC}"
echo -e "  Intermediate CA cert: ${BOLD}$CA_DIR/intermediate/certs/intermediate-ca.crt${NC}"
echo -e "  Chain file:           ${BOLD}$CA_DIR/intermediate/certs/chain.crt${NC}"
echo -e "  Intermediate config:  ${BOLD}$CA_DIR/intermediate/openssl.cnf${NC}"
echo
echo -e "${YELLOW}${BOLD}ACTION REQUIRED — Root CA key:${NC}"
echo -e "  ${BOLD}$CA_DIR/root/private/root-ca.key${NC}"
echo -e "  1. Copy to your offline USB drive"
echo -e "  2. Then delete from disk: ${BOLD}rm $CA_DIR/root/private/root-ca.key${NC}"
echo
echo -e "${BOLD}Signing certificates:${NC}"
echo
echo    "  Server cert (set PKCS11_PIN first to avoid PIN prompt):"
echo -e "    ${BOLD}export PKCS11_PIN=<your-pin>${NC}"
echo    "    openssl ca -config $CA_DIR/intermediate/openssl.cnf \\"
echo    "      -extensions server_cert -notext -md sha256 -in <csr> -out <crt>"
echo
echo    "  Client cert:"
echo    "    openssl ca -config $CA_DIR/intermediate/openssl.cnf \\"
echo    "      -extensions client_cert -notext -md sha256 -in <csr> -out <crt>"
