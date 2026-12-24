#!/usr/bin/env bash
# Runs the containers of compose.yaml in Azure instead, on one AKS cluster. Konnect and all policies stay the same.
#   bash aks.sh up        create the cluster and start everything. Run it again after a change of a file or key.
#   bash aks.sh test      run tests/test-all.sh against it. Add east or west for one region.
#   bash aks.sh connect   make it reachable on localhost:8000, 8101 and 8102, until Ctrl+C
#   bash aks.sh status    show what is running
#   bash aks.sh stop      pause the cluster, so the machine costs nothing. "start" resumes it.
#   bash aks.sh down      delete everything in Azure
# Nothing gets a public address. It costs money from "up" until "down".
# Other values: AKS_LOCATION=westus3 AKS_NODE_SIZE=Standard_D4as_v5 bash aks.sh up
set -euo pipefail
cd "$(dirname "$0")"

GROUP="${AKS_GROUP:-kong-ai-gateway-rg}"
CLUSTER="${AKS_CLUSTER:-kong-ai-gateway}"
LOCATION="${AKS_LOCATION:-eastus}"
NODE_SIZE="${AKS_NODE_SIZE:-Standard_D4s_v7}"
NAMESPACE=ai-gateway
TAG=kong-ai-gateway-lift-and-shift
# A file of its own, so that this never touches another cluster
export KUBECONFIG="$HOME/.kube/$CLUSTER-aks"

fail() { echo "$1" >&2; exit 1; }
kube() { kubectl --namespace "$NAMESPACE" "$@"; }

need() {
  local tool
  for tool in "$@"; do command -v "$tool" > /dev/null || fail "$tool is missing. Install both with: brew install azure-cli kubectl"; done
}

signed_in() {
  need az
  az account show --output none 2> /dev/null || fail "Sign in first: az login"
}

# Prints "ours", "other" or "none". This script only changes and deletes a group that it created itself.
group_owner() {
  [ "$(az group exists --name "$GROUP")" = true ] || { echo none; return; }
  if [ "$(az group show --name "$GROUP" --query tags.createdBy --output tsv)" = "$TAG" ]; then echo ours; else echo other; fi
}

our_group() {
  [ "$(group_owner)" = ours ] || fail "There is no group $GROUP that this script created."
}

# Docker has its own DNS. In Kubernetes the names have fixed addresses, so the load balancer looks them up once.
haproxy_config() {
  sed -e "/^# Docker's built-in DNS/d" -e '/^resolvers docker/,/^$/d' \
    -e 's/ resolvers docker init-addr last,libc,none/ init-addr last,libc/' haproxy.cfg
}

# gateway REGION: a gateway, with the same settings as in compose.yaml
gateway() {
  cat << EOF
---
apiVersion: v1
kind: Service
metadata: { name: ai-$1 }
spec:
  selector: { app: ai-$1 }
  ports:
    - { name: proxy, port: 8000 }
    - { name: status, port: 8100 }
---
apiVersion: apps/v1
kind: Deployment
metadata: { name: ai-$1 }
spec:
  replicas: 1
  selector: { matchLabels: { app: ai-$1 } }
  template:
    metadata:
      labels: { app: ai-$1 }
      annotations: { files: "$FILES" }
    spec:
      enableServiceLinks: false
      automountServiceAccountToken: false
      securityContext: { fsGroup: 1000 } # lets Kong read the private key
      containers:
        - name: gateway
          image: $GATEWAY_IMAGE
          envFrom:
            - secretRef: { name: endpoints-$1 }
            - secretRef: { name: gateway-keys }
          env:
            - { name: KONG_ROLE, value: data_plane }
            - { name: KONG_DATABASE, value: "off" }
            - { name: KONG_VITALS, value: "off" }
            - { name: KONG_KONNECT_MODE, value: "on" }
            - { name: KONG_NGINX_WORKER_PROCESSES, value: "1" }
            - { name: KONG_STATUS_LISTEN, value: "0.0.0.0:8100" }
            - { name: KONG_CLUSTER_MTLS, value: pki }
            - { name: KONG_CLUSTER_CERT, value: /etc/kong/certs/data-plane.crt }
            - { name: KONG_CLUSTER_CERT_KEY, value: /etc/kong/certs/data-plane.key }
            - { name: KONG_LUA_SSL_TRUSTED_CERTIFICATE, value: system }
          ports: [{ containerPort: 8000 }, { containerPort: 8100 }]
          # Ready only once it has received its setup from Konnect
          readinessProbe:
            httpGet: { path: /status/ready, port: 8100 }
            periodSeconds: 5
          livenessProbe:
            httpGet: { path: /status, port: 8100 }
            initialDelaySeconds: 60
            periodSeconds: 15
            timeoutSeconds: 5
          resources:
            requests: { cpu: 250m, memory: 1Gi }
            limits: { memory: 3Gi }
          volumeMounts:
            - { name: certs, mountPath: /etc/kong/certs, readOnly: true }
      volumes:
        - name: certs
          secret: { secretName: data-plane-certificate, defaultMode: 0440 }
EOF
}

