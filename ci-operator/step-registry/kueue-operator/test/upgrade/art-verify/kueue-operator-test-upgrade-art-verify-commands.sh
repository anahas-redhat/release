#!/bin/bash

set -o nounset
set -o errexit
set -o pipefail

# Verify the ART build survived the OCP upgrade, then repoint the ART FBC
# CatalogSource at the catalog published for the new OCP version.
#
# What "survived" means here: the Kueue resources created before the upgrade are
# still there, OLM still runs the CSV installed before the upgrade, and the operator
# and operand images are still the ones the ART FBC declared - the OCP upgrade must
# not silently re-resolve the operator from Konflux (this job never runs
# kueue-operator-image-env-setup, so any Konflux image would be a bug).

NS=openshift-kueue-operator
PACKAGE=kueue-operator
SMOKE_NS="${KUEUE_SMOKE_NAMESPACE}"
SOURCE="${KUEUE_OPERATOR_SOURCE}"
SOURCE_NAMESPACE="${KUEUE_OPERATOR_SOURCE_NAMESPACE}"
CHANNEL="${KUEUE_OPERATOR_CHANNEL}"

source "${SHARED_DIR}/env"
: "${KUEUE_INSTALLED_CSV:?the install step did not record KUEUE_INSTALLED_CSV}"
: "${KUEUE_EXPECTED_OPERATOR_IMAGE:?the install step did not record KUEUE_EXPECTED_OPERATOR_IMAGE}"
: "${KUEUE_EXPECTED_OPERAND_IMAGE:?the install step did not record KUEUE_EXPECTED_OPERAND_IMAGE}"
if [[ -z "${KUEUE_INDEX_IMAGE_TAG_TARGET}" ]]; then
    echo "ERROR: KUEUE_INDEX_IMAGE_TAG_TARGET is empty; the job must name the ART FBC tag of the OCP version it upgraded to"
    exit 1
fi

echo "Cluster version after the upgrade:"
oc get clusterversion version -o jsonpath='{.status.desired.version}{"\n"}'

# The OCP upgrade restarts every workload, so give the operator and the operand a
# bounded chance to come back before asserting on images. This also turns "operator
# broken after upgrade" into a clear failure instead of a confusing smoke failure.
oc wait --for=condition=Available deployment/openshift-kueue-operator -n "${NS}" --timeout=10m
oc wait --for=condition=Available deployment/kueue-controller-manager -n "${NS}" --timeout=10m

echo "Verifying the pre-upgrade Kueue resources survived..."
for obj in resourceflavor/pre-upgrade-flavor clusterqueue/pre-upgrade-cq localqueue/pre-upgrade-lq; do
    if ! oc get "${obj}" -n "${SMOKE_NS}" &>/dev/null; then
        echo "ERROR: ${obj} did not survive the OCP upgrade"
        oc get resourceflavor,clusterqueue,localqueue -A 2>/dev/null || true
        exit 1
    fi
done
# The workload name carries the job's generated suffix, so locate it through the
# Job that smoke-setup created.
WL=""
for _ in $(seq 1 30); do
    WL=$(oc get workload -n "${SMOKE_NS}" -o json 2>/dev/null | jq -r \
        '[.items[] | select((.metadata.ownerReferences // [])[]? | .name | startswith("pre-upgrade-job"))] | first | .metadata.name // ""')
    [[ -n "${WL}" ]] && break
    sleep 10
done
if [[ -z "${WL}" ]]; then
    echo "ERROR: the pre-upgrade workload did not survive the OCP upgrade"
    oc get workload,job -n "${SMOKE_NS}" 2>/dev/null || true
    exit 1
fi
echo "Pre-upgrade workload ${WL} survived; waiting for it to be marked Finished..."
oc wait --for=condition=Finished "workload/${WL}" -n "${SMOKE_NS}" --timeout=5m
oc wait --for=condition=Complete job/pre-upgrade-job -n "${SMOKE_NS}" --timeout=5m

echo "Verifying OLM still runs the CSV installed before the upgrade..."
INSTALLED=$(oc get subscription "${PACKAGE}" -n "${NS}" -o jsonpath='{.status.installedCSV}' 2>/dev/null || true)
if [[ "${INSTALLED}" != "${KUEUE_INSTALLED_CSV}" ]]; then
    echo "ERROR: Subscription installedCSV is ${INSTALLED}, expected ${KUEUE_INSTALLED_CSV} (installed by the ART FBC before the upgrade)"
    oc get subscription "${PACKAGE}" -n "${NS}" -o yaml 2>/dev/null || true
    oc get csv -n "${NS}" 2>/dev/null || true
    exit 1
fi
PHASE=$(oc get csv "${INSTALLED}" -n "${NS}" -o jsonpath='{.status.phase}' 2>/dev/null || true)
if [[ "${PHASE}" != "Succeeded" ]]; then
    echo "ERROR: CSV ${INSTALLED} is ${PHASE:-<absent>} after the OCP upgrade, expected Succeeded"
    oc get csv -n "${NS}" 2>/dev/null || true
    exit 1
fi

echo "Verifying operator and operand images are still the ART build..."
OPERATOR_IMG=$(oc get deployment openshift-kueue-operator -n "${NS}" -o jsonpath='{.spec.template.spec.containers[0].image}' 2>/dev/null || true)
if [[ "${OPERATOR_IMG}" != "${KUEUE_EXPECTED_OPERATOR_IMAGE}" ]]; then
    echo "ERROR: openshift-kueue-operator runs ${OPERATOR_IMG:-<none>}, expected the ART image ${KUEUE_EXPECTED_OPERATOR_IMAGE}"
    exit 1
