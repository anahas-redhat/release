#!/bin/bash

set -o nounset
set -o errexit
set -o pipefail

# Install the channel head of the Kueue operator from the ART FBC catalog for the
# OCP version the cluster was created at. This is the ART counterpart of
# kueue-operator-test-upgrade-install-bundle: no operator-sdk and no CSV image
# patching, so the operator that has to survive the OCP upgrade is exactly the ART
# build the FBC declares.
#
# The Subscription uses Manual InstallPlan approval, like
# kueue-operator-test-upgrade-operator-art-install-previous: exactly one approval is
# issued (the channel head) and nothing else is approved afterwards, so a z-stream
# ART publishes while the job runs can never move the operator under the
# post-upgrade verification.

NS=openshift-kueue-operator
PACKAGE=kueue-operator
SOURCE="${KUEUE_OPERATOR_SOURCE}"
SOURCE_NAMESPACE="${KUEUE_OPERATOR_SOURCE_NAMESPACE}"
CHANNEL="${KUEUE_OPERATOR_CHANNEL}"

echo "Installing ${PACKAGE} channel ${CHANNEL} from ${SOURCE} (${SOURCE_NAMESPACE})..."

oc create namespace "${NS}" 2>/dev/null || true
oc label namespace "${NS}" openshift.io/cluster-monitoring=true --overwrite

# An OperatorGroup with no spec.targetNamespaces selects all namespaces.
oc apply -f - <<EOF
apiVersion: operators.coreos.com/v1
kind: OperatorGroup
metadata:
  name: ${PACKAGE}
  namespace: ${NS}
EOF

oc apply -f - <<EOF
apiVersion: operators.coreos.com/v1alpha1
kind: Subscription
metadata:
  name: ${PACKAGE}
  namespace: ${NS}
spec:
  channel: ${CHANNEL}
  name: ${PACKAGE}
  source: ${SOURCE}
  sourceNamespace: ${SOURCE_NAMESPACE}
  installPlanApproval: Manual
EOF

# With Manual approval OLM creates an unapproved InstallPlan for the channel head.
# The CSV name is read from the plan itself, so the head does not have to be
# resolved from the catalog a second time.
CSV=""
for _ in $(seq 1 60); do
    CSV=$(oc get installplan -n "${NS}" -o json 2>/dev/null | jq -r \
        '[.items[] | select(.spec.approved == false) | .spec.clusterServiceVersionNames[]?] | first // ""')
    [[ -n "${CSV}" ]] && break
    sleep 5
done
if [[ -z "${CSV}" ]]; then
    echo "ERROR: no pending InstallPlan appeared for ${PACKAGE} in channel ${CHANNEL} within 5m"
    oc get subscription "${PACKAGE}" -n "${NS}" -o yaml 2>/dev/null || true
    oc get catalogsource "${SOURCE}" -n "${SOURCE_NAMESPACE}" -o yaml 2>/dev/null || true
    exit 1
fi
IP=$(oc get installplan -n "${NS}" -o json | jq -r --arg c "${CSV}" \
    '[.items[] | select(.spec.approved == false) | select(.spec.clusterServiceVersionNames[]? == $c) | .metadata.name] | first // ""')
echo "Approving InstallPlan ${IP} for ${CSV}"
oc patch installplan "${IP}" -n "${NS}" --type=merge -p '{"spec":{"approved":true}}'

# Poll for the CSV to exist and reach Succeeded. `oc wait --for=jsonpath` errors
# immediately when the CSV does not exist yet (OLM creates it after approval), so a
# bounded poll is used instead.
PHASE=""
for _ in $(seq 1 60); do
    PHASE=$(oc get csv "${CSV}" -n "${NS}" -o jsonpath='{.status.phase}' 2>/dev/null || true)
    [[ "${PHASE}" == "Succeeded" ]] && break
    # Fail fast with the reason instead of waiting out the timeout when OLM already
    # marked the InstallPlan failed.
    FAILED=$(oc get subscription "${PACKAGE}" -n "${NS}" -o jsonpath='{.status.conditions[?(@.type=="InstallPlanFailed")].status}' 2>/dev/null || true)
    if [[ "${FAILED}" == "True" ]]; then
        echo "ERROR: InstallPlan for ${CSV} failed:"
        oc get subscription "${PACKAGE}" -n "${NS}" -o jsonpath='{range .status.conditions[?(@.type=="InstallPlanFailed")]}{.reason}{": "}{.message}{"\n"}{end}' 2>/dev/null || true
        oc get csv -n "${NS}" 2>/dev/null || true
        exit 1
    fi
    sleep 10
