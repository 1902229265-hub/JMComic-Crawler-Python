#!/bin/bash
set -euo pipefail
# Only an isolated, unsigned simulator copy receives the loopback client.
# Never add the test certificate to host keychains, Release or a physical device.
app=app.pocketjm.reader
tmp=$(mktemp -d)
server=""
cleanup() {
    if [ -n "$server" ]; then kill "$server" 2>/dev/null || true; fi
    rm -rf "$tmp"
}
trap cleanup EXIT
cat > "$tmp/authority.cnf" <<'EOF'
[req]
prompt=no
distinguished_name=dn
x509_extensions=ca
[dn]
CN=PocketJM ephemeral simulator tests
[ca]
basicConstraints=critical,CA:true
keyUsage=critical,keyCertSign,cRLSign
EOF
cat > "$tmp/leaf.cnf" <<'EOF'
basicConstraints=critical,CA:false
keyUsage=critical,digitalSignature,keyEncipherment
extendedKeyUsage=serverAuth
subjectAltName=IP:127.0.0.1
EOF
openssl req -new -x509 -config "$tmp/authority.cnf" -newkey rsa:2048 -nodes -sha256 -days 2 -keyout "$tmp/authority.key" -out "$tmp/authority.pem"
openssl req -new -newkey rsa:2048 -nodes -subj /CN=127.0.0.1 -keyout "$tmp/local.key" -out "$tmp/local.csr"
openssl x509 -req -in "$tmp/local.csr" -CA "$tmp/authority.pem" -CAkey "$tmp/authority.key" -CAcreateserial -days 1 -sha256 -extfile "$tmp/leaf.cnf" -out "$tmp/local.pem"
openssl x509 -in "$tmp/authority.pem" -outform der -out "$tmp/root.cer"
xcrun simctl keychain "$SIM_ID" add-root-cert "$tmp/root.cer"
python3 tests/loopback_server.py "$tmp/counts" "$tmp/local.pem" "$tmp/local.key" &
server=$!
xcrun simctl terminate "$SIM_ID" "$app" || true
cp -R sim/Build/Products/Debug-iphonesimulator/PocketJM.app "$tmp/"
test -f "$tmp/PocketJM.app/Embedded/pocket.py"
echo >> "$tmp/PocketJM.app/Embedded/pocket.py"
cat tests/loopback_source.py >> "$tmp/PocketJM.app/Embedded/pocket.py"
xcrun simctl install "$SIM_ID" "$tmp/PocketJM.app"
folder=$(xcrun simctl get_app_container "$SIM_ID" "$app" data)
result="$folder/Documents/transfer-test.txt"
rm -f "$result"
for attempt in {1..50}; do
    test -f "$tmp/counts" && break
    kill -0 "$server"
    sleep 0.2
done
test -f "$tmp/counts"
xcrun simctl launch --stdout="$tmp/out" --stderr="$tmp/err" "$SIM_ID" "$app" --loopback-transfers "$@"
for i in {1..240}; do
    test -f "$result" && break
    sleep 1
done
tail -30 "$tmp/err" "$tmp/out" || true
wc -l "$tmp/counts"
cat "$result"
echo
grep -q '^PASS' "$result"
python3 tests/loopback_server.py "$tmp/counts"
xcrun simctl terminate "$SIM_ID" "$app" || true
xcrun simctl install "$SIM_ID" sim/Build/Products/Debug-iphonesimulator/PocketJM.app