fi
OPERAND_IMG=$(oc get deployment kueue-controller-manager -n "${NS}" -o jsonpath='{.spec.template.spec.containers[0].image}' 2>/dev/null || true)
if [[ "${OPERAND_IMG}" != "${KUEUE_EXPECTED_OPERAND_IMAGE}" ]]; then
    echo "ERROR: kueue-controller-manager runs ${OPERAND_IMG:-<none>}, expected the ART image ${KUEUE_EXPECTED_OPERAND_IMAGE}"
    exit 1
fi
for img in "${OPERATOR_IMG}" "${OPERAND_IMG}"; do
    case "${img}" in
        *redhat-user-workloads*|*kueue-operator-tenant*)
            echo "ERROR: ${img} is a Konflux build; this job must run the ART build only"
            exit 1
            ;;
    esac
done
echo "Operator ${OPERATOR_IMG} and operand ${OPERAND_IMG} are the ART images installed before the upgrade."

# Repoint the CatalogSource at the ART FBC published for the OCP version the cluster
# now runs. This is the production-shaped check the pinned design misses: after an
# OCP upgrade the operator catalog that ships with the new version must still serve
# kueue-operator. The install-time FBC stayed pinned while the cluster moved, so the
# digest is resolved here rather than taken from ${SHARED_DIR}/kueue_index_image.
TARGET_REF="${KUEUE_INDEX_IMAGE_REPO}:${KUEUE_INDEX_IMAGE_TAG_TARGET}"
echo "Resolving the target ART FBC ${TARGET_REF} to a digest..."
TARGET_DIGEST=$(oc image info --show-multiarch "${TARGET_REF}" -o json \
    | jq -r 'if type=="array" then .[0].listDigest else .digest end') || true
if [[ -z "${TARGET_DIGEST}" || "${TARGET_DIGEST}" == "null" ]]; then
    echo "ERROR: could not resolve ${TARGET_REF} to a digest"
    exit 1
fi
TARGET_IMAGE="${KUEUE_INDEX_IMAGE_REPO}@${TARGET_DIGEST}"
echo "Repointing CatalogSource ${SOURCE} to ${TARGET_IMAGE}..."
oc patch catalogsource "${SOURCE}" -n "${SOURCE_NAMESPACE}" --type=merge \
    -p "{\"spec\":{\"image\":\"${TARGET_IMAGE}\"}}"

STATE=""
for _ in $(seq 1 60); do
    STATE=$(oc get catalogsource "${SOURCE}" -n "${SOURCE_NAMESPACE}" -o jsonpath='{.status.connectionState.lastObservedState}' 2>/dev/null || true)
    [[ "${STATE}" == "READY" ]] && break
    sleep 15
done
if [[ "${STATE}" != "READY" ]]; then
    echo "ERROR: CatalogSource ${SOURCE} did not become READY on ${TARGET_IMAGE} within 15m (last state: ${STATE:-<none>})"
    oc get catalogsource "${SOURCE}" -n "${SOURCE_NAMESPACE}" -o yaml 2>/dev/null || true
    exit 1
fi
echo "CatalogSource ${SOURCE} is READY on the target ART FBC."

# The marketplace operator republishes PackageManifests after the catalog flips, so
# poll for the channel instead of reading the manifest once.
TARGET_HEAD=""
for _ in $(seq 1 60); do
    TARGET_HEAD=$(oc get packagemanifest "${PACKAGE}" -n "${SOURCE_NAMESPACE}" -l "catalog=${SOURCE}" -o json 2>/dev/null \
        | jq -r --arg c "${CHANNEL}" '[.items[0].status.channels[]? | select(.name == $c) | .currentCSV // ""] | first // ""')
    [[ -n "${TARGET_HEAD}" ]] && break
    sleep 15
done
if [[ -z "${TARGET_HEAD}" ]]; then
    echo "ERROR: the target ART FBC does not serve channel ${CHANNEL} for ${PACKAGE} within 15m"
    oc get packagemanifest -n "${SOURCE_NAMESPACE}" -l "catalog=${SOURCE}" -o json 2>/dev/null | jq -r '.items[] | .metadata.name' || true
    exit 1
fi
if [[ "${TARGET_HEAD}" == "${KUEUE_INSTALLED_CSV}" ]]; then
    echo "Target catalog still serves the installed CSV ${KUEUE_INSTALLED_CSV} as the ${CHANNEL} head."
else
    # Not a failure: which z-stream a per-OCP-version FBC carries depends on when ART
    # built it. Approval stays Manual and is not granted here, so the installed
    # operator does not move under the remaining checks.
    echo "NOTE: target catalog ${CHANNEL} head is ${TARGET_HEAD}, installed is ${KUEUE_INSTALLED_CSV} (left unapproved)"
    oc get installplan -n "${NS}" 2>/dev/null || true
fi

if [[ -d "${ARTIFACT_DIR:-}" ]]; then
    TESTED_IMAGES="${ARTIFACT_DIR}/tested-images.json"
    if [[ -f "${TESTED_IMAGES}" ]]; then
        jq --arg requested "${TARGET_REF}" --arg resolved "${TARGET_IMAGE}" \
            '.fbc_target = {requested: $requested, resolved: $resolved}' \
            "${TESTED_IMAGES}" > "${TESTED_IMAGES}.tmp" && mv "${TESTED_IMAGES}.tmp" "${TESTED_IMAGES}"
    else
        jq -n --arg requested "${TARGET_REF}" --arg resolved "${TARGET_IMAGE}" \
            '{fbc_target: {requested: $requested, resolved: $resolved}}' > "${TESTED_IMAGES}"
    fi
    echo "Recorded the target ART FBC in ${TESTED_IMAGES}:"
    cat "${TESTED_IMAGES}" 2>/dev/null || true
fi

echo "Post-upgrade ART verification passed."
