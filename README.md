# Test PKI Setup Script

Automated setup for a two-tier test Certificate Authority backed by a YubiKey:

```
Root CA  (key stored offline)
└── Intermediate CA  (key on YubiKey PIV slot 9c)
    ├── Server certificates  (TLS server auth only)
    └── Client certificates  (TLS client auth only)
```

The script collects all configuration interactively with sensible defaults. Any value can be pre-set via environment variable to skip its prompt, enabling fully non-interactive runs for automation.

---

## Prerequisites

Install via Homebrew:

```bash
brew install openssl@3 ykman yubico-piv-tool libp11
```

You will also need:
- A YubiKey with the PIV applet enabled (YubiKey 4 or 5 series)
- The YubiKey PIN already configured (factory default is `123456`)

---

## Quick Start

```bash
./setup-ca.sh
```

The script will prompt for everything: CA directory, subject identity, key algorithm, validity periods, Root CA passphrase, and YubiKey PIN.

To specify the CA directory as an argument:

```bash
./setup-ca.sh /path/to/my-ca
```

---

## Environment Variables

All interactive prompts can be bypassed by setting the corresponding environment variable before running the script. Variables not set will be prompted for as normal.

### CA Directory

| Variable | Description | Default |
|----------|-------------|---------|
| `CA_DIR` | Path for the CA directory | Prompted |

```bash
# Via positional argument
./setup-ca.sh ~/pki/my-ca

# Via environment variable
CA_DIR=~/pki/my-ca ./setup-ca.sh
```

### CA Identity

| Variable | Description | Default |
|----------|-------------|---------|
| `COUNTRY` | 2-letter ISO country code | `US` |
| `STATE` | State or province | `California` |
| `LOCALITY` | Locality / city (optional) | *(empty)* |
| `ORG` | Organization name | `My Lab PKI` |
| `ROOT_CN` | Root CA common name | `$ORG Root CA` |
| `INT_CN` | Intermediate CA common name | `$ORG Intermediate CA` |

```bash
# Minimal identity example
ORG="Acme Corp" ./setup-ca.sh

# Full identity example — ROOT_CN and INT_CN default from ORG if not set
COUNTRY=GB \
STATE=England \
LOCALITY=London \
ORG="Acme Corp" \
ROOT_CN="Acme Corp Root CA" \
INT_CN="Acme Corp TLS CA" \
./setup-ca.sh
```

### Key Algorithm

| Variable | Values | Default |
|----------|--------|---------|
| `KEY_ALGO` | `ec` or `rsa` | `ec` (recommended) |
| `EC_CURVE` | `P-256` or `P-384` (when `KEY_ALGO=ec`) | `P-256` |
| `RSA_BITS` | `2048` or `4096` (when `KEY_ALGO=rsa`) | `4096` |

```bash
# EC with P-384 curve
KEY_ALGO=ec EC_CURVE=P-384 ./setup-ca.sh

# RSA-4096
KEY_ALGO=rsa RSA_BITS=4096 ./setup-ca.sh
```

### Certificate Validity

| Variable | Description | Default |
|----------|-------------|---------|
| `ROOT_DAYS` | Root CA validity in days | `7300` (~20 years) |
| `INT_DAYS` | Intermediate CA validity in days | `3650` (~10 years) |
| `CERT_DAYS` | End-entity cert validity in days | `398` (~13 months) |

The 398-day default for `CERT_DAYS` follows current browser and public CA guidance (Apple enforced maximum). Adjust if you don't need public CA compatibility.

```bash
ROOT_DAYS=3650 INT_DAYS=1825 CERT_DAYS=90 ./setup-ca.sh
```

### Credentials

| Variable | Description |
|----------|-------------|
| `ROOT_PASS` | Root CA key passphrase |
| `YUBIKEY_PIN` | YubiKey PIV PIN |

These are prompted interactively by default. Setting them via environment variable enables fully non-interactive use.

> **Security note:** Environment variables are visible to other processes on the system (e.g. via `/proc`). Only use these in controlled environments or CI pipelines with secret management.

```bash
ROOT_PASS="my-passphrase" YUBIKEY_PIN="123456" ./setup-ca.sh
```

---

## Fully Non-Interactive Example