done
if [[ "${PHASE}" != "Succeeded" ]]; then
    echo "ERROR: CSV ${CSV} did not reach Succeeded within 10m (last phase: ${PHASE:-<absent>})"
    oc get csv -n "${NS}" 2>/dev/null || true
    exit 1
fi

oc rollout status deployment/openshift-kueue-operator -n "${NS}" --timeout=10m

# Record what the cluster actually runs. The ART FBC references the stage build by
# digest and no CSV image patch is applied, so these are the ART stage images; the
# post-OCP-upgrade verification asserts they are still in place.
OPERATOR_IMAGE=$(oc get csv "${CSV}" -n "${NS}" -o json 2>/dev/null \
    | jq -r '[.spec.relatedImages[]?.image | select(test("/kueue-rhel9-operator@"))] | first // ""')
OPERAND_IMAGE=$(oc get csv "${CSV}" -n "${NS}" -o json 2>/dev/null \
    | jq -r '[.spec.relatedImages[]?.image | select(test("/kueue-rhel9@"))] | first // ""')
if [[ -z "${OPERATOR_IMAGE}" || -z "${OPERAND_IMAGE}" ]]; then
    echo "ERROR: could not determine the operator/operand images from CSV ${CSV} relatedImages"
    oc get csv "${CSV}" -n "${NS}" -o json 2>/dev/null | jq -r '.spec.relatedImages' 2>/dev/null || true
    exit 1
fi

{
    echo "export KUEUE_INSTALLED_CSV=${CSV}"
    echo "export KUEUE_EXPECTED_OPERATOR_IMAGE=${OPERATOR_IMAGE}"
    echo "export KUEUE_EXPECTED_OPERAND_IMAGE=${OPERAND_IMAGE}"
} >> "${SHARED_DIR}/env"

# Export the must-gather image pinned in the CSV's relatedImages so the post chain
# gathers diagnostics with the image matching the tested build instead of resolving
# a Konflux one (consumed by `make run-must`). Matched by image, not by key: the
# relatedImages key changed between CSV versions ("must-gather" up to 1.5.0,
# "kueue-must-gather-rhel9" from 1.5.1).
MUST_GATHER_IMAGE=$(oc get csv "${CSV}" -n "${NS}" -o json 2>/dev/null \
    | jq -r '[.spec.relatedImages[]? | select(.image | test("must-gather")) | .image] | first // ""')
if [[ -n "${MUST_GATHER_IMAGE}" ]]; then
    echo "export KUEUE_MUST_GATHER_IMAGE=${MUST_GATHER_IMAGE}" >> "${SHARED_DIR}/env"
else
    echo "WARNING: no must-gather entry in relatedImages of ${CSV}; the post chain will fall back to Konflux resolution" >&2
fi

if [[ -d "${ARTIFACT_DIR:-}" ]]; then
    jq -n --arg csv "${CSV}" --arg channel "${CHANNEL}" --arg source "${SOURCE}" \
        --arg operatorImage "${OPERATOR_IMAGE}" --arg operandImage "${OPERAND_IMAGE}" \
        '{csv: $csv, channel: $channel, source: $source, operatorImage: $operatorImage, operandImage: $operandImage}' \
        > "${ARTIFACT_DIR}/installed-operator.json" 2>/dev/null || true
fi

echo "Installed ${CSV} (operator ${OPERATOR_IMAGE}, operand ${OPERAND_IMAGE}) from the ART FBC."
oc get csv -n "${NS}"
