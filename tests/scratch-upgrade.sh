#!/usr/bin/env bash
# Scratch: install a released chart like a customer would, upgrade to this branch, check, roll back.
set -Eeuo pipefail
[ "$(kubectl config current-context)" = minikube ] || exit 1
ns=foxglove
rel=foxglove-primary-site
result() { echo "RESULT[$FROM $MODE] $*"; }
dump() {
	result "FAILED at: $step"
	kubectl get pods,deploy -n $ns -o wide || true
	kubectl get events -n $ns --field-selector=reason=FailedScheduling -o jsonpath='{range .items[*]}{.involvedObject.name}{": "}{.message}{"\n"}{end}' | sort -u | sed "s/^/RESULT[$FROM $MODE] unschedulable: /" || true
	kubectl get events -n $ns --sort-by=.lastTimestamp | tail -40 || true
	for d in $(kubectl get deploy -n $ns -o name); do echo "== $d"; kubectl logs -n $ns "$d" --tail=30 || true; done
}
step=setup
trap dump ERR
kubectl version
kubectl create namespace $ns
kubectl create secret generic foxglove-site-token --from-literal="FOXGLOVE_SITE_TOKEN=$FOXGLOVE_SITE_TOKEN" -n $ns
kubectl create secret generic cloud-credentials -n $ns \
	--from-literal=S3_COMPATIBLE_ACCESS_KEY_ID=root --from-literal=S3_COMPATIBLE_SECRET_ACCESS_KEY=password \
	--from-literal=S3_COMPATIBLE_SERVICE_REGION=default \
	--from-literal=S3_COMPATIBLE_SERVICE_URL=http://host.minikube.internal:9000
args=(--namespace $ns --set "globals.foxgloveApiUrl=$FOXGLOVE_API_URL")
if [ "$MODE" = index-in-place ]; then
	args+=(--set globals.indexingStrategy=index-in-place --set globals.indexInPlace.storageProvider=s3_compatible)
else
	args+=(--set globals.lake.storageProvider=s3_compatible --set globals.inbox.storageProvider=s3_compatible)
fi
if [ "${SIZE:-small}" = small ]; then
	# Default requests (8Gi for inbox-listener) don't leave the CI node room for old and new pods together
	for c in inboxListener indexer queryService streamService siteController; do
		args+=(--set "$c.deployment.resources.requests.cpu=100m" --set "$c.deployment.resources.requests.memory=128Mi")
	done
fi
all_available() {
	for d in $(kubectl get deploy -n $ns -o name); do
		kubectl rollout status "$d" -n $ns --timeout=${ROLLOUT_TIMEOUT:-240s}
	done
}
ksm_metrics() {
	local pod
	pod="$(kubectl get pod -l app=kube-state-metrics -n $ns --field-selector=status.phase=Running --sort-by=.metadata.creationTimestamp -o jsonpath='{.items[-1:].metadata.name}')"
	kubectl get --raw "/api/v1/namespaces/$ns/pods/$pod:6001/proxy/metrics"
}
images() { kubectl get deploy -n $ns -o jsonpath='{range .items[*]}{.metadata.name}{" "}{.spec.template.spec.containers[*].image}{"\n"}{end}'; }

step="install $FROM"
helm repo add foxglove https://helm-charts.foxglove.dev
helm repo update
helm install $rel foxglove/primary-site --version "$FROM" "${args[@]}"
all_available
images
result "installed $FROM, all deployments available"
if kubectl get deploy kube-state-metrics -n $ns >/dev/null 2>&1; then
	sleep 10
	ksm_metrics > /tmp/old.txt
	grep -v '^#' /tmp/old.txt | sed 's/{.*//' | sort -u > /tmp/old-names.txt
	result "old kube-state-metrics series: $(grep -vc '^#' /tmp/old.txt), metric names: $(wc -l < /tmp/old-names.txt)"
else
	: > /tmp/old-names.txt
	result "$FROM has no kube-state-metrics"
fi

step="upgrade"
if [ "${SIZE:-small}" = default ]; then
	# Control: same stall expected with the chart that is already published, without the new image
	step="upgrade to published 0.0.116"
	helm upgrade $rel foxglove/primary-site --version 0.0.116 "${args[@]}"
else
	helm upgrade $rel ./charts/primary-site "${args[@]}"
fi
all_available
images
images | grep -q 'kube-state-metrics:v2.21.0'
result "upgraded, all deployments available on v2.21.0"

step="check after upgrade"
# site-controller scrapes every 30 seconds, after a 30 second delay
sleep 100
ksm_metrics > /tmp/new.txt
grep -E '^kube_deployment_status_replicas_available\{.*deployment="site-controller".*\} 1$' /tmp/new.txt
grep -E '^kube_pod_container_status_restarts_total\{.*container="site-controller"' /tmp/new.txt
grep -v '^#' /tmp/new.txt | sed 's/{.*//' | sort -u > /tmp/new-names.txt
result "new kube-state-metrics series: $(grep -vc '^#' /tmp/new.txt), metric names: $(wc -l < /tmp/new-names.txt)"
missing="$(comm -23 /tmp/old-names.txt /tmp/new-names.txt)"
result "metric names lost in the upgrade: ${missing:-none}"
kubectl get pods -n $ns
restarts="$(kubectl get pods -n $ns -l app=kube-state-metrics -o jsonpath='{.items[*].status.containerStatuses[*].restartCount}')"
result "kube-state-metrics restarts: $restarts"
[ "$restarts" = 0 ]
kubectl logs -n $ns deployment/kube-state-metrics --tail=50 | grep -iE 'error|forbidden|fail' || true
kubectl logs -n $ns deployment/site-controller > /tmp/sc.log
result "site-controller scrapes: $(grep -c 'loading metrics' /tmp/sc.log || true); parse failures: $(grep -c 'failed to read prometheus' /tmp/sc.log || true); failed kube-state-metrics fetches: $(grep 'failed to fetch pod metrics' /tmp/sc.log | grep -c kube-state-metrics || true); failed uploads: $(grep -c 'failed to write site metrics' /tmp/sc.log || true)"

step="rollback"
helm rollback $rel 1 -n $ns
all_available
images
result "rolled back to $FROM, all deployments available"