# service NAME PORT MEMORY MEMORY_LIMIT: the address of a container, and the start of its deployment. The container itself follows.
service() {
  cat << EOF
---
apiVersion: v1
kind: Service
metadata: { name: $1 }
spec:
  selector: { app: $1 }
  ports: [{ port: $2 }]
---
apiVersion: apps/v1
kind: Deployment
metadata: { name: $1 }
spec:
  replicas: 1
  selector: { matchLabels: { app: $1 } }
  template:
    metadata:
      labels: { app: $1 }
      annotations: { files: "$FILES" }
    spec:
      enableServiceLinks: false
      automountServiceAccountToken: false
      containers:
        - name: $1
          ports: [{ containerPort: $2 }]
          readinessProbe: { tcpSocket: { port: $2 }, periodSeconds: 5 }
          resources: { requests: { cpu: 100m, memory: $3 }, limits: { memory: $4 } }
EOF
}

# Service names must stay as they are in compose.yaml, because the policies in Konnect use them: redis, pii, mcp-everything
manifest() {
  gateway east
  gateway west
  service redis 6379 64Mi 128Mi
  cat << EOF
          image: $REDIS_IMAGE
          args: [redis-server, --save, "", --appendonly, "no", --maxmemory, 64mb, --maxmemory-policy, volatile-ttl]
EOF
  service pii 8080 1Gi 2Gi
  cat << EOF
          image: $PII_IMAGE
          env: [{ name: GUNICORN_WORKERS, value: "1" }]
EOF
  service mcp-everything 3001 256Mi 512Mi
  cat << EOF
          image: $MCP_IMAGE
          command: [npx, -y, "$MCP_PACKAGE", streamableHttp]
          env: [{ name: HOST, value: 0.0.0.0 }, { name: PORT, value: "3001" }]
EOF
  service ai-lb 8000 64Mi 256Mi
  cat << EOF
          image: $LB_IMAGE
          volumeMounts: [{ name: config, mountPath: /usr/local/etc/haproxy, readOnly: true }]
      volumes: [{ name: config, configMap: { name: haproxy } }]
EOF
}

# The versions come from compose.yaml, so there is one place to change them
read_versions() {
  image() { sed -nE "s#^ +image: ($1:[^ ]+).*#\1#p" compose.yaml | head -1; }
  GATEWAY_IMAGE="$(image kong/kong-ai-gateway)"
  PII_IMAGE="$(image kong/ai-pii-service)"
  REDIS_IMAGE="$(image redis)"
  MCP_IMAGE="$(image node)"
  LB_IMAGE="$(image haproxy)"
  MCP_PACKAGE="$(sed -nE 's#.*npx -y ([^ ]+).*#\1#p' compose.yaml | head -1)"
  local value
  for value in "$GATEWAY_IMAGE" "$PII_IMAGE" "$REDIS_IMAGE" "$MCP_IMAGE" "$LB_IMAGE" "$MCP_PACKAGE"; do
    [ -n "$value" ] || fail "Could not read all versions from compose.yaml"
  done
}

# store KIND NAME OPTIONS: create or update a secret or config map. The values go through files, never the command line.
store() { kube create "$@" --dry-run=client --output yaml | kube apply --filename - ; }

up() {
  local file owner answer
  need kubectl
  for file in .env.gateway endpoints.east.env endpoints.west.env certs/data-plane.crt certs/data-plane.key; do
    [ -s "$file" ] || fail "$file is missing. Set the gateways up on this computer first, see docs/setup.md."
  done
  read_versions
  # A different value restarts the containers, so that they pick up a changed file or key
  FILES="$(cat .env.gateway endpoints.*.env certs/data-plane.* haproxy.cfg | cksum | tr ' ' '-')"
  signed_in
  owner="$(group_owner)"
  [ "$owner" != other ] || fail "The group $GROUP already exists and was not made by this script. Choose another: AKS_GROUP=name bash aks.sh up"

  if [ "$owner" = none ]; then
    echo "Subscription: $(az account show --query name --output tsv)"
    echo "New group:    $GROUP in $LOCATION"
    echo "New cluster:  $CLUSTER, with one $NODE_SIZE machine"
    echo "This costs money until you run: bash aks.sh down"
    read -rp "Type yes to create it: " answer
    [ "$answer" = yes ] || fail "Nothing was created."
    az group create --name "$GROUP" --location "$LOCATION" --tags "createdBy=$TAG" --output none
  fi
  if ! az aks show --resource-group "$GROUP" --name "$CLUSTER" --output none 2> /dev/null; then
    echo "Creating the cluster. This takes some minutes."
    az aks create --resource-group "$GROUP" --name "$CLUSTER" --location "$LOCATION" --tier free \
      --node-count 1 --node-vm-size "$NODE_SIZE" --no-ssh-key --output none ||
      fail "The cluster was not created. If the machine size is the problem, try: AKS_NODE_SIZE=Standard_D4as_v5 bash aks.sh up. To clean up: bash aks.sh down"
  fi
  credentials

  kubectl create namespace "$NAMESPACE" --dry-run=client --output yaml | kubectl apply --filename -
  store secret generic gateway-keys --from-env-file=.env.gateway
  store secret generic endpoints-east --from-env-file=endpoints.east.env
  store secret generic endpoints-west --from-env-file=endpoints.west.env
  store secret generic data-plane-certificate --from-file=certs/data-plane.crt --from-file=certs/data-plane.key
  haproxy_config | store configmap haproxy --from-file=haproxy.cfg=/dev/stdin
  manifest | kube apply --filename -
  wait_ready
  echo "Everything runs in Azure. Next: docker compose stop, then bash aks.sh test"
}