```bash
CA_DIR=~/pki/acme-ca \
COUNTRY=US \
STATE=California \
LOCALITY="San Francisco" \
ORG="Acme Corp" \
ROOT_CN="Acme Corp Root CA" \
INT_CN="Acme Corp TLS Intermediate CA" \
KEY_ALGO=ec \
EC_CURVE=P-256 \
ROOT_DAYS=7300 \
INT_DAYS=3650 \
CERT_DAYS=398 \
ROOT_PASS="correct-horse-battery-staple" \
YUBIKEY_PIN="123456" \
./setup-ca.sh
```

---

## After Setup

After the script completes:

1. **Copy the Root CA key to offline storage** and delete it from disk:
   ```bash
   cp ~/pki/my-ca/root/private/root-ca.key /Volumes/USB/
   rm ~/pki/my-ca/root/private/root-ca.key
   ```

2. **Trust the Root CA** on hosts that need to verify your certificates:
   ```bash
   # macOS system trust
   sudo security add-trusted-cert -d -r trustRoot \
     -k /Library/Keychains/System.keychain \
     ~/pki/my-ca/root/certs/root-ca.crt
   ```

### Signing a Server Certificate

```bash
# 1. Generate a key and CSR (on the server or locally)
openssl req -newkey rsa:2048 -nodes \
  -keyout server.key \
  -out server.csr \
  -subj "/CN=myapp.example.local" \
  -addext "subjectAltName=DNS:myapp.example.local"

# 2. Sign with the Intermediate CA (prompts for YubiKey PIN)
export PKCS11_PIN=<your-pin>   # optional — suppresses PIN prompt
openssl ca \
  -config ~/pki/my-ca/intermediate/openssl.cnf \
  -extensions server_cert \
  -notext -md sha256 \
  -in server.csr \
  -out server.crt
```

### Signing a Client Certificate

```bash
# 1. Generate a key and CSR
openssl req -newkey rsa:2048 -nodes \
  -keyout client.key \
  -out client.csr \
  -subj "/CN=Alice"

# 2. Sign with the Intermediate CA
openssl ca \
  -config ~/pki/my-ca/intermediate/openssl.cnf \
  -extensions client_cert \
  -notext -md sha256 \
  -in client.csr \
  -out client.crt
```

### Verifying a Certificate Chain

```bash
openssl verify \
  -CAfile ~/pki/my-ca/root/certs/root-ca.crt \
  -untrusted ~/pki/my-ca/intermediate/certs/intermediate-ca.crt \
  server.crt
```

---

## Directory Structure

```
<CA_DIR>/
├── root/
│   ├── openssl.cnf          # Root CA configuration
│   ├── private/
│   │   └── root-ca.key      # Root CA private key — ARCHIVE OFFLINE
│   ├── certs/
│   │   └── root-ca.crt      # Root CA certificate
│   ├── crl/
│   ├── newcerts/
│   ├── index.txt
│   ├── serial
│   └── crlnumber
└── intermediate/
    ├── openssl.cnf          # Intermediate CA configuration (PKCS11 provider)
    ├── private/
    │   └── intermediate-ca-pub.pem  # Public key only — private key is on YubiKey
    ├── certs/
    │   ├── intermediate-ca.crt
    │   └── chain.crt        # Intermediate + Root bundled
    ├── csr/
    ├── crl/
    ├── newcerts/
    ├── index.txt
    ├── serial
    └── crlnumber
```

---

## How It Works

- **Root CA key** is generated with OpenSSL (`genrsa` for RSA, `genpkey` for EC), encrypted with AES-256, and stored on disk temporarily. You archive it offline after setup.
- **Intermediate CA key** is generated directly on the YubiKey PIV slot 9c using `ykman`. The private key never leaves the device.
- **OpenSSL ↔ YubiKey** integration uses the `libp11` PKCS#11 provider (OpenSSL 3.x native provider API). The provider is configured in `intermediate/openssl.cnf` so no environment variables or command-line flags are needed when signing.
- **PIN policy** on the YubiKey is set to `once` — the PIN is required once per session, not on every signing operation.
- **Server and client certs** use separate extension profiles (`server_cert` / `client_cert`) so each cert is valid for exactly one purpose.
