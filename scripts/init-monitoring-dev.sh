#!/usr/bin/env bash
# 개발 전용. CA 개인 키는 호스트에만 두고 각 서비스에는 필요한 파일만 마운트한다.
set -euo pipefail
umask 077

root="$(cd "$(dirname "$0")/.." && pwd -P)"
dir="$root/monitoring/.secrets"

fail() { printf '%s\n' "$1" >&2; exit 1; }

check_pair() {
    local cert_pub key_pub
    cert_pub="$(openssl x509 -in "$1" -noout -pubkey)"
    key_pub="$(openssl pkey -in "$2" -passin pass: -pubout)"
    [[ "$cert_pub" == "$key_pub" ]] || fail "인증서와 개인 키가 일치하지 않습니다 ($1)"
}

verify() (
    cd "$1"
    for file in ca.key ca.crt backend.key backend.crt prometheus_password; do
        [[ -f "$file" && -s "$file" && ! -L "$file" ]] || fail "파일을 확인하세요 ($file)"
    done
    check_pair ca.crt ca.key
    check_pair backend.crt backend.key
    openssl verify -CAfile ca.crt -purpose sslserver -verify_hostname backend backend.crt
    grep -Eq '^[0-9a-f]{64}$' prometheus_password && [[ "$(wc -c < prometheus_password)" -eq 65 ]] ||
        fail "Prometheus 비밀번호 파일의 형식이 올바르지 않습니다."
)

[[ ! -L "$root/monitoring" && ! -L "$dir" ]] || fail "인증서 디렉터리에 심볼릭 링크를 사용할 수 없습니다."
mkdir -p "$dir"
# 완성된 파일만 한 번에 공개하고 동시 실행 중에는 재발급하지 않는다.
mkdir "$dir/.init" || fail "초기화가 진행 중이거나 이전 작업이 중단되었습니다."
trap 'rm -rf "$dir/.init"' EXIT
grafana_secret="$dir/grafana_admin_password"
if [[ ! -e "$grafana_secret" && ! -L "$grafana_secret" ]]; then
    openssl rand -hex 24 > "$dir/.init/grafana_admin_password"
    mv "$dir/.init/grafana_admin_password" "$grafana_secret"
fi
[[ -f "$grafana_secret" && -s "$grafana_secret" && ! -L "$grafana_secret" ]] ||
    fail "Grafana 초기 관리자 비밀번호 파일을 확인하세요."

if [[ -e "$dir/dev" || -L "$dir/dev" ]]; then
    [[ -d "$dir/dev" && ! -L "$dir/dev" ]] || fail "개발용 인증서 디렉터리를 확인하세요."
    verify "$dir/dev"
    echo '기존 개발용 인증서와 비밀번호를 유지합니다.'
    exit 0
fi

cd "$dir/.init"
mkdir dev

openssl genpkey -algorithm RSA -pkeyopt rsa_keygen_bits:3072 -out dev/ca.key -quiet
openssl req -new -x509 -key dev/ca.key -sha256 -days 1825 -out dev/ca.crt \
    -subj '/CN=CERT-IS Dev Monitoring CA' \
    -addext 'basicConstraints=critical,CA:TRUE,pathlen:0' \
    -addext 'keyUsage=critical,keyCertSign,cRLSign'

openssl genpkey -algorithm RSA -pkeyopt rsa_keygen_bits:2048 -out dev/backend.key -quiet
openssl req -new -key dev/backend.key -subj '/CN=backend' -out backend.csr
cat > server.ext <<'EOF'
subjectAltName=DNS:backend
basicConstraints=critical,CA:FALSE
keyUsage=critical,digitalSignature,keyEncipherment
extendedKeyUsage=serverAuth
EOF
openssl x509 -req -in backend.csr -CA dev/ca.crt -CAkey dev/ca.key \
    -CAserial ca.srl -CAcreateserial -days 365 -sha256 -extfile server.ext -out dev/backend.crt
openssl rand -hex 32 > dev/prometheus_password

verify dev
mv dev "$dir/dev"
echo '개발용 인증서와 비밀번호를 monitoring/.secrets/dev/에 생성했습니다.'