credentials() {
  mkdir -p "$HOME/.kube"
  az aks get-credentials --resource-group "$GROUP" --name "$CLUSTER" --file "$KUBECONFIG" --overwrite-existing --only-show-errors
}

wait_ready() {
  local name
  echo "Waiting for the containers"
  for name in redis pii mcp-everything ai-east ai-west ai-lb; do
    if ! kube rollout status "deployment/$name" --timeout=10m; then
      kube get pods
      kube logs "deployment/$name" --tail=20 || true
      fail "$name did not start. The lines above say why."
    fi
  done
}

connected() {
  need kubectl
  [ -s "$KUBECONFIG" ] || fail "Not set up on this computer yet. Run: bash aks.sh up"
  kube get deployment ai-lb --output name > /dev/null || fail "The cluster does not answer. If it is stopped, run: bash aks.sh start"
}

# forward SERVICE PORT: keep a port of this computer connected, also after a container restarts
FORWARDS=()
forward() {
  (
    child=""
    trap '[ -z "$child" ] || kill "$child" 2> /dev/null; exit 0' TERM INT
    while true; do
      kubectl --namespace "$NAMESPACE" port-forward "service/$1" "$2:8000" > /dev/null 2>&1 &
      child=$!
      wait "$child" || true
      sleep 1
    done
  ) &
  FORWARDS+=("$!")
}

open_ports() {
  local port
  connected
  for port in 8000 8101 8102; do
    if curl -s -o /dev/null --max-time 2 "http://localhost:$port/"; then
      fail "Port $port is in use, probably by the containers on this computer. Stop them first: docker compose stop"
    fi
  done
  trap 'kill ${FORWARDS[@]+"${FORWARDS[@]}"} 2> /dev/null || true' EXIT
  trap 'exit 130' INT TERM
  forward ai-lb 8000
  forward ai-east 8101
  forward ai-west 8102
  for port in 8000 8101 8102; do
    curl -s -o /dev/null --retry 15 --retry-delay 1 --retry-connrefused "http://localhost:$port/" ||
      fail "Port $port could not be connected."
  done
}

# AKS keeps the machine, disk and network in a second group, which is deleted together with the cluster
down() {
  local groups group answer left
  signed_in
  our_group
  groups="$GROUP"
  group="$(az aks show --resource-group "$GROUP" --name "$CLUSTER" --query nodeResourceGroup --output tsv 2> /dev/null ||
    echo "MC_${GROUP}_${CLUSTER}_${LOCATION}")"
  [ "$(az group exists --name "$group")" = false ] || groups="$groups $group"
  echo "This deletes these groups in Azure, with everything in them:"
  for group in $groups; do
    echo
    echo "$group"
    az resource list --resource-group "$group" --query "[].[type, name]" --output tsv | sed 's/^/  /'
  done
  echo
  read -rp "Type $GROUP to delete all of it: " answer
  [ "$answer" = "$GROUP" ] || fail "Nothing was deleted."
  echo "Deleting. This takes some minutes."
  az group delete --name "$GROUP" --yes
  # Check that both groups are really gone
  left=""
  for group in $groups; do
    [ "$(az group exists --name "$group")" = false ] || left="$left $group"
  done
  [ -z "$left" ] || fail "Still in Azure, and it may cost money:$left. Look at it in the Azure portal."
  rm -f "$KUBECONFIG"
  echo "Deleted, and checked: nothing of this setup is left in Azure. Konnect was not touched."
}

case "${1:-}" in
  up) up ;;
  test)
    open_ports
    RUNS_IN=aks bash tests/test-all.sh "${@:2}"
    ;;
  connect)
    open_ports
    echo "Connected to Azure: localhost:8000, east on 8101, west on 8102. Press Ctrl+C to stop."
    wait
    ;;
  status) connected; kube get pods --output wide; echo; kube get services ;;
  stop)
    signed_in; our_group
    echo "Stopping the cluster"
    az aks stop --resource-group "$GROUP" --name "$CLUSTER"
    echo "Stopped. The disk still costs a little. Resume with: bash aks.sh start"
    ;;
  start)
    signed_in; our_group; need kubectl
    echo "Starting the cluster"
    az aks start --resource-group "$GROUP" --name "$CLUSTER"
    credentials
    wait_ready
    ;;
  down) down ;;
  *) sed -n '2,11s/^# \{0,1\}//p' "$0"; exit 1 ;;
esac
