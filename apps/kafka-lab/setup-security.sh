#!/usr/bin/env bash
set -euo pipefail

cd -- "$(dirname -- "${BASH_SOURCE[0]}")"
umask 077
if [[ -f .security/ready ]]; then
    echo 'Lab security files already exist.'
    exit 0
fi
tmp=$(mktemp -d .security-XXXXXXXX)
trap 'rm -rf -- "$tmp"' EXIT
broker_password=$(openssl rand -hex 32)
client_password=$(openssl rand -hex 32)
openssl req -x509 -newkey rsa:3072 -nodes -sha256 -days 3650 -subj '/CN=Kafka lab CA' \
    -addext 'basicConstraints=critical,CA:TRUE' -addext 'keyUsage=critical,keyCertSign,cRLSign' \
    -keyout "$tmp/ca.key" -out "$tmp/ca.pem"

for node in kafka-{1..3}; do
    dir="$tmp/$node"
    mkdir "$dir"
    openssl req -new -newkey rsa:2048 -nodes -subj "/CN=$node" -keyout "$dir/key" -out "$dir/request"
    printf 'subjectAltName=DNS:%s,DNS:localhost,IP:127.0.0.1\nextendedKeyUsage=serverAuth\nbasicConstraints=CA:FALSE\n' "$node" > "$dir/extensions"
    openssl x509 -req -in "$dir/request" -CA "$tmp/ca.pem" -CAkey "$tmp/ca.key" -CAcreateserial \
        -days 825 -sha256 -extfile "$dir/extensions" -out "$dir/cert"
    cat "$dir/key" "$dir/cert" > "$dir/server.pem"
    cp "$tmp/ca.pem" "$dir/ca.pem"
    rm "$dir/key" "$dir/cert" "$dir/request" "$dir/extensions"
    cat > "$dir/server.jaas" <<JAAS
KafkaServer {
    org.apache.kafka.common.security.plain.PlainLoginModule required
    username="broker" password="$broker_password" user_broker="$broker_password";
};
host.KafkaServer {
    org.apache.kafka.common.security.plain.PlainLoginModule required
    user_lab="$client_password";
};
JAAS
done

cat > "$tmp/client.properties" <<PROPERTIES
security.protocol=SASL_SSL
sasl.mechanism=PLAIN
sasl.jaas.config=org.apache.kafka.common.security.plain.PlainLoginModule required username="lab" password="$client_password";
ssl.truststore.type=PEM
ssl.truststore.location=$PWD/.security/ca.pem
PROPERTIES
for node in kafka-{1..3}; do
    sed 's|^ssl.truststore.location=.*|ssl.truststore.location=/lab-security/ca.pem|' \
        "$tmp/client.properties" > "$tmp/$node/client.properties"
done
cat > "$tmp/kafkactl.yml" <<YAML
contexts:
  lab:
    brokers: ["127.0.0.1:9092", "127.0.0.1:9093", "127.0.0.1:9094"]
    tls:
      enabled: true
      ca: "$PWD/.security/ca.pem"
    sasl:
      enabled: true
      mechanism: plaintext
      username: lab
      password: "$client_password"
YAML
touch "$tmp/ready"
mv -T -- "$tmp" .security
