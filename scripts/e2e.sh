#!/usr/bin/env bash
# End-to-end check on kind: initial sync -> Git changes sync automatically -> drift detection -> self-heal -> manual sync -> prune.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
CONTEXT="kind-swiftcd"
PORT="${PORT:-18080}"
SERVER="http://127.0.0.1:$PORT"
export DEMO_REPO="$(mktemp -d)/demo-repo"
WORK_DIR="$(mktemp -d)"
APPS_DIR="$(mktemp -d)"
kc() { kubectl --context "$CONTEXT" "$@"; }

cd "$ROOT"
swift build
"$ROOT/scripts/setup-kind.sh"
"$ROOT/scripts/init-demo-repo.sh"

kc delete namespace e2e-auto e2e-manual e2e-heal --ignore-not-found --wait=true

cat > "$APPS_DIR/auto.yaml" <<EOF
name: e2e-auto
source: { repoURL: $DEMO_REPO, path: guestbook, targetRevision: main }
destination: { namespace: e2e-auto }
syncPolicy: { automated: true }
EOF
cat > "$APPS_DIR/heal.yaml" <<EOF
name: e2e-heal
source: { repoURL: $DEMO_REPO, path: guestbook, targetRevision: main }
destination: { namespace: e2e-heal }
syncPolicy: { automated: true, selfHeal: true }
EOF
cat > "$APPS_DIR/manual.yaml" <<EOF
name: e2e-manual
source: { repoURL: $DEMO_REPO, path: guestbook, targetRevision: main }
destination: { namespace: e2e-manual }
EOF

SERVER_LOG="$WORK_DIR/server.log"
.build/debug/swiftcd-server --apps "$APPS_DIR" --port "$PORT" --interval 3 --work-dir "$WORK_DIR" --context "$CONTEXT" > >(tee "$SERVER_LOG") 2>&1 &
SERVER_PID=$!
trap 'kill $SERVER_PID 2>/dev/null || true; kc delete namespace e2e-auto e2e-manual e2e-heal --ignore-not-found --wait=false >/dev/null' EXIT

cli() { .build/debug/swiftcd app "$@" --server "$SERVER"; }

# Wait until the NAME SYNC HEALTH columns match
wait_for() {
  local app="$1" sync="$2" health="$3"
  for _ in $(seq 1 60); do
    if cli list 2>/dev/null | awk -v a="$app" -v s="$sync" -v h="$health" '$1==a && $2==s && $3==h {found=1} END {exit !found}'; then
      echo "ok: $app is $sync/$health"
      return 0
    fi
    sleep 2
  done
  echo "timeout: $app did not become $sync/$health" >&2
  cli get "$app" >&2 || true
  exit 1
}

# Wait until a jsonpath of the guestbook Deployment in the namespace has the expected value
wait_for_deploy() {
  local ns="$1" path="$2" want="$3"
  for _ in $(seq 1 60); do
    [ "$(kc -n "$ns" get deploy guestbook --ignore-not-found -o jsonpath="$path")" = "$want" ] && return 0
    sleep 2
  done
  echo "timeout: deploy/guestbook in $ns did not get $path=$want" >&2
  exit 1
}

echo "== 1. The automated app syncs on first refresh; the manual app stays OutOfSync"
wait_for e2e-auto Synced Healthy
wait_for e2e-heal Synced Healthy
wait_for e2e-manual OutOfSync Missing

echo "== 2. Changing replicas in Git syncs automatically"
perl -pi -e 's/replicas: 1/replicas: 2/' "$DEMO_REPO/guestbook/deployment.yaml"
git -C "$DEMO_REPO" -c user.name=e2e -c user.email=e2e@localhost commit --quiet -am "scale to 2"
wait_for_deploy e2e-auto '{.spec.replicas}' 2
wait_for e2e-auto Synced Healthy

echo "== 3. A manual scale is reported as OutOfSync drift (no self-heal)"
kc -n e2e-auto scale deploy guestbook --replicas=3
wait_for e2e-auto OutOfSync Healthy

echo "== 4. With self-heal, a manual scale and a manual delete are reverted"
wait_for_deploy e2e-heal '{.spec.replicas}' 2
kc -n e2e-heal scale deploy guestbook --replicas=3
wait_for_deploy e2e-heal '{.spec.replicas}' 2
OLD_UID="$(kc -n e2e-heal get deploy guestbook -o jsonpath='{.metadata.uid}')"
kc -n e2e-heal delete deploy guestbook --wait=false
for _ in $(seq 1 60); do
  NEW_UID="$(kc -n e2e-heal get deploy guestbook --ignore-not-found -o jsonpath='{.metadata.uid}')"
  [ -n "$NEW_UID" ] && [ "$NEW_UID" != "$OLD_UID" ] && break
  sleep 2
done
[ -n "$NEW_UID" ] && [ "$NEW_UID" != "$OLD_UID" ] || { echo "deleted deployment was not recreated" >&2; exit 1; }
wait_for e2e-heal Synced Healthy
grep -q "self-heal: e2e-heal" "$SERVER_LOG" || { echo "self-heal was not logged" >&2; exit 1; }
cli list | awk '$1=="e2e-heal" && $6=="auto+heal" {found=1} END {exit !found}' || { echo "POLICY column does not show auto+heal" >&2; exit 1; }

echo "== 5. Syncing from the CLI restores the state in Git"
cli sync e2e-auto >/dev/null
cli sync e2e-manual >/dev/null
[ "$(kc -n e2e-auto get deploy guestbook -o jsonpath='{.spec.replicas}')" = "2" ] || { echo "sync did not restore replicas" >&2; exit 1; }
wait_for e2e-auto Synced Healthy
wait_for e2e-manual Synced Healthy

echo "== 6. Resources carry the management label"
kc -n e2e-manual get deploy,svc -l swiftcd.io/app=e2e-manual -o name

echo "== 7. Removing the Service from Git keeps it and goes OutOfSync without prune"
git -C "$DEMO_REPO" rm --quiet guestbook/service.yaml
git -C "$DEMO_REPO" -c user.name=e2e -c user.email=e2e@localhost commit --quiet -m "remove service"
wait_for e2e-auto OutOfSync Healthy
kc -n e2e-auto get svc guestbook -o name
cli get e2e-auto | grep -q "OutOfSync (prune)" || { echo "service was not marked for pruning" >&2; exit 1; }

echo "== 8. Sync with --prune deletes only the Service"
cli sync e2e-auto --prune >/dev/null
wait_for e2e-auto Synced Healthy
[ -z "$(kc -n e2e-auto get svc guestbook --ignore-not-found -o name)" ] || { echo "service was not pruned" >&2; exit 1; }
kc -n e2e-auto get deploy guestbook -o name

echo "E2E passed"
